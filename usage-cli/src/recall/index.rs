//! Publish one snapshot. A failed source cannot publish half of a Session.
use super::native;
use crate::{
    error::{Failure, Result},
    model::{digest, timestamp},
    sources::{self, Source},
};
use louiselm_transcript::{Connections, Kind, read_session, records};
use rusqlite::{Connection, params};
use serde_json::Value;
use std::{
    collections::BTreeMap,
    fs::File,
    io::{BufReader, Read, Take},
};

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

pub(super) fn reader(source: &Source) -> Result<BufReader<Take<File>>> {
    let file = File::open(&source.path)?;
    let len = file.metadata()?.len();
    Ok(BufReader::new(file.take(len)))
}
fn connection_log(s: &Source) -> bool {
    s.format == "acp"
        && s.path
            .parent()
            .and_then(std::path::Path::file_name)
            .is_some_and(|p| p == "connections")
}
fn proxy(source: &Source, connections: &mut Connections) -> Result<Snapshot> {
    let mut data = Snapshot::default();
    if connection_log(source) {
        let report = connections.add(reader(source)?)?;
        data.newest = report.newest;
        for (_, gap) in report.gaps {
            data.gap(gap.code());
        }
        return Ok(data);
    }
    let mut id = source
        .path
        .parent()
        .filter(|p| {
            p.parent()
                .and_then(std::path::Path::file_name)
                .is_some_and(|p| p == "sessions")
        })
        .and_then(std::path::Path::file_name)
        .and_then(|v| v.to_str())
        .map(str::to_owned);
    if id.is_none() {
        // A single explicitly supplied archive can lack the sessions/<id> layout.
        records(reader(source)?, |_, row| {
            if id.is_none()
                && let Ok(row) = row
            {
                id = row["session_id"]
                    .as_str()
                    .or_else(|| row["payload"]["params"]["sessionId"].as_str())
                    .map(str::to_owned);
            }
        })?;
    }
    let Some(id) = id else {
        data.gap("missing_session_id");
        return Ok(data);
    };
    let t = read_session(&id, reader(source)?, connections)?;
    data.newest = t.report.newest;
    for (_, gap) in t.report.gaps {
        data.gap(gap.code());
    }
    let project = t
        .connection
        .and_then(|c| c.new["cwd"].as_str().map(str::to_owned));
    for event in t.events {
        let mut body = event.text;
        let tool = event
            .tool
            .map(|tool| {
                body = format!("{} {} {} {body}", tool.title, tool.kind, tool.status);
                tool.id
            })
            .or(event.output_of);
        data.events.push(Item {
            session: format!("acp:{id}"),
            native: id.clone(),
            line: event.line,
            time: event
                .timestamp
                .map(Value::String)
                .as_ref()
                .and_then(timestamp),
            project: project.clone(),
            parent: None,
            rpc: event.request,
            kind: event.kind,
            body,
            own_output: event.recall_output,
            tool,
        });
    }
    Ok(data)
}

fn number(n: u64) -> Result<i64> {
    i64::try_from(n).map_err(|_| Failure::storage("Record number exceeds SQLite range"))
}
fn publish(db: &Connection, s: &Source, snapshot: Snapshot, state: &str) -> Result<()> {
    db.execute(
        "INSERT INTO sources VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
         state=excluded.state, diagnostics=excluded.diagnostics,
         newest=CASE WHEN excluded.state IN ('indexed','partial') THEN excluded.newest ELSE newest END",
        params![s.id,s.format,s.path.to_str().ok_or_else(||Failure::storage("Source path must be UTF-8"))?,
            state,number(snapshot.newest)?,serde_json::to_string(&snapshot.gaps)?])?;
    if state != "indexed" && state != "partial" {
        return Ok(());
    }
    db.execute("DELETE FROM events WHERE source=?", [&s.id])?;
    let mut ordinals = BTreeMap::new();
    let mut insert = db.prepare(
        "INSERT INTO events VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
         ON CONFLICT(session,ordinal) DO NOTHING",
    )?;
    for e in snapshot.events {
        let ordinal = ordinals.entry(e.session.clone()).or_insert(0_i64);
        *ordinal += 1;
        let id = format!("{}:{ordinal}", e.session);
        let kind = match e.kind {
            Kind::User => "user",
            Kind::Agent => "agent",
            Kind::Thought => "thought",
            Kind::Call => "tool_call",
            Kind::Output => "tool_output",
            Kind::Plan => "plan",
        };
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
            *ordinal,
            e.time,
            e.project,
            e.parent,
            e.rpc,
            kind,
            e.body,
            e.own_output,
            e.tool,
            identity
        ])?;
        if added == 0 {
            db.execute(
                "UPDATE sources SET state='partial',
                diagnostics=json_set(diagnostics,'$.overlapping_session',1) WHERE id=?",
                [&s.id],
            )?;
        }
    }
    Ok(())
}

pub(super) fn import(db: &Connection, all: bool, explicit: &[String]) -> Result<()> {
    let mut sources = sources::discover(all, explicit)?;
    sources.sort_by_key(|s| !connection_log(s));
    let mut connections = Connections::default();
    for s in &sources {
        if matches!(s.format.as_str(), "louiselm" | "adapter") {
            if explicit
                .iter()
                .any(|e| e.split_once('=').is_some_and(|(key, _)| key == s.format))
            {
                return Err(Failure::query(
                    "Use acp, codex, claude, gemini, copilot or opencode",
                ));
            }
            continue;
        }
        if s.state != "present" {
            if s.state != "missing"
                || !all
                || explicit
                    .iter()
                    .any(|e| e.ends_with(&*s.path.to_string_lossy()))
            {
                publish(db, s, Snapshot::default(), &s.state)?;
            }
            continue;
        }
        let result = if s.format == "acp" {
            proxy(s, &mut connections)
        } else {
            native::read(s)
        };
        match result {
            Ok(data) => {
                let state = if data.gaps.is_empty() {
                    "indexed"
                } else {
                    "partial"
                };
                publish(db, s, data, state)?;
            }
            Err(error) => publish(db, s, Snapshot::default(), error.code)?,
        }
    }
    db.execute_batch(include_str!("mirrors.sql"))?;
    db.execute("UPDATE meta SET value=value+1 WHERE key='generation'", [])?;
    Ok(())
}
