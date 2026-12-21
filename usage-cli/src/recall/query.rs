//! Read a single generation with bounded, query-specific continuations.
use super::{
    Command, Filters, Mode, Page, SEARCH, SHOW, SOURCES, identity, keyword, vectors::Search,
};
use crate::{
    error::{Failure, Result},
    model::{digest, timestamp},
};
use rusqlite::{Connection, OptionalExtension, Row, params_from_iter, types::Value as Param};
use serde_json::{Value, json};
use std::collections::BTreeSet;

// Usage aliases require explicit origin. Text equality alone cannot transfer a turn.
const FACTS: &str = " LEFT JOIN usage.native_aliases a ON a.native_id=e.native
 LEFT JOIN usage.call_facts c ON c.id=(CASE WHEN e.session='acp:'||e.native
 THEN coalesce(a.id,e.session) ELSE e.session END)||':call:'||e.tool
 LEFT JOIN mirrors m ON m.canonical=e.id AND a.id=e.session
 LEFT JOIN events wire ON wire.id=m.proxy
 LEFT JOIN (
 SELECT json_extract(data,'$.native_session_id') AS native_id,
 json_extract(data,'$.rpc_request_id') AS request,min(data) AS facts
 FROM usage.turn_facts WHERE json_extract(data,'$.dispatched')=1
 GROUP BY native_id,request HAVING count(*)=1
 ) AS turns ON turns.native_id=e.native AND request=coalesce(e.rpc,wire.rpc)
 LEFT JOIN (
 SELECT id AS sid,min(json_extract(data,'$.project')) AS cwd,
 min(json_extract(data,'$.parent_session_id')) AS parent_id FROM usage.sessions GROUP BY id
 ) ON sid=CASE WHEN e.session='acp:'||e.native THEN coalesce(a.id,e.session) ELSE e.session END";
const COLUMNS: &str = "e.id,e.session,e.kind,s.path,e.line";

fn predicates(
    f: &Filters,
    usage: bool,
    caller: Option<&str>,
    args: &mut Vec<Param>,
) -> Result<String> {
    let mut conditions = Vec::new();
    let mut bind = |sql: &str, value: Param| {
        args.push(value);
        conditions.push(sql.replace('?', &format!("?{}", args.len())));
    };
    if let Some(id) = caller {
        bind("e.native<>?", id.to_owned().into());
    }
    if let Some(s) = &f.session {
        bind("(e.session=? OR e.native=?)", s.clone().into());
    }
    if let Some(project) = &f.project {
        bind(
            if usage {
                "coalesce(cwd,e.project,wire.project)=?"
            } else {
                "e.project=?"
            },
            project.clone().into(),
        );
    }
    let parent = if usage {
        "coalesce(parent_id,e.parent)"
    } else {
        "e.parent"
    };
    if let Some(p) = &f.parent_session {
        bind(&format!("{parent}=?"), p.clone().into());
    }
    for (key, value) in [
        ("agent", &f.agent),
        ("provider", &f.provider),
        ("model", &f.model),
    ] {
        if let Some(v) = value {
            bind(
                if usage {
                    match key {
                        "agent" => "json_extract(coalesce(facts,c.data),'$.agent')=?",
                        "provider" => "json_extract(coalesce(facts,c.data),'$.provider')=?",
                        _ => "json_extract(coalesce(facts,c.data),'$.model')=?",
                    }
                } else {
                    "? IS NULL"
                },
                v.clone().into(),
            );
        }
    }
    for (sql, bound) in [("e.time>=?", &f.since), ("e.time<?", &f.until)] {
        if let Some(v) = bound {
            let t = timestamp(&Value::String(v.clone()))
                .ok_or_else(|| Failure::query("Expected RFC3339 time"))?;
            bind(sql, t.into());
        }
    }
    if !f.include_recall {
        conditions.push(
            "e.own_output=0 AND NOT EXISTS(
            SELECT 1 FROM mirrors x JOIN events proxy_event ON proxy_event.id=x.proxy
            WHERE x.canonical=e.id AND proxy_event.own_output=1)"
                .to_owned(),
        );
    }
    if f.children != "all" {
        conditions.push(format!(
            "{parent} IS {}NULL",
            if f.children == "child" { "NOT " } else { "" }
        ));
    }
    let mut keys = BTreeSet::new();
    for item in &f.option {
        let (key, raw) = item
            .split_once('=')
            .ok_or_else(|| Failure::query("Use --option KEY=JSON_VALUE"))?;
        let value: Value =
            serde_json::from_str(raw).map_err(|_| Failure::query("Invalid option JSON"))?;
        if key.is_empty() || !keys.insert(key) || !(value.is_string() || value.is_boolean()) {
            return Err(Failure::query("Specify distinct typed option values"));
        }
        if usage {
            args.push(key.to_owned().into());
            args.push(value.to_string().into());
            let value_slot = args.len();
            let key_slot = value_slot - 1;
            conditions.push(format!(
                "EXISTS(
                SELECT 1 FROM json_each(coalesce(facts,c.data),'$.options')
                WHERE key=?{key_slot} AND type=json_type(?{value_slot})
                AND value=json_extract(?{value_slot},'$'))"
            ));
        } else {
            conditions.push("0".into());
        }
    }
    conditions.push("NOT EXISTS(SELECT 1 FROM mirrors WHERE proxy=e.id)".into());
    Ok(conditions.join(" AND "))
}

fn usage_sql(filters: &Filters, page: &Page, usage: bool) -> (&'static str, &'static str) {
    let needs_facts = filters.project.is_some()
        || filters.parent_session.is_some()
        || filters.children != "all"
        || filters.agent.is_some()
        || filters.provider.is_some()
        || filters.model.is_some()
        || !filters.option.is_empty()
        || page.fields.iter().any(|f| f == "agent" || f == "project");
    if usage && needs_facts {
        (
            FACTS,
            "json_extract(coalesce(facts,c.data),'$.agent'),coalesce(cwd,e.project,wire.project)",
        )
    } else {
        ("", "NULL,e.project")
    }
}

pub(super) fn selection(
    db: &Connection,
    cmd: &Command,
    usage: bool,
    caller: Option<&str>,
    args: &mut Vec<Param>,
    search: &mut Search,
) -> Result<String> {
    match cmd {
        Command::Sources(_) => {
            Ok("SELECT id,format,path,state,newest,diagnostics FROM sources ORDER BY id".into())
        }
        Command::Search {
            query,
            mode,
            weight,
            filters,
            page,
            ..
        } => {
            let meaning = *mode != Mode::Keyword && search.reason().is_none();
            let rank = if *mode == Mode::Semantic {
                keyword::ranked(query, &mut Vec::new())?;
                "WITH ranked(event,score,matched,snippet) AS (SELECT NULL,NULL,NULL,NULL WHERE 0)"
                    .to_owned()
            } else {
                keyword::ranked(query, args)?
            };
            let conditions = predicates(filters, usage, caller, args)?;
            let (joins, metadata) = usage_sql(filters, page, usage);
            if meaning {
                args.push(search.scores(query)?.into());
                let scores = args.len();
                let score = if *mode == Mode::Semantic {
                    "similarity".into()
                } else {
                    args.push((*weight).into());
                    format!(
                        "coalesce((1.0-?{0})/(60+kr),0)+coalesce(?{0}/(60+sr),0)",
                        args.len()
                    )
                };

                return Ok(format!("{rank},
 semantic AS (SELECT e.rowid AS event,j.value AS similarity FROM json_each(?{scores}) j JOIN events e ON e.id=j.key),
 pool AS (SELECT event FROM ranked UNION SELECT event FROM semantic),
 filtered(id,session,kind,path,line,score,snippet,matched,similarity,agent,project,time) AS (SELECT {COLUMNS},r.score,coalesce(r.snippet,substr(e.body,1,240)) AS snippet,
 coalesce(r.matched,'[]') AS matched,v.similarity,{metadata},e.time
 FROM pool p JOIN events e ON e.rowid=p.event JOIN sources s ON s.id=e.source LEFT JOIN ranked r ON r.event=p.event
 LEFT JOIN semantic v ON v.event=p.event {joins} WHERE {conditions}),
 legs AS (SELECT *, CASE WHEN score IS NOT NULL THEN row_number() OVER (ORDER BY score DESC,id) END AS kr,
 CASE WHEN similarity IS NOT NULL THEN row_number() OVER (ORDER BY similarity DESC,id) END AS sr FROM filtered)
 SELECT id,session,kind,path,line,snippet,{score} AS final_score,matched,agent,project,time,kr,sr
 FROM legs ORDER BY final_score DESC,id"));
            }
            Ok(format!(
                "{rank} SELECT {COLUMNS},r.snippet,r.score,r.matched,{metadata},e.time FROM ranked r
 JOIN events e ON e.rowid=r.event JOIN sources s ON s.id=e.source {joins}
 WHERE {conditions} ORDER BY r.score DESC,e.id"
            ))
        }
        Command::Show {
            event, id, around, ..
        } => {
            let condition = if event == "session" {
                let id = id
                    .as_ref()
                    .filter(|_| *around == 0)
                    .ok_or_else(|| Failure::query("Use show session ID"))?;
                args.push(id.clone().into());
                "(e.session=?1 OR (e.native=?1 AND e.parent IS NULL AND NOT EXISTS(SELECT 1 FROM mirrors WHERE proxy=e.id)))"
            } else {
                if id.is_some() {
                    return Err(Failure::query("Use show EVENT --around K"));
                }
                let (session, n): (String, i64) = db
                    .query_row(
                        "SELECT session,ordinal FROM events WHERE id=?",
                        [event],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
                    .optional()?
                    .ok_or_else(|| Failure::query("Unknown event id"))?;
                args.extend([
                    session.into(),
                    (n - i64::from(*around)).into(),
                    n.saturating_add(i64::from(*around)).into(),
                ]);
                "e.session=?1 AND e.ordinal BETWEEN ?2 AND ?3"
            };
            Ok(format!(
                "SELECT {COLUMNS},e.body FROM events e JOIN sources s ON s.id=e.source WHERE {condition} ORDER BY e.session,e.ordinal"
            ))
        }
        _ => Err(Failure::query("Expected a paged command")),
    }
}

fn render(row: &Row, cmd: &Command, rank: i64) -> Result<Value> {
    let string = |i: usize| row.get::<_, String>(i);
    if matches!(cmd, Command::Sources(_)) {
        return Ok(json!({
            "id":string(0)?,"format":string(1)?,"path":string(2)?,
            "state":string(3)?,"newest":row.get::<_,i64>(4)?,
            "diagnostics":serde_json::from_str::<Value>(&string(5)?)?
        }));
    }
    let kind = string(2)?;
    let mut v = json!({
        "event_id":string(0)?,"session_id":string(1)?,"kind":kind,
        "citation":{"path":string(3)?,"line":row.get::<_,i64>(4)?}
    });
    if let Command::Search { explain, page, .. } = cmd {
        let score = row.get::<_, f64>(6)?;
        v["score"] = json!(score);
        v["snippet"] = json!(string(5)?);
        // Only explicit projections pay for picker metadata and its usage join.
        if !page.fields.is_empty() {
            v["agent"] = json!(row.get::<_, Option<String>>(8)?);
            v["project"] = json!(row.get::<_, Option<String>>(9)?);
            v["time_ms"] = json!(row.get::<_, Option<i64>>(10)?);
        }
        if *explain {
            let weight = match kind.as_str() {
                "plan" => 0.9,
                "tool_call" => 0.8,
                "tool_output" => 0.6,
                _ => 1.0,
            };
            let (keyword_rank, semantic_rank) = if row.as_ref().column_count() > 11 {
                (
                    row.get::<_, Option<i64>>(11)?,
                    row.get::<_, Option<i64>>(12)?,
                )
            } else {
                (Some(rank), None)
            };
            v["explain"] = json!({
                "weight":weight,"score":score,"keyword_rank":keyword_rank,"semantic_rank":semantic_rank,
                "matched_words":serde_json::from_str::<Value>(&string(7)?)?
            });
        }
    } else {
        v["text"] = json!(string(5)?);
    }
    Ok(v)
}

fn cursor(page: &Page, signature: &str) -> Result<(i64, usize)> {
    let Some(token) = &page.cursor else {
        return Ok((0, 0));
    };
    let invalid = || Failure::query("Invalid or stale cursor");
    let mut parts = token.split(':');
    if parts.next() != Some(signature) {
        return Err(invalid());
    }
    let offset = parts
        .next()
        .and_then(|s| s.parse::<i64>().ok())
        .filter(|n| *n >= 0 && *n < i64::MAX - 1001)
        .ok_or_else(invalid)?;
    let start = parts
        .next()
        .and_then(|s| s.parse().ok())
        .ok_or_else(invalid)?;
    if parts.next().is_some() {
        return Err(invalid());
    }
    Ok((offset, start))
}

pub(super) fn run(
    db: &Connection,
    cmd: &Command,
    out: &mut Value,
    usage: bool,
    search: &mut Search,
) -> Result<()> {
    if let Command::Search { mode, .. } = cmd {
        search.describe_mode(*mode, out)?;
    }
    let (page, fields, key) = match cmd {
        Command::Sources(p) => (p, SOURCES, ""),
        Command::Show { page, .. } => (page, SHOW, "text"),
        Command::Search { page, .. } => (page, SEARCH, "snippet"),
        _ => return Err(Failure::query("Missing pagination")),
    };
    if page.fields.iter().any(|f| !fields.contains(&f.as_str())) {
        return Err(Failure::query("Unknown field. Inspect schema"));
    }
    let caller = if matches!(cmd,Command::Search{filters,..} if !filters.include_self) {
        identity::caller()?
    } else {
        None
    };
    let signature = digest(&serde_json::to_vec(&json!([
        cmd,
        out["generation"],
        out["mode"],
        out["model_fingerprint"],
        out["coverage"]["usage_generation"],
        caller
    ]))?);
    let (mut offset, mut start) = cursor(page, &signature)?;
    let mut args = Vec::new();
    let sql = selection(db, cmd, usage, caller.as_deref(), &mut args, search)?;
    let mut stmt = db.prepare(&format!("{sql} LIMIT {} OFFSET {offset}", page.limit + 1))?;
    let mut rows = stmt.query(params_from_iter(args))?;
    let mut budget =
        usize::try_from(page.max_tokens).map_err(|_| Failure::query("Invalid text budget"))?;
    let mut space = 32767_usize.saturating_sub(serde_json::to_vec(out)?.len() + 180);
    let mut result = Vec::new();
    let mut more = false;
    while let Some(row) = rows.next()? {
        if result.len() >= page.limit as usize || budget == 0 {
            more = true;
            break;
        }
        let mut v = render(row, cmd, offset + 1)?;
        if !page.fields.is_empty()
            && let Some(map) = v.as_object_mut()
        {
            map.retain(|k, _| page.fields.contains(k));
        }
        if let Some(body) = v.get_mut(key).map(Value::take) {
            let overhead = serde_json::to_vec(&v)?.len() + 1;
            let text = body
                .as_str()
                .and_then(|s| s.get(start..))
                .ok_or_else(|| Failure::query("Invalid cursor boundary"))?;
            let mut end = text
                .floor_char_boundary(text.len().min(budget).min(space.saturating_sub(overhead)));
            while end > 0 && serde_json::to_vec(&text[..end])?.len() + overhead > space {
                end = text.floor_char_boundary(end / 2);
            }
            if end == 0 && !text.is_empty() {
                if result.is_empty() {
                    return Err(Failure::query("Increase --max-tokens for UTF-8 text"));
                }
                more = true;
                break;
            }
            let cut = end < text.len();
            v[key] = json!(&text[..end]);
            budget -= end;
            if cut {
                more = true;
                start += end;
            } else {
                start = 0;
            }
        }
        let size = serde_json::to_vec(&v)?.len() + 1;
        if size > space {
            if result.is_empty() {
                return Err(Failure::query("Row exceeds budget. Select fewer fields"));
            }
            more = true;
            break;
        }
        space -= size;
        result.push(v);
        if more {
            break;
        }
        offset += 1;
    }
    out["rows"] = Value::Array(result);
    out["next_cursor"] = json!(more.then(|| format!("{signature}:{offset}:{start}")));
    Ok(())
}
