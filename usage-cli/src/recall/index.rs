//! Publish one generation. Checkpoints never contain transcript bodies.
use super::{
    log::{Log, Position},
    native, proxy,
    redact::{Rules, VERSION},
};
use crate::{
    error::{Failure, Result},
    model::digest,
    sources::{self, Source},
};
use louiselm_transcript::Kind;
use rusqlite::{Connection, OptionalExtension, params};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub(super) struct Snapshot {
    pub events: Vec<Item>,
    pub newest: u64,
    pub gaps: BTreeMap<String, u64>,
}
impl Snapshot {
    pub fn gap(&mut self, code: &str) {
        *self.gaps.entry(code.into()).or_default() += 1;
    }
}
pub(super) struct Item {
    pub session: String,
    pub native: String,
    pub line: u64,
    pub time: Option<i64>,
    pub project: Option<String>,
    pub parent: Option<String>,
    pub rpc: Option<String>,
    pub kind: Kind,
    pub body: String,
    pub own_output: bool,
    pub tool: Option<String>,
}
impl Item {
    fn kind(&self) -> &'static str {
        match self.kind {
            Kind::User => "user",
            Kind::Agent => "agent",
            Kind::Thought => "thought",
            Kind::Call => "tool_call",
            Kind::Output => "tool_output",
            Kind::Plan => "plan",
        }
    }
    fn redact(&mut self, rules: &Rules) {
        self.body = rules.clean(&self.body);
        self.session = rules.clean(&self.session);
        self.native = rules.clean(&self.native);
        for field in [
            &mut self.project,
            &mut self.parent,
            &mut self.rpc,
            &mut self.tool,
        ]
        .into_iter()
        .flatten()
        {
            *field = rules.clean(field);
        }
    }
}

#[derive(Default)]
struct Previous {
    state: String,
    newest: u64,
    gaps: BTreeMap<String, u64>,
    position: Option<Position>,
    context: String,
}

fn number(n: u64) -> Result<i64> {
    i64::try_from(n).map_err(|_| Failure::storage("Record number exceeds SQLite range"))
}

fn unsigned(r: &rusqlite::Row, idx: usize) -> rusqlite::Result<u64> {
    let value = r.get::<_, i64>(idx)?;
    u64::try_from(value).map_err(|_| rusqlite::Error::IntegralValueOutOfRange(idx, value))
}

fn previous(db: &Connection, s: &Source) -> Result<Previous> {
    let row = db
        .query_row(
            "SELECT state,newest,diagnostics,digest,bytes,lines,context
         FROM sources LEFT JOIN checkpoints ON source=id WHERE id=?",
            [&s.id],
            |r| {
                let position = if let Some(digest) = r.get(3)? {
                    Some(Position {
                        digest,
                        bytes: unsigned(r, 4)?,
                        lines: unsigned(r, 5)?,
                    })
                } else {
                    None
                };
                let old = Previous {
                    state: r.get(0)?,
                    newest: unsigned(r, 1)?,
                    position,
                    context: r.get::<_, Option<String>>(6)?.unwrap_or_default(),
                    ..Previous::default()
                };
                Ok((old, r.get::<_, String>(2)?))
            },
        )
        .optional()?;
    let Some((mut old, gaps)) = row else {
        return Ok(Previous::default());
    };
    old.gaps = serde_json::from_str(&gaps)?;
    Ok(old)
}

struct Update {
    data: Snapshot,
    context: String,
    position: Position,
    base: u64,
    reason: &'static str,
}

fn context<T: Serialize>(state: &T, rules: &Rules) -> Result<String> {
    fn clean(value: &mut Value, rules: &Rules) {
        match value {
            Value::String(s) => *s = rules.clean(s),
            Value::Object(map) => {
                for v in map.values_mut() {
                    clean(v, rules);
                }
            }
            Value::Array(values) => {
                for v in values {
                    clean(v, rules);
                }
            }
            _ => (),
        }
    }
    let mut value = serde_json::to_value(state)?;
    clean(&mut value, rules);
    Ok(serde_json::to_string(&value)?)
}

struct Refresh<'a> {
    db: &'a Connection,
    rules: Rules,
    projects: proxy::Projects,
    forgotten: BTreeSet<String>,
    force: Option<&'static str>,
    preview: bool,
    changes: BTreeMap<&'static str, u64>,
    // Replacement can remove the last event for an ID. None rebuilds all mirrors.
    mirror_ids: Option<BTreeSet<String>>,
}

impl Refresh<'_> {
    fn opencode(&self, s: &Source, old: &Previous) -> Result<Option<Update>> {
        let data = native::opencode(s)?;
        let digest = digest(&serde_json::to_vec(
            &data
                .events
                .iter()
                .map(|e| {
                    (
                        &e.session,
                        &e.project,
                        &e.parent,
                        e.line,
                        e.time,
                        e.kind(),
                        &e.body,
                        &e.tool,
                    )
                })
                .collect::<Vec<_>>(),
        )?);
        if self.force.is_none()
            && old.newest == data.newest
            && old.position.as_ref().is_some_and(|p| p.digest == digest)
            && old.state == "indexed"
        {
            return Ok(None);
        }
        Ok(Some(Update {
            data,
            context: "{}".into(),
            position: Position {
                digest,
                ..Position::default()
            },
            base: 0,
            reason: self.force.unwrap_or("snapshot"),
        }))
    }

    fn read(&mut self, s: &Source, old: &mut Previous) -> Result<Option<Update>> {
        if s.format == "opencode" {
            return self.opencode(s, old);
        }
        let mut log = Log::open(s, old.position.take(), self.force)?;
        let unchanged = log.reason == "appended"
            && log.start.bytes == log.end.bytes
            && old.gaps.contains_key("incomplete_tail") == log.incomplete
            && matches!(old.state.as_str(), "indexed" | "partial");
        // Forget clears the parser context. Reconstruct it only if the
        // source changes, keeping an identical refresh a true no-op.
        if log.reason == "appended" && old.context == "null" {
            if unchanged {
                return Ok(None);
            }
            log.start = Position::default();
            log.reason = "cleared_context";
        }
        // A Gemini append can replace any earlier message and its tools.
        // Replay only this changed journal, keeping bodies out of checkpoints.
        if s.format == "gemini" && log.reason == "appended" && !unchanged {
            log.start = Position::default();
            log.reason = "journal_changed";
        }
        let append = log.reason == "appended";
        let base = log.start.lines;
        let (mut data, context) = if s.format == "acp" {
            let mut ctx: proxy::Context = if append {
                serde_json::from_str(&old.context)?
            } else {
                proxy::Context::default()
            };
            if proxy::connection_log(s) {
                if unchanged {
                    self.projects.extend(ctx.projects);
                    return Ok(None);
                }
                let data = proxy::connection(&mut log, &mut ctx)?;
                ctx.projects.retain(|key, _| !self.forgotten.contains(key));
                self.projects.extend(ctx.projects.clone());
                (data, context(&ctx, &self.rules)?)
            } else {
                let project = ctx
                    .id
                    .as_ref()
                    .and_then(|id| self.projects.get(&digest(id.as_bytes())));
                if append && let Some(project) = project {
                    let clean = project.as_deref().map(|p| self.rules.clean(p));
                    let repaired = self.db.execute(
                        "UPDATE events SET project=?1 WHERE source=?2 AND project IS NOT ?1",
                        params![clean, s.id],
                    )?;
                    if repaired > 0 {
                        *self.changes.entry("bindings").or_default() += 1;
                    }
                }
                if unchanged && !(project.is_some() && old.gaps.contains_key("missing_connection"))
                {
                    return Ok(None);
                }
                let mut data = proxy::session(s, &mut log, &mut ctx, &self.projects)?;
                if ctx
                    .id
                    .as_ref()
                    .is_some_and(|id| self.forgotten.contains(&digest(id.as_bytes())))
                {
                    data.gaps.remove("missing_connection");
                    ctx = proxy::Context::default();
                }
                (data, context(&ctx, &self.rules)?)
            }
        } else {
            if unchanged {
                return Ok(None);
            }
            let mut history = if append {
                serde_json::from_str(&old.context)?
            } else {
                native::History::default()
            };
            let data = native::read(s, log.suffix()?, base, &mut history)?;
            (data, context(&history, &self.rules)?)
        };
        if append {
            data.newest = data.newest.max(old.newest);
            for (name, count) in &old.gaps {
                if !matches!(
                    name.as_str(),
                    "incomplete_tail" | "missing_session_id" | "missing_connection"
                ) {
                    *data.gaps.entry(name.clone()).or_default() += count;
                }
            }
        }
        log.verify()?;
        if log.incomplete {
            data.gap("incomplete_tail");
        }
        Ok(Some(Update {
            data,
            context,
            position: log.end,
            base,
            reason: log.reason,
        }))
    }

    // A pruned log has no authoritative copy left. Apply stricter rules to
    // its surviving events and invalidate resume data before advancing version.
    fn resanitize(&self, s: &Source) -> Result<()> {
        self.db.execute(
            "UPDATE checkpoints SET digest='',context='{}' WHERE source=?",
            [&s.id],
        )?;
        self.db.execute(
            "UPDATE sources SET path=? WHERE id=?",
            params![self.rules.clean(&s.path.to_string_lossy()), s.id],
        )?;
        let mut select = self
            .db
            .prepare("SELECT id,body,tool,project,parent,rpc FROM events WHERE source=?")?;
        let mut rows = select.query([&s.id])?;
        while let Some(row) = rows.next()? {
            let clean = |i| -> rusqlite::Result<Option<String>> {
                Ok(row
                    .get::<_, Option<String>>(i)?
                    .map(|s| self.rules.clean(&s)))
            };
            let body = self.rules.clean(&row.get::<_, String>(1)?);
            let tool = clean(2)?;
            let identity = tool
                .as_ref()
                .map_or_else(|| digest(body.as_bytes()), |t| format!("tool:{t}"));
            self.db.execute(
                "UPDATE events SET body=?,tool=?,identity=?,project=?,parent=?,rpc=? WHERE id=?",
                params![
                    body,
                    tool,
                    identity,
                    clean(3)?,
                    clean(4)?,
                    clean(5)?,
                    row.get::<_, String>(0)?
                ],
            )?;
        }
        Ok(())
    }

    fn unavailable(&mut self, s: &Source, old: &Previous, state: &str) -> Result<()> {
        let state = if state == "missing" && old.position.is_some() {
            "retained"
        } else {
            state
        };
        if self.force == Some("redaction_changed") && old.position.is_some() {
            *self.changes.entry("redaction_changed").or_default() += 1;
            if !self.preview {
                self.resanitize(s)?;
            }
        }
        if self.preview && state == "retained" {
            *self.changes.entry("retained").or_default() += 1;
        }
        if state == old.state {
            return Ok(());
        }
        *self.changes.entry("unavailable").or_default() += 1;
        if !self.preview {
            self.db.execute("INSERT INTO sources VALUES(?,?,?,?,0,'{}') ON CONFLICT(id) DO UPDATE SET state=excluded.state",
            params![s.id,s.format,self.rules.clean(&s.path.to_string_lossy()),state])?;
        }
        Ok(())
    }

    fn source(&mut self, s: &Source) -> Result<()> {
        let mut old = previous(self.db, s)?;
        if s.state != "present" {
            return self.unavailable(s, &old, &s.state);
        }
        let mut update = match self.read(s, &mut old) {
            Ok(Some(update)) => update,
            Ok(None) => return Ok(()),
            Err(error) if self.force != Some("redaction_changed") => {
                return self.unavailable(s, &old, error.code);
            }
            Err(error) => return Err(error),
        };
        *self.changes.entry(update.reason).or_default() += 1;
        let data = &mut update.data;
        let input_events = data.events.len();
        data.events.retain(|e| {
            self.forgotten.is_empty() || {
                !self.forgotten.contains(&digest(e.native.as_bytes()))
                    && !self.forgotten.contains(&digest(e.session.as_bytes()))
            }
        });
        if data.events.len() != input_events {
            update.context = "null".into();
        }
        if self.preview {
            let before: u64 =
                self.db
                    .query_row("SELECT count(*) FROM events WHERE source=?", [&s.id], |r| {
                        unsigned(r, 0)
                    })?;
            *self.changes.entry("events_before").or_default() += before;
            *self.changes.entry("events_after").or_default() += data.events.len() as u64;
            return Ok(());
        }
        let state = if data.gaps.is_empty() {
            "indexed"
        } else {
            "partial"
        };
        let path = self.rules.clean(&s.path.to_string_lossy());
        let gaps = serde_json::to_string(&data.gaps)?;
        self.db.execute(
            "INSERT INTO sources VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
             path=excluded.path,state=excluded.state,
             diagnostics=excluded.diagnostics,newest=excluded.newest",
            params![s.id, s.format, path, state, number(data.newest)?, gaps],
        )?;
        let pos = update.position;
        self.db.execute(
            "INSERT OR REPLACE INTO checkpoints VALUES(?,?,?,?,?)",
            params![
                s.id,
                pos.digest,
                number(pos.bytes)?,
                number(pos.lines)?,
                update.context
            ],
        )?;
        if update.reason != "appended" {
            self.mirror_ids = None;
            self.db
                .execute("DELETE FROM events WHERE source=?", [&s.id])?;
        }
        for e in &mut data.events {
            e.redact(&self.rules);
            if let Some(ids) = &mut self.mirror_ids {
                ids.insert(e.native.clone());
            }
        }
        publish(self.db, s, &data.events, update.base)
    }
}

fn publish(db: &Connection, s: &Source, events: &[Item], base: u64) -> Result<()> {
    let mut ordinals = BTreeMap::new();
    let mut insert=db.prepare("INSERT INTO events VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(session,ordinal) DO NOTHING")?;
    for e in events {
        let mut rpc = e.rpc.clone();
        let ordinal = if e.line <= base {
            let (ordinal, prior, same): (i64, Option<String>, bool) = db.query_row(
                "SELECT ordinal,rpc,body=? AND own_output=? FROM events
                 WHERE source=? AND line=? AND kind=?",
                params![e.body, e.own_output, s.id, number(e.line)?, e.kind()],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )?;
            if same {
                continue;
            }
            rpc = prior;
            db.execute(
                "DELETE FROM events WHERE session=? AND ordinal=?",
                params![e.session, ordinal],
            )?;
            ordinal
        } else {
            let last = ordinals.entry(&e.session).or_insert(0_i64);
            if *last == 0 && base > 0 {
                *last = db.query_row(
                    "SELECT coalesce(max(ordinal),0) FROM events WHERE session=? AND source=?",
                    params![e.session, s.id],
                    |r| r.get(0),
                )?;
            }
            *last = last
                .checked_add(1)
                .ok_or_else(|| Failure::storage("Event ordinal exceeds SQLite range"))?;
            *last
        };
        let id = format!("{}:{ordinal}", e.session);
        let identity = e
            .tool
            .as_ref()
            .map_or_else(|| digest(e.body.as_bytes()), |id| format!("tool:{id}"));
        let added = insert.execute(params![
            id,
            e.session,
            e.native,
            s.id,
            number(e.line)?,
            ordinal,
            e.time,
            e.project,
            e.parent,
            rpc,
            e.kind(),
            e.body,
            e.own_output,
            e.tool,
            identity
        ])?;
        if added == 0 {
            db.execute("UPDATE sources SET state='partial',diagnostics=json_set(diagnostics,'$.overlapping_session',1) WHERE id=?",[&s.id])?;
        }
    }
    Ok(())
}

pub(super) fn outdated(db: &Connection) -> Result<bool> {
    Ok(db.query_row(
        "SELECT value!=? FROM meta WHERE key='redaction_version'",
        [VERSION],
        |r| r.get(0),
    )?)
}

pub(super) fn import(db: &Connection, all: bool, explicit: &[String]) -> Result<Value> {
    refresh(db, all, explicit, false, false)
}

fn known_sources(db: &Connection) -> Result<Vec<Source>> {
    Ok(db
        .prepare("SELECT id,format,path,state FROM sources")?
        .query_map([], |r| {
            Ok(Source {
                id: r.get(0)?,
                format: r.get(1)?,
                path: r.get::<_, String>(2)?.into(),
                state: r.get(3)?,
            })
        })?
        .collect::<rusqlite::Result<_>>()?)
}

pub(super) fn refresh(
    db: &Connection,
    all: bool,
    explicit: &[String],
    rebuild: bool,
    preview: bool,
) -> Result<Value> {
    let version = outdated(db)?;
    let force = if version {
        Some("redaction_changed")
    } else {
        rebuild.then_some("rebuilt")
    };
    let forgotten = db
        .prepare("SELECT id FROM forgotten")?
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let mut projects = proxy::Projects::new();
    if !version {
        let mut stmt = db.prepare(
            "SELECT j.key,j.value FROM checkpoints c, json_each(c.context,'$.projects') j",
        )?;
        for entry in stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))? {
            let (id, project) = entry?;
            projects.insert(id, project);
        }
    }
    let mut run = Refresh {
        db,
        rules: Rules::new()?,
        projects,
        forgotten,
        force,
        preview,
        changes: BTreeMap::new(),
        mirror_ids: (!version).then(BTreeSet::new),
    };
    let mut inputs = explicit.to_vec();
    let known = known_sources(db)?;
    if version || (rebuild && !all && inputs.is_empty()) {
        for s in &known {
            if s.path.to_string_lossy().contains("[REDACTED]") {
                return Err(Failure::query(
                    "Supply sensitive paths explicitly in a new --db",
                ));
            }
            inputs.push(format!("{}={}", s.format, s.path.display()));
        }
    }
    let (mut sources, directories) = sources::discover(all, &inputs)?;
    if !preview {
        let restored = crate::store::clear_missing_directories(db, &directories)?;
        if restored > 0 {
            run.changes.insert("restored_directories", restored as u64);
        }
    }
    for s in &known {
        if !s.path.try_exists()?
            && s.state != "missing"
            && !sources.iter().any(|other| other.id == s.id)
        {
            run.unavailable(s, &previous(db, s)?, "missing")?;
        }
    }
    sources.sort_by_key(|s| !proxy::connection_log(s));
    for s in &sources {
        let requested = inputs.iter().any(|e| {
            e.split_once('=')
                .is_some_and(|(key, path)| key == s.format && s.path == std::path::Path::new(path))
        });
        if matches!(s.format.as_str(), "louiselm" | "adapter") {
            if requested {
                return Err(Failure::query(
                    "Use acp, codex, claude, gemini, copilot or opencode",
                ));
            }
            continue;
        }
        let absent_default = all && !requested && !version && s.state == "missing";
        if !absent_default || known.iter().any(|k| k.id == s.id) {
            run.source(s)?;
        }
    }
    if !preview && (!run.changes.is_empty() || version) {
        if version {
            super::forget::purge(db)?;
            db.execute(
                "UPDATE meta SET value=? WHERE key='redaction_version'",
                [VERSION],
            )?;
        }
        changed(db, run.mirror_ids.as_ref())?;
    }
    if preview {
        run.changes.entry("events_before").or_default();
        run.changes.entry("events_after").or_default();
    }
    let mut changes = serde_json::to_value(run.changes)?;
    changes["dry_run"] = json!(preview);
    Ok(changes)
}

pub(super) fn changed(db: &Connection, mirror_ids: Option<&BTreeSet<String>>) -> Result<()> {
    if let Some(ids) = mirror_ids {
        // A streamed edit keeps its event ID but can shift later occurrences.
        // Recompute both sides of the pairing for the whole native ID.
        let mut clear = db.prepare(
            "DELETE FROM mirrors WHERE proxy IN (SELECT id FROM events WHERE native=?1)",
        )?;
        let mut pair = db.prepare(&format!(include_str!("mirrors.sql"), "AND native=?1"))?;
        for id in ids {
            clear.execute([id])?;
            pair.execute([id])?;
        }
    } else {
        db.execute("DELETE FROM mirrors", [])?;
        db.execute(&format!(include_str!("mirrors.sql"), ""), [])?;
    }
    db.execute("UPDATE meta SET value=value+1 WHERE key='generation'", [])?;
    Ok(())
}
