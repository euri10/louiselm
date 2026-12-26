//! ACP continuation. Store pointers into the verified prefix, never raw fragments.
use super::{
    index::{Item, Snapshot},
    log::Log,
};
use crate::{
    error::Result,
    model::{digest, timestamp},
    sources::Source,
};
use louiselm_transcript::{Builder, Connections, records};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    io::{BufRead, Read},
};

pub(super) type Projects = BTreeMap<String, Option<String>>;

#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Context {
    pub projects: Projects,
    pending: Option<String>,
    pub id: Option<String>,
    request: Option<String>,
    message: Option<u64>,
    tools: BTreeMap<String, Vec<u64>>,
    #[serde(default)]
    permissions: BTreeMap<String, String>,
}

pub(super) fn connection_log(s: &Source) -> bool {
    s.format == "acp"
        && s.path
            .parent()
            .and_then(std::path::Path::file_name)
            .is_some_and(|p| p == "connections")
}

pub(super) fn connection(log: &mut Log, ctx: &mut Context) -> Result<Snapshot> {
    let mut connections = Connections::default();
    let mut pending = ctx
        .pending
        .take()
        .map_or(Value::Null, |cwd| json!({"cwd":cwd}));
    let report = connections.add_continuation(log.suffix()?, &mut pending)?;
    ctx.pending = pending["cwd"].as_str().map(str::to_owned);
    for (id, info) in connections.bindings() {
        ctx.projects.insert(
            digest(id.as_bytes()),
            info.new["cwd"].as_str().map(str::to_owned),
        );
    }
    let mut data = Snapshot::default();
    if report.newest != 0 {
        data.newest = log.start.lines + report.newest;
    }
    for (_, gap) in report.gaps {
        data.gap(gap.code());
    }
    Ok(data)
}

fn tool(row: &Value) -> Option<String> {
    row["payload"]["params"]["update"]["toolCallId"]
        .as_str()
        .map(|t| digest(t.as_bytes()))
}

// Keep only hashed request -> tool associations while waiting for the reply.
// A later result must replay both permission frames with its earlier tool deltas.
fn remember_tool(ctx: &mut Context, row: &Value, line: u64) {
    let p = &row["payload"];
    let key =
        if p["method"] == "session/request_permission" && row["direction"] == "agent_to_client" {
            p["params"]["toolCall"]["toolCallId"].as_str().map(|id| {
                let key = digest(id.as_bytes());
                ctx.permissions
                    .insert(digest(p["id"].to_string().as_bytes()), key.clone());
                key
            })
        } else if p.get("method").is_none() && row["direction"] == "client_to_agent" {
            ctx.permissions
                .remove(&digest(p["id"].to_string().as_bytes()))
        } else {
            tool(row)
        };
    if let Some(key) = key {
        ctx.tools.entry(key).or_default().push(line);
    }
}

// Restore only open message pieces and tool deltas referenced by the suffix.
// Re-read from source so redaction can span the append boundary.
fn resume(log: &mut Log, id: &str, ctx: &mut Context) -> Result<Builder> {
    let mut builder = Builder::resume(id, ctx.request.take());
    let mut replay = BTreeSet::<u64>::new();
    if !ctx.tools.is_empty() {
        records(log.suffix()?, |_, row| {
            if let Ok(row) = row
                && let Some(key) = tool(&row)
                && let Some(lines) = ctx.tools.get(&key)
            {
                replay.extend(lines);
            }
        })?;
    }
    if replay.is_empty() && ctx.message.is_none() {
        return Ok(builder);
    }
    let lines = log.start.lines;
    let mut prefix = log.range(0, log.start.bytes)?;
    for line in 1..=lines {
        if replay.contains(&line) || ctx.message.is_some_and(|start| line >= start) {
            let mut record = Vec::new();
            (&mut prefix)
                .take(louiselm_transcript::MAX_RECORD)
                .read_until(b'\n', &mut record)?;
            records(record.as_slice(), |_, row| {
                builder.record(id, line, row.as_ref().map_err(|g| *g));
            })?;
        } else {
            prefix.skip_until(b'\n')?;
        }
    }
    Ok(builder)
}

pub(super) fn session(
    s: &Source,
    log: &mut Log,
    ctx: &mut Context,
    projects: &Projects,
) -> Result<Snapshot> {
    let mut data = Snapshot::default();
    let mut id = ctx.id.take().or_else(|| {
        s.path
            .parent()
            .filter(|p| {
                p.parent()
                    .and_then(std::path::Path::file_name)
                    .is_some_and(|p| p == "sessions")
            })
            .and_then(std::path::Path::file_name)
            .and_then(|v| v.to_str())
            .map(str::to_owned)
    });
    if id.is_none() {
        records(log.suffix()?, |_, row| {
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
    let project = projects.get(&digest(id.as_bytes()));
    if project.is_none() {
        data.gap("missing_connection");
    }
    let mut builder = resume(log, &id, ctx)?;
    let base = log.start.lines;
    records(log.suffix()?, |n, row| {
        let line = base + n;
        if let Ok(row) = &row {
            remember_tool(ctx, row, line);
        }
        builder.record(&id, line, row.as_ref().map_err(|g| *g));
    })?;
    ctx.request = builder.request(&id).map(str::to_owned);
    ctx.message = builder.open_message();
    let t = builder.finish();
    data.newest = t.report.newest;
    for (line, gap) in t.report.gaps {
        if line > base {
            data.gap(gap.code());
        }
    }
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
            project: project.cloned().flatten(),
            parent: None,
            rpc: event.request,
            kind: event.kind,
            body,
            own_output: event.recall_output,
            tool,
        });
    }
    ctx.id = Some(id);
    Ok(data)
}
