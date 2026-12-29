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
// Match the JSON key's affinity to events.native so SQLite can index the join.
const SESSIONS: &str = "aliases AS MATERIALIZED (
 SELECT CAST(native_id AS TEXT) AS native_id,id FROM usage.native_aliases
), session_data AS MATERIALIZED (
 SELECT id AS session_id,min(json_extract(data,'$.project')) AS cwd,
 min(json_extract(data,'$.parent_session_id')) AS parent_id FROM usage.sessions GROUP BY id
)";
const LINKS: &str = " LEFT JOIN aliases a ON a.native_id=e.native
 LEFT JOIN session_data ON session_id=CASE WHEN e.session='acp:'||e.native
 THEN coalesce(a.id,e.session) ELSE e.session END
 LEFT JOIN mirrors m ON m.canonical=e.id AND a.id=e.session
 LEFT JOIN events wire ON wire.id=m.proxy";
const FACTS: &str = "
 LEFT JOIN usage.call_facts c ON c.id=coalesce(session_id,e.session)||':call:'||e.tool
 LEFT JOIN (
 SELECT json_extract(data,'$.native_session_id') AS native_id,
 json_extract(data,'$.rpc_request_id') AS request,min(data) AS facts
 FROM usage.turn_facts WHERE json_extract(data,'$.dispatched')=1
 GROUP BY native_id,request HAVING count(*)=1
 ) AS turns ON turns.native_id=e.native AND request=coalesce(e.rpc,wire.rpc)";
const COLUMNS: &str = "e.id,e.session,e.kind,s.path,e.line";
const RANKING: &str = include_str!("ranking.sql");
const ROTATION: &str = include_str!("rotation.sql");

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
    if !usage {
        return ("", "NULL,e.project");
    }
    let needs_facts = filters.agent.is_some()
        || filters.provider.is_some()
        || filters.model.is_some()
        || !filters.option.is_empty()
        || page.fields.iter().any(|f| f == "agent");
    if needs_facts {
        (
            FACTS,
            "json_extract(coalesce(facts,c.data),'$.agent'),coalesce(cwd,e.project,wire.project)",
        )
    } else {
        ("", "NULL,coalesce(cwd,e.project,wire.project)")
    }
}

// Filters run between candidate generation and ordering. A single leg
// already has the final event order, so only fusion needs extra sorts.
fn candidates(
    db: &Connection,
    query: &str,
    mode: Mode,
    weight: f64,
    args: &mut Vec<Param>,
    search: &mut Search,
) -> Result<(String, String)> {
    let ties = "time DESC,ordinal,id";
    let single = |score: &str| {
        format!(
            "ordered AS (SELECT *,{score} AS final_score,NULL AS kr,NULL AS sr,
 row_number() OVER (ORDER BY {score} DESC,{ties}) AS position FROM filtered)"
        )
    };
    if mode == Mode::Semantic {
        keyword::terms(query)?;
        args.push(search.scores(query)?.into());
        return Ok((
            format!(
                "WITH candidates_by_event AS (
 SELECT e.rowid AS event,NULL AS score,'[]' AS matched,j.value AS similarity
 FROM json_each(?{}) j JOIN events e ON e.id=j.key)",
                args.len()
            ),
            single("similarity"),
        ));
    }
    let keyword = keyword::ranked(db, query, args)?;
    if mode == Mode::Keyword || search.reason().is_some() {
        return Ok((
            format!("{keyword}, candidates_by_event AS (SELECT *,NULL AS similarity FROM ranked)"),
            single("score"),
        ));
    }
    args.push(search.scores(query)?.into());
    let scores = args.len();
    let candidates = format!(
        "{keyword},
 semantic AS (SELECT e.rowid AS event,j.value AS similarity
 FROM json_each(?{scores}) j JOIN events e ON e.id=j.key),
 pool AS (SELECT event FROM ranked UNION SELECT event FROM semantic),
 candidates_by_event AS (
 SELECT p.event,r.score,coalesce(r.matched,'[]') AS matched,v.similarity
 FROM pool p LEFT JOIN ranked r ON r.event=p.event
 LEFT JOIN semantic v ON v.event=p.event)"
    );
    args.push(weight.into());
    let share = args.len();
    let ordering = format!("legs AS (SELECT *,
 CASE WHEN score IS NOT NULL THEN row_number() OVER (ORDER BY score DESC,{ties}) END AS kr,
 CASE WHEN similarity IS NOT NULL THEN row_number() OVER (ORDER BY similarity DESC,{ties}) END AS sr
 FROM filtered),
 scored AS (SELECT *,coalesce((1.0-?{share})/(60+kr),0)+coalesce(?{share}/(60+sr),0) AS final_score FROM legs),
 ordered AS (SELECT *,row_number() OVER (ORDER BY final_score DESC,{ties}) AS position FROM scored)");
    Ok((candidates, ordering))
}

// Materialize each list before the next search replaces Tantivy's temp postings.
// Keep only ranking metadata here. Snippets still cost work only on the final page.
fn merge(
    db: &Connection,
    first: &str,
    additional: &[String],
    mut ranked: impl FnMut(&str, &mut Vec<Param>) -> Result<String>,
) -> Result<String> {
    if additional.len() > 4 {
        return Err(Failure::query("Provide one to five search queries"));
    }
    let queries = std::iter::once(first).chain(additional.iter().map(String::as_str));
    for text in queries.clone() {
        keyword::terms(text)?;
    }
    db.execute_batch("DROP TABLE IF EXISTS temp.query_hits")?;
    let mut seen = BTreeSet::new();
    for (number, text) in (1..).zip(queries) {
        let vote = u8::from(seen.insert(text));
        let mut args = Vec::new();
        let sql = ranked(text, &mut args)?;
        let insert = if number == 1 {
            "CREATE TEMP TABLE query_hits AS"
        } else {
            "INSERT INTO temp.query_hits"
        };
        db.execute(
            &format!(
                "{insert} SELECT *,{number} AS q,{vote} AS vote,
                 count(*) OVER (PARTITION BY root) < family_size AS truncated
                 FROM ({sql} LIMIT 200) ORDER BY result_rank"
            ),
            params_from_iter(args),
        )?;
    }
    Ok(format!("{}{ROTATION}", include_str!("merge.sql")))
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
            additional,
            mode,
            weight,
            filters,
            page,
            ..
        } => {
            let (facts, metadata) = usage_sql(filters, page, usage);
            let (sessions, links, sid, parent) = if usage {
                (
                    SESSIONS,
                    LINKS,
                    "coalesce(session_id,e.session)",
                    "coalesce(parent_id,e.parent)",
                )
            } else {
                (
                    "session_data AS MATERIALIZED (SELECT NULL AS session_id,NULL AS parent_id WHERE 0)",
                    "",
                    "e.session",
                    "e.parent",
                )
            };
            let mut ranked = |text: &str, args: &mut Vec<Param>| {
                let (candidates, ordering) = candidates(db, text, *mode, *weight, args, search)?;
                let conditions = predicates(filters, usage, caller, args)?;
                args.push(filters.family.clone().into());
                Ok(format!("{candidates},
 {sessions},
 filtered(id,session,kind,path,line,score,event,matched,similarity,agent,project,time,ordinal,sid,parent) AS (
 SELECT {COLUMNS},r.score,r.event,r.matched,r.similarity,
 {metadata},e.time,e.ordinal,{sid},{parent}
 FROM candidates_by_event r JOIN events e ON e.rowid=r.event JOIN sources s ON s.id=e.source
 {links} {facts} WHERE {conditions}),
 {ordering},
 {RANKING}
 {ROTATION}"))
            };
            if additional.is_empty() {
                return ranked(query, args);
            }
            merge(db, query, additional, ranked)
        }
        Command::Show {
            event,
            id,
            around,
            tail,
            ..
        } => {
            let condition = if event == "session" {
                let id = id
                    .as_ref()
                    .filter(|_| *around == 0)
                    .ok_or_else(|| Failure::query("Use show session ID"))?;
                args.push(id.clone().into());
                let session = "(e.session=?1 OR (e.native=?1 AND e.parent IS NULL AND NOT EXISTS(SELECT 1 FROM mirrors WHERE proxy=e.id)))";
                if let Some(n) = tail {
                    args.push((*n).into());
                    format!(
                        "e.rowid IN (SELECT e.rowid FROM events e WHERE {session}
                              ORDER BY e.session DESC,e.ordinal DESC LIMIT ?2)"
                    )
                } else {
                    session.to_owned()
                }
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
                "e.session=?1 AND e.ordinal BETWEEN ?2 AND ?3".to_owned()
            };
            Ok(format!(
                "SELECT {COLUMNS},e.body FROM events e JOIN sources s ON s.id=e.source WHERE {condition} ORDER BY e.session,e.ordinal"
            ))
        }
        _ => Err(Failure::query("Expected a paged command")),
    }
}

fn render(db: &Connection, row: &Row, cmd: &Command) -> Result<Value> {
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
    if let Command::Search {
        explain,
        page,
        additional,
        filters,
        ..
    } = cmd
    {
        if !additional.is_empty() {
            v["matched_queries"] = serde_json::from_str(&row.get::<_, String>("queries")?)?;
        }
        // Keep session_id paired with the physical event for show and the picker.
        let canonical = row.get::<_, String>("sid")?;
        if v["session_id"] != canonical {
            v["canonical_session_id"] = json!(canonical);
        }
        let later = row.get::<_, i64>("later_round_hits")?;
        let truncated = !additional.is_empty() && row.get::<_, bool>("input_truncated")?;
        if filters.family.is_none() && (later > 0 || truncated) {
            v["family"] = json!({
                "root":row.get::<_, String>("root")?,
                "later_round_hits":later.max(0),"list_with":"--family"
            });
            if truncated {
                v["family"]["input_truncated"] = json!(true);
            }
        }
        let score = row.get::<_, f64>(6)?;
        v["score"] = json!(score);
        let matches: Vec<(String, String)> = serde_json::from_str(&string(7)?)?;
        v["snippet"] = json!(keyword::snippet(db, row.get(5)?, &matches)?);
        v["project"] = json!(row.get::<_, Option<String>>(9)?);
        v["time_ms"] = json!(row.get::<_, Option<i64>>(10)?);
        if !page.fields.is_empty() {
            v["agent"] = json!(row.get::<_, Option<String>>(8)?);
        }
        if *explain {
            let weight = keyword::weight(&kind);
            let keyword_rank = row.get::<_, Option<i64>>(11)?;
            let semantic_rank = row.get::<_, Option<i64>>(12)?;
            let position = row.get::<_, i64>(13)?;
            let session_rank = row.get::<_, i64>(14)?;
            let mut variety = Vec::new();
            if position != session_rank {
                variety.push("best_per_session");
            }
            if filters.family.is_none()
                && (row.get::<_, bool>("leg_moved")?
                    || row.get::<_, i64>("relevance")? != row.get::<_, i64>("result_rank")?)
            {
                variety.push("root_rotation");
            }
            v["explain"] = json!({
                "weight":weight,"score":score,"keyword_rank":keyword_rank,"semantic_rank":semantic_rank,
                "variety":variety,"matched_words":matches.into_iter().map(|(word,_)|word).collect::<Vec<_>>()
            });
        }
    } else {
        v["text"] = json!(string(5)?);
    }
    Ok(v)
}

// Paths distinguish copies. The creation ID also distinguishes independent
// indexes copied over the same file. Both stay inside the cursor digest.
fn index_identity(db: &Connection, schema: &str) -> Result<(String, Option<i64>)> {
    let sql = format!(
        "SELECT file, (SELECT value FROM {schema}.meta WHERE key='index_id')
         FROM pragma_database_list WHERE name=?"
    );
    Ok(db.query_row(&sql, [schema], |row| Ok((row.get(0)?, row.get(1)?)))?)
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
    let single = matches!(cmd, Command::Search { additional, .. } if additional.is_empty());
    if page
        .fields
        .iter()
        .any(|f| !fields.contains(&f.as_str()) || (single && f == "matched_queries"))
    {
        return Err(Failure::query("Unknown field. Inspect schema"));
    }
    let caller = if matches!(cmd,Command::Search{filters,..} if !filters.include_self) {
        identity::caller()?
    } else {
        None
    };
    let signature = digest(&serde_json::to_vec(&json!([
        cmd,
        index_identity(db, "main")?,
        usage.then(|| index_identity(db, "usage")).transpose()?,
        out["engine"],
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
        let mut v = render(db, row, cmd)?;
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

#[cfg(test)]
#[allow(clippy::unwrap_used, reason = "In-memory ranking fixtures")]
mod tests {
    use super::*;
    use crate::recall::{Cli, SCHEMA};
    use clap::Parser;

    fn fixture() -> Connection {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(SCHEMA).unwrap();
        db.execute_batch("INSERT INTO sources VALUES('s','opencode','fixture','indexed',1,'{}')")
            .unwrap();
        db
    }

    fn event(
        db: &Connection,
        session: &str,
        parent: Option<&str>,
        n: i64,
        time: Option<i64>,
        body: &str,
    ) {
        db.execute("INSERT INTO events(id,session,native,source,line,ordinal,time,parent,kind,body,own_output)
            VALUES(?1,?2,?2,'s',?3,?3,?4,?5,'user',?6,0)",
            rusqlite::params![format!("{session}:{n}"),session,n,time,parent,body]).unwrap();
    }

    fn search(db: &Connection, usage: bool, extra: &[&str]) -> Value {
        search_for(db, usage, "match", extra)
    }

    fn search_for(db: &Connection, usage: bool, query: &str, extra: &[&str]) -> Value {
        let cmd = Cli::try_parse_from(
            ["recall", "search", query, "--include-self", "--explain"]
                .into_iter()
                .chain(extra.iter().copied()),
        )
        .unwrap()
        .command;
        let mut out = json!({"coverage":{}});
        run(db, &cmd, &mut out, usage, &mut Search::default()).unwrap();
        out
    }

    fn ids(page: &Value) -> Vec<&str> {
        page["rows"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["event_id"].as_str().unwrap())
            .collect()
    }

    #[test]
    fn rotation_precedes_paging_and_preserves_leg_ranks() {
        let db = fixture();
        event(&db, "middle", Some("root"), 1, None, "absent");
        event(&db, "grandchild", Some("middle"), 1, Some(60), "match");
        event(&db, "grandchild", Some("middle"), 2, Some(50), "match");
        event(&db, "sibling", Some("root"), 1, Some(40), "match");
        event(&db, "root", None, 1, Some(30), "match");
        event(&db, "other", None, 1, Some(20), "match");
        event(&db, "child", Some("other"), 1, Some(10), "match");
        let page = search(&db, false, &["--limit", "3"]);
        assert_eq!(ids(&page), ["grandchild:1", "sibling:1", "other:1"]);
        assert_eq!(page["rows"][0]["explain"]["variety"], json!([]));
        assert_eq!(page["rows"][2]["explain"]["keyword_rank"], 5);
        assert_eq!(
            page["rows"][2]["explain"]["variety"],
            json!(["best_per_session", "root_rotation"])
        );
        let next = search(
            &db,
            false,
            &[
                "--limit",
                "3",
                "--cursor",
                page["next_cursor"].as_str().unwrap(),
            ],
        );
        assert_eq!(ids(&next), ["child:1", "root:1"]);
        assert_eq!(next["rows"][1]["explain"]["keyword_rank"], 4);
        assert_eq!(
            ids(&search(
                &db,
                false,
                &["--mode", "keyword", "--children", "child"]
            )),
            ["grandchild:1", "sibling:1", "child:1"]
        );
    }

    #[test]
    fn filtered_winners_keep_event_ranks_through_all_family_rounds() {
        let db = fixture();
        let root = Some("root");
        // Filtering removes the newest hit. Break the tie by numeric ordinal,
        // then ID, even though the losing ordinal was inserted first.
        event(&db, "a", root, 1, Some(100), "match");
        event(&db, "a", root, 10, Some(90), "match");
        event(&db, "b", root, 2, Some(90), "match");
        event(&db, "a", root, 2, Some(90), "match");
        event(&db, "c", root, 1, Some(80), "match");
        event(&db, "d", root, 1, Some(70), "match");
        event(&db, "e", root, 1, Some(60), "match");
        event(&db, "z", None, 1, Some(50), "match");
        let filters = ["--mode", "keyword", "--until", "1970-01-01T00:00:00.100Z"];
        let all = search(&db, false, &filters);
        assert_eq!(ids(&all), ["a:2", "b:2", "z:1", "c:1", "d:1", "e:1"]);
        let rows = all["rows"].as_array().unwrap();
        for (row, rank) in rows.iter().zip([1, 2, 7, 4, 5, 6]) {
            assert_eq!(row["explain"]["keyword_rank"], rank);
            assert!(row["explain"]["semantic_rank"].is_null());
        }
        assert_eq!(rows[0]["family"]["later_round_hits"], 3);
        assert_eq!(rows[3]["family"]["later_round_hits"], 1);
        assert!(rows[5].get("family").is_none());

        let mut page = Value::Null;
        for (i, expected) in rows.chunks(2).enumerate() {
            let mut args = filters.to_vec();
            args.extend(["--limit", "2"]);
            if i > 0 {
                args.extend(["--cursor", page["next_cursor"].as_str().unwrap()]);
            }
            page = search(&db, false, &args);
            assert_eq!(page["rows"], json!(expected));
        }
        assert!(page["next_cursor"].is_null());
    }

    #[test]
    fn snippets_follow_the_winning_tokenizer_and_resume_at_byte_boundaries() {
        let db = fixture();
        let body = format!(
            "{}alpha {}ébébébé {}",
            "prefix ".repeat(50),
            "long ".repeat(50),
            "suffix ".repeat(50)
        );
        event(&db, "a", None, 1, None, &body);
        // Equal BM25 keeps the word excerpt, which spans more than 24 characters.
        let word = search_for(&db, false, "alpha", &[]);
        let quoted = search_for(&db, false, "alpha\"", &[]);
        let snippet = &word["rows"][0]["snippet"];
        assert!(
            snippet
                .as_str()
                .unwrap()
                .contains("prefix prefix prefix prefix alpha")
        );
        assert_eq!(snippet, &quoted["rows"][0]["snippet"]);

        let substring = search_for(&db, false, "béb", &[]);
        let excerpt = substring["rows"][0]["snippet"].as_str().unwrap();
        assert!(excerpt.contains("ébébébé"));
        assert!(excerpt < snippet.as_str().unwrap());
        let first = search_for(&db, false, "alpha béb", &["--max-tokens", "19"]);
        assert_eq!(
            first["rows"][0]["explain"]["matched_words"],
            json!(["alpha", "béb"])
        );
        let mut page = first;
        let mut text = String::new();
        loop {
            let piece = page["rows"][0]["snippet"].as_str().unwrap();
            assert!(piece.len() <= 19);
            text.push_str(piece);
            let Some(cursor) = page["next_cursor"].as_str() else {
                break;
            };
            page = search_for(
                &db,
                false,
                "alpha béb",
                &["--max-tokens", "19", "--cursor", cursor],
            );
        }
        assert_eq!(text, excerpt);
    }

    #[test]
    fn coverage_beats_time_and_rotation_explains_both_directions() {
        let db = fixture();
        event(&db, "a", None, 1, Some(40), "match");
        event(&db, "a", None, 2, Some(30), "match both");
        event(&db, "b", Some("a"), 1, Some(20), "match both");
        event(&db, "third", Some("a"), 1, Some(15), "match both");
        event(&db, "c", None, 1, Some(10), "match");
        let page = search_for(&db, false, "match both", &[]);
        assert_eq!(ids(&page), ["a:2", "b:1", "c:1", "third:1"]);
        assert_eq!(
            page["rows"][3]["explain"]["variety"],
            json!(["root_rotation"])
        );
        assert_eq!(page["rows"][3]["explain"]["keyword_rank"], 3);
    }

    #[test]
    fn family_can_recover_a_relative_beyond_the_merge_cutoff() {
        let db = fixture();
        for id in ["one", "two", "three"] {
            event(&db, id, Some("root"), 1, Some(2), "match");
        }
        for n in 0..200 {
            event(&db, &format!("other{n}"), None, 1, Some(1), "match");
        }
        let merged = search(&db, false, &["absent"]);
        let family = &merged["rows"][0]["family"];
        assert_eq!(family["root"], "root");
        assert_eq!(family["input_truncated"], true);
        let scoped = search(&db, false, &["absent", "--family", "root"]);
        assert_eq!(ids(&scoped), ["one:1", "three:1", "two:1"]);
    }

    #[test]
    fn merged_search_rewards_consensus_once_per_distinct_query() {
        let db = fixture();
        event(&db, "first", None, 1, Some(30), "match");
        event(&db, "both", None, 1, Some(20), "match");
        event(&db, "second", None, 1, Some(30), "azure");
        event(&db, "both", None, 2, Some(20), "azure");
        for extra in [vec!["azure"], vec!["azure", "match", "match"]] {
            let page = search(&db, false, &extra);
            assert_eq!(ids(&page), ["both:1", "first:1", "second:1"]);
            assert_eq!(page["rows"][0]["explain"]["keyword_rank"], 2);
        }
    }

    #[test]
    fn merged_winner_keeps_the_event_rank_from_the_better_list() {
        let db = fixture();
        event(&db, "first", None, 1, Some(40), "match");
        event(&db, "other", None, 1, Some(30), "match");
        event(&db, "both", None, 1, Some(20), "match");
        event(&db, "second", None, 1, Some(40), "azure");
        event(&db, "second", None, 2, Some(30), "azure");
        event(&db, "both", None, 2, Some(20), "azure");
        let page = search(&db, false, &["azure"]);
        // Both events rank third, but the second list has only two Sessions.
        assert_eq!(ids(&page), ["both:2", "first:1", "second:1", "other:1"]);
        let hit = &page["rows"][0];
        assert_eq!(hit["matched_queries"], json!([1, 2]));
        assert_eq!(hit["explain"]["keyword_rank"], 3);
        assert_eq!(hit["explain"]["variety"], json!(["best_per_session"]));
    }

    #[test]
    fn merged_search_two_rank_62_hits_tie_one_first_place() {
        let db = fixture();
        for (n, term) in [(1, "match"), (2, "azure")] {
            for rank in 1..=60 {
                let session = format!("{term}-{rank}");
                event(&db, &session, None, n, Some(100 - rank), term);
            }
            event(&db, "ahead", None, n, Some(39), term);
            event(&db, "tied", None, n, Some(38), term);
        }
        // With k = 60, 2/121 beats 1/61 and 2/122 ties it in encounter order.
        let page = search(&db, false, &["azure"]);
        assert_eq!(
            &ids(&page)[..4],
            ["ahead:1", "match-1:1", "tied:1", "azure-1:2"]
        );
    }

    #[test]
    fn merged_search_breaks_ties_by_first_encounter_and_rotates_across_queries() {
        let db = fixture();
        event(&db, "lead", Some("root"), 1, Some(40), "match");
        event(&db, "lead", Some("root"), 2, Some(10), "amber azure");
        event(&db, "z", None, 1, Some(30), "match");
        event(&db, "a", Some("root"), 1, Some(20), "match");
        event(&db, "a", Some("root"), 2, Some(10), "amber");
        event(&db, "z", None, 2, Some(10), "azure");
        event(&db, "sibling", Some("root"), 1, None, "silver");
        event(&db, "last", None, 1, None, "coral");
        let page = search(&db, false, &["silver", "amber", "azure", "coral"]);
        assert_eq!(ids(&page), ["lead:1", "z:2", "a:2", "last:1", "sibling:1"]);
        assert_eq!(page["rows"][1]["matched_queries"], json!([1, 4]));
        assert_eq!(
            page["rows"][1]["explain"]["matched_words"],
            json!(["azure"])
        );
        assert_eq!(
            page["rows"][4]["explain"]["variety"],
            json!(["root_rotation"])
        );
    }

    #[test]
    fn ties_use_newest_then_numeric_ordinal_then_id() {
        let db = fixture();
        for (session, n, time) in [
            ("a", 1, None),
            ("b", 10, Some(1)),
            ("c", 2, Some(1)),
            ("d", 2, Some(1)),
            ("z", 3, Some(2)),
        ] {
            event(&db, session, None, n, time, "match");
        }
        assert_eq!(
            ids(&search(&db, false, &[])),
            ["z:3", "c:2", "d:2", "b:10", "a:1"]
        );
    }

    #[test]
    fn winning_proxy_keeps_its_citation_and_discloses_only_proven_aliases() {
        let db = fixture();
        db.execute_batch(
            "ATTACH ':memory:' AS usage;
             CREATE TABLE usage.meta(key,value);
             CREATE TABLE usage.sessions(id,data);
             CREATE TABLE usage.native_aliases(native_id,id);
             INSERT INTO usage.sessions VALUES('codex:x','{}');
             INSERT INTO usage.native_aliases VALUES('x','codex:x');",
        )
        .unwrap();
        event(&db, "acp:x", None, 1, Some(2), "match");
        event(&db, "codex:x", None, 1, Some(1), "match");
        db.execute("UPDATE events SET native='x'", []).unwrap();
        for extra in [vec![], vec!["match"]] {
            let detached = search(&db, false, &extra);
            assert_eq!(ids(&detached), ["acp:x:1", "codex:x:1"]);
            assert!(detached["rows"][0].get("canonical_session_id").is_none());
            let page = search(&db, true, &extra);
            assert_eq!(ids(&page), ["acp:x:1"]);
            let hit = &page["rows"][0];
            assert_eq!(hit["session_id"], "acp:x");
            assert_eq!(hit["canonical_session_id"], "codex:x");
            let mut scoped = extra;
            scoped.extend(["--session", hit["canonical_session_id"].as_str().unwrap()]);
            assert_eq!(ids(&search(&db, true, &scoped)), ["codex:x:1"]);
        }
    }

    #[test]
    fn usage_links_cross_unmatched_sessions_and_cycles_terminate() {
        let db = fixture();
        db.execute_batch(
            "ATTACH ':memory:' AS usage;
            CREATE TABLE usage.meta(key,value);
            CREATE TABLE usage.sessions(id,data);
            CREATE TABLE usage.native_aliases(native_id,id);
            INSERT INTO usage.native_aliases VALUES('x','codex:x');
            INSERT INTO usage.sessions VALUES
            ('codex:x','{\"parent_session_id\":\"middle\"}'),
            ('middle','{\"parent_session_id\":\"absent\"}'),
            ('y','{\"parent_session_id\":\"absent\"}');",
        )
        .unwrap();
        event(&db, "acp:x", None, 1, Some(5), "match");
        db.execute("UPDATE events SET native='x'", []).unwrap();
        event(&db, "codex:x", None, 1, Some(4), "match");
        event(&db, "y", None, 1, Some(3), "match");
        event(&db, "third", Some("absent"), 1, Some(3), "match");
        event(&db, "z", Some("cycle"), 1, Some(2), "match");
        event(&db, "cycle", Some("z"), 1, None, "absent");
        assert_eq!(
            ids(&search(&db, true, &[])),
            ["acp:x:1", "third:1", "z:1", "y:1"]
        );
        event(&db, "codex:x", None, 2, Some(3), "amber");
        let merged = search(&db, true, &["amber"]);
        assert_eq!(ids(&merged), ["acp:x:1", "third:1", "z:1", "y:1"]);
        assert_eq!(merged["rows"][0]["matched_queries"], json!([1, 2]));
        assert_eq!(merged["rows"][0]["family"]["root"], "absent");
        let scoped = search(&db, true, &["amber", "--family", "absent"]);
        assert_eq!(ids(&scoped), ["acp:x:1", "third:1", "y:1"]);
        assert!(scoped["rows"][0].get("family").is_none());
    }
}
