//! Native transcript content. Never infer Provider or Agent from a model.
use super::index::{Item, Snapshot};
use crate::{
    error::{Failure, Result},
    model::{digest, text, timestamp},
    sources::Source,
};
use louiselm_transcript::{Kind, MAX_RECORD, records};
use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use serde_json::{Value, value::RawValue};
use std::{
    collections::{BTreeMap, BTreeSet},
    io::{BufRead, Read},
};

#[derive(Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct History {
    #[serde(skip)]
    data: Snapshot,
    session: String,
    native: String,
    forked_from: Option<String>,
    parent: Option<String>,
    project: Option<String>,
    #[serde(skip)]
    time: Option<i64>,
    recall: BTreeSet<String>,
    seen: BTreeSet<String>,
}
impl History {
    fn bind(&mut self, format: &str, id: &Value, project: &Value) {
        if let Some(native) = text(id) {
            self.session = format!("{format}:{native}");
            self.native = native;
            self.parent = None;
        }
        if let Some(path) = text(project) {
            self.project = Some(path);
        }
    }
    fn emit(&mut self, kind: Kind, body: String, tool: Option<String>) {
        if body.is_empty() {
            return;
        }
        if self.native.is_empty() {
            self.data.gap("missing_session_id");
            return;
        }
        if kind == Kind::Call
            && body.contains("louiselm-recall")
            && let Some(id) = &tool
        {
            self.recall.insert(digest(id.as_bytes()));
        }
        let own_output = kind == Kind::Output
            && tool
                .as_ref()
                .is_some_and(|t| self.recall.contains(&digest(t.as_bytes())));
        self.data.events.push(Item {
            session: self.session.clone(),
            native: self.native.clone(),
            line: self.data.newest,
            time: self.time,
            project: self.project.clone(),
            parent: self.parent.clone(),
            rpc: None,
            kind,
            body,
            own_output,
            tool,
        });
    }
    fn call(&mut self, id: &Value, name: &Value, args: &Value) {
        self.emit(
            Kind::Call,
            format!("{} {}", name.as_str().unwrap_or_default(), content(args)),
            text(id),
        );
    }
    fn message(&mut self, role: &Value, parts: &Value) {
        let kind = match role.as_str() {
            Some("user") => Kind::User,
            Some("assistant" | "gemini") => Kind::Agent,
            _ => return,
        };
        if let Some(parts) = parts.as_array() {
            for p in parts {
                match p["type"].as_str() {
                    Some("tool_use") => self.call(&p["id"], &p["name"], &p["input"]),
                    Some("tool_result") => self.emit(
                        Kind::Output,
                        content(&p["content"]),
                        text(&p["tool_use_id"]),
                    ),
                    Some("thinking") => self.emit(Kind::Thought, content(&p["thinking"]), None),
                    _ => self.emit(kind, content(&p["text"]), None),
                }
            }
        } else {
            self.emit(kind, content(parts), None);
        }
    }
    fn codex(&mut self, v: &Value) {
        if crate::parse::codex::copied_header(v, &mut self.forked_from) {
            return;
        }
        let p = &v["payload"];
        match v["type"].as_str() {
            Some("session_meta") => self.bind("codex", &p["id"], &p["cwd"]),
            Some("turn_context") => self.bind("codex", &Value::Null, &p["cwd"]),
            Some("response_item") => match p["type"].as_str() {
                Some("message") => self.message(&p["role"], &p["content"]),
                Some("function_call" | "custom_tool_call") => self.call(
                    &p["call_id"],
                    &p["name"],
                    p.get("arguments").unwrap_or(&p["input"]),
                ),
                Some("function_call_output" | "custom_tool_call_output") => {
                    self.emit(Kind::Output, content(&p["output"]), text(&p["call_id"]));
                }
                Some("reasoning") => self.emit(Kind::Thought, content(&p["summary"]), None),
                _ => (),
            },
            _ => (),
        }
    }
    fn copilot(&mut self, v: &Value) {
        let p = &v["data"];
        match v["type"].as_str() {
            Some("session.start") => self.bind("copilot", &p["sessionId"], &p["context"]["cwd"]),
            Some("user.message") => self.emit(Kind::User, content(&p["content"]), None),
            Some("assistant.message") => self.emit(Kind::Agent, content(&p["content"]), None),
            Some("tool.execution_start") => {
                self.call(&p["toolCallId"], &p["toolName"], &p["arguments"]);
            }
            Some("tool.execution_complete") => self.emit(
                Kind::Output,
                content(&p["result"]["content"]),
                text(&p["toolCallId"]),
            ),
            _ => (),
        }
    }
    fn gemini_message(&mut self, msg: &Value) {
        self.time = timestamp(&msg["timestamp"]);
        self.message(&msg["type"], &msg["content"]);
        if let Some(tools) = msg["toolCalls"].as_array() {
            for t in tools {
                self.call(&t["id"], &t["name"], &t["args"]);
                self.emit(Kind::Output, content(&t["result"]), text(&t["id"]));
            }
        }
    }
    fn consume(&mut self, format: &str, line: u64, v: &Value) {
        self.data.newest = line;
        self.time = timestamp(&v["timestamp"]);
        match format {
            "codex" => self.codex(v),
            "claude" => {
                self.bind("claude", &v["sessionId"], &v["cwd"]);
                if let Some(child) = text(&v["agentId"]) {
                    self.parent = Some(self.session.clone());
                    self.session = format!("{}:agent:{child}", self.session);
                }
                if let Some(id) = text(&v["uuid"])
                    && !self.seen.insert(digest(id.as_bytes()))
                {
                    return;
                }
                self.message(&v["type"], &v["message"]["content"]);
            }
            "copilot" => self.copilot(v),
            _ => self.data.gap("unsupported_format"),
        }
    }
}
// Keep first appearance order but take the last contents of each message.
#[derive(Default)]
struct Gemini {
    positions: BTreeMap<(String, String), usize>,
    messages: Vec<Vec<Item>>,
}

impl Gemini {
    fn document(&mut self, h: &mut History, bytes: &[u8]) -> Result<()> {
        #[derive(Deserialize)]
        struct Document<'a> {
            #[serde(borrow, rename = "$set")]
            set: Option<Box<Document<'a>>>,
            #[serde(default, rename = "sessionId")]
            session: Value,
            #[serde(default)]
            directories: Value,
            #[serde(borrow)]
            messages: Option<Vec<&'a RawValue>>,
        }

        let doc: Document = serde_json::from_slice(bytes)?;
        let doc = doc.set.as_deref().unwrap_or(&doc);
        let Some(messages) = &doc.messages else {
            self.consume(h, 1, &serde_json::from_slice(bytes)?);
            return Ok(());
        };
        h.bind("gemini", &doc.session, &doc.directories[0]);
        h.data.newest = 1;
        // Borrowed JSON points into the original file, even for repeated or
        // escaped text. Count each newline once on the way to each message.
        let mut offset = 0;
        for raw in messages {
            let range = bytes
                .subslice_range(raw.get().as_bytes())
                .ok_or_else(|| Failure::storage("Cannot locate Gemini message"))?;
            h.data.newest += bytes[offset..range.start].split(|&b| b == b'\n').count() as u64 - 1;
            offset = range.start;
            self.message(h, &serde_json::from_str(raw.get())?);
        }
        Ok(())
    }

    fn consume(&mut self, h: &mut History, line: u64, row: &Value) {
        let v = row.get("$set").unwrap_or(row);
        h.data.newest = line;
        h.bind("gemini", &v["sessionId"], &v["directories"][0]);
        let messages = if let Some(messages) = v["messages"].as_array() {
            self.positions.clear();
            self.messages.clear();
            h.recall.clear();
            messages.as_slice()
        } else if v["id"].is_string() {
            std::slice::from_ref(v)
        } else {
            return;
        };
        for msg in messages {
            self.message(h, msg);
        }
    }

    fn message(&mut self, h: &mut History, msg: &Value) {
        let next = self.messages.len();
        let position = text(&msg["id"]).map_or(next, |id| {
            *self
                .positions
                .entry((h.session.clone(), id))
                .or_insert(next)
        });
        h.gemini_message(msg);
        let events = std::mem::take(&mut h.data.events);
        if position == next {
            self.messages.push(events);
        } else {
            self.messages[position] = events;
        }
    }
}

fn content(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        Value::Array(a) => a
            .iter()
            .map(|p| content(p.get("text").unwrap_or(p)))
            .collect(),
        _ => v.to_string(),
    }
}
pub(super) fn read(
    s: &Source,
    input: impl BufRead,
    lines: u64,
    h: &mut History,
) -> Result<Snapshot> {
    if s.format == "gemini" {
        let mut gemini = Gemini::default();
        if s.path.extension().is_some_and(|e| e == "json") {
            let mut bytes = Vec::new();
            input.take(MAX_RECORD + 1).read_to_end(&mut bytes)?;
            if bytes.len() as u64 > MAX_RECORD {
                h.data.gap("oversize_record");
            } else {
                gemini.document(h, &bytes)?;
            }
        } else {
            records(input, |line, row| match row {
                Ok(v) => gemini.consume(h, line, &v),
                Err(g) => h.data.gap(g.code()),
            })?;
        }
        h.data.events = gemini.messages.into_iter().flatten().collect();
    } else {
        records(input, |line, row| match row {
            Ok(v) => h.consume(&s.format, lines + line, &v),
            Err(g) => h.data.gap(g.code()),
        })?;
    }
    if h.native.is_empty() {
        h.data.gap("missing_session_id");
    }
    Ok(std::mem::take(&mut h.data))
}
pub(super) fn opencode(s: &Source) -> Result<Snapshot> {
    let db = Connection::open_with_flags(&s.path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut stmt = db.prepare(
        "SELECT s.id,s.directory,s.parent_id,m.data,p.data,p.time_created FROM part p
        JOIN message m ON m.id=p.message_id AND m.session_id=p.session_id
        JOIN session s ON s.id=p.session_id ORDER BY p.time_created,p.id",
    )?;
    let mut rows = stmt.query([])?;
    let mut h = History::default();
    while let Some(row) = rows.next()? {
        h.data.newest += 1;
        h.native = row.get(0)?;
        h.session = format!("opencode:{}", h.native);
        h.project = row.get(1)?;
        h.parent = row
            .get::<_, Option<String>>(2)?
            .map(|p| format!("opencode:{p}"));
        let msg: Value = serde_json::from_str(&row.get::<_, String>(3)?)?;
        let p: Value = serde_json::from_str(&row.get::<_, String>(4)?)?;
        h.time = row.get(5)?;
        match p["type"].as_str() {
            Some("text") => h.message(&msg["role"], &p["text"]),
            Some("reasoning") => h.emit(Kind::Thought, content(&p["text"]), None),
            Some("tool") => {
                h.call(&p["callID"], &p["tool"], &p["state"]["input"]);
                h.emit(
                    Kind::Output,
                    content(&p["state"]["output"]),
                    text(&p["callID"]),
                );
            }
            _ => (),
        }
    }
    Ok(h.data)
}
