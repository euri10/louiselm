//! Typed proxy log reconstruction.
//!
//! Readers consume only their supplied snapshots. Usage consumes the borrowed
//! wire projection and never needs to accumulate a transcript.
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    io::{self, BufRead, Read},
};

/// Why a recorded line or binding was unavailable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Gap {
    /// No binding for this Session.
    MissingConnection,
    /// Invalid JSON or consumed field.
    Malformed,
    /// The proxy replaced a prompt or message block with its redaction marker.
    SourceRedacted,
    /// Not newline terminated.
    Incomplete,
    /// Exceeds the record bound.
    Oversize,
    /// No corresponding update in this protocol version.
    UnknownUpdate,
    /// No usable Session id.
    Unassociated,
    /// Tool update without an id.
    MissingCall,
}
impl Gap {
    /// Stable usage diagnostic.
    #[must_use]
    pub fn code(self) -> &'static str {
        match self {
            Self::MissingConnection => "missing_connection",
            Self::Malformed => "malformed_record",
            Self::SourceRedacted => "source_redacted",
            Self::Incomplete => "incomplete_tail",
            Self::Oversize => "oversize_record",
            Self::UnknownUpdate => "unknown_update",
            Self::Unassociated => "unassociated_acp_update",
            Self::MissingCall => "missing_acp_call_id",
        }
    }
}
/// Maximum size of one JSON record, including the newline.
pub const MAX_RECORD: u64 = 32 * 1024 * 1024;

/// Visit bounded records and return the last complete JSON line number.
/// # Errors
/// Returns underlying read failures. Data gaps go to the visitor.
pub fn records(
    mut reader: impl BufRead,
    mut visit: impl FnMut(u64, Result<Value, Gap>),
) -> io::Result<u64> {
    let mut newest = 0;
    let mut bytes = Vec::new();
    for line in 1.. {
        bytes.clear();
        let n = reader
            .by_ref()
            .take(MAX_RECORD + 1)
            .read_until(b'\n', &mut bytes)?;
        if n == 0 {
            break;
        }
        let complete = bytes.last() == Some(&b'\n');
        let result = if n as u64 > MAX_RECORD {
            if !complete {
                reader.skip_until(b'\n')?;
            }
            Err(Gap::Oversize)
        } else if !complete {
            Err(Gap::Incomplete)
        } else {
            serde_json::from_slice(&bytes).map_err(|_| Gap::Malformed)
        };
        if result.is_ok() {
            newest = line;
        }
        visit(line, result);
    }
    Ok(newest)
}

/// Transcript text classes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// Submitted or replayed prompt.
    User,
    /// Agent reply.
    Agent,
    /// Reasoning.
    Thought,
    /// Tool invocation.
    Call,
    /// Tool result.
    Output,
    /// Plan entries.
    Plan,
}
/// Borrowed record with protocol routing resolved.
pub enum Frame<'a> {
    /// Session and prompt parameters.
    Prompt(&'a str, &'a Value),
    /// Session, tool id and delta.
    Tool(&'a str, &'a str, &'a Value),
    /// Session, message class and text.
    Piece(&'a str, Kind, &'a str),
    /// Session and entries.
    Plan(&'a str, &'a [Value]),
    /// Completed prompt.
    End,
    /// Non-transcript frame.
    Other,
}
/// Prompt ownership for a single log stream.
#[derive(Default)]
pub struct Wire {
    prompts: BTreeMap<String, String>,
    permissions: BTreeMap<(String, String), Permission>,
    rejected: BTreeSet<(String, String)>,
}

struct Permission {
    tool: String,
    reject: BTreeSet<String>,
}

impl Permission {
    fn parse(params: &Value) -> Option<Self> {
        let tool = params["toolCall"]["toolCallId"]
            .as_str()
            .filter(|id| !id.is_empty())?;
        let mut reject = BTreeSet::new();
        let mut ids = BTreeSet::new();
        for option in params["options"].as_array()? {
            let id = option["optionId"].as_str()?;
            if id.is_empty() || !ids.insert(id) {
                return None;
            }
            if matches!(
                option["kind"].as_str(),
                Some(
                    "reject_once"
                        | "reject_always"
                        | "reject_session"
                        | "deny_once"
                        | "deny_always"
                        | "deny_session"
                )
            ) {
                reject.insert(id.to_owned());
            }
        }
        Some(Self {
            tool: tool.to_owned(),
            reject,
        })
    }
}
impl Wire {
    /// The recorded request id, preserving JSON string vs number.
    #[must_use]
    pub fn request(&self, session: &str) -> Option<&str> {
        self.prompts.get(session).map(String::as_str)
    }
    /// Resolve a terminal delta once, leaving the Agent's payload untouched.
    /// Missing status preserves the previous result. Text is never evidence.
    #[must_use]
    pub fn tool_status<'a>(
        &mut self,
        session: &str,
        id: &str,
        update: &'a Value,
    ) -> Option<&'a str> {
        let status = update["status"].as_str()?;
        if !matches!(status, "failed" | "completed" | "cancelled") {
            return Some(status);
        }
        let rejected = self.rejected.remove(&(session.to_owned(), id.to_owned()));
        let kind = update["_meta"]["claudeCode"]["nonExecutionKind"].as_str();
        if status == "failed"
            && (rejected
                || matches!(
                    kind,
                    Some("permission-rule" | "user-rejected" | "automode-blocked")
                ))
        {
            return Some("denied");
        }
        Some(status)
    }

    /// Decode a frame and update request ownership.
    /// # Errors
    /// Returns a typed gap for unreadable transcript fields.
    pub fn consume<'a>(&mut self, row: &'a Value) -> Result<Frame<'a>, Gap> {
        let kind = row["kind"].as_str().ok_or(Gap::Malformed)?;
        if kind != "frame" {
            return Ok(Frame::Other);
        }
        let p = &row["payload"];
        let params = &p["params"];
        let outer = row["session_id"].as_str();
        let inner = params["sessionId"].as_str();
        if inner.is_some() && outer.is_some() && inner != outer {
            return Err(Gap::Malformed);
        }
        let session = inner
            .or(outer)
            .filter(|s| !s.is_empty())
            .ok_or(Gap::Unassociated);
        let id = p
            .get("id")
            .filter(|v| v.is_number() || v.is_string())
            .map(Value::to_string);
        match p["method"].as_str() {
            Some("session/prompt") => {
                let s = session?;
                self.permissions.retain(|(owner, _), _| owner != s);
                self.rejected.retain(|(owner, _)| owner != s);
                if let Some(id) = id {
                    self.prompts.insert(s.into(), id);
                }
                Ok(Frame::Prompt(s, params))
            }
            Some("session/request_permission") if row["direction"] == "agent_to_client" => {
                if let (Some(id), Some(permission)) = (id, Permission::parse(params)) {
                    self.permissions
                        .insert((session?.to_owned(), id), permission);
                }
                Ok(Frame::Other)
            }
            None if row["direction"] == "client_to_agent" => {
                if let (Some(s), Some(id)) = (outer, id)
                    && let Some(permission) = self.permissions.remove(&(s.to_owned(), id))
                {
                    let key = (s.to_owned(), permission.tool);
                    let outcome = &p["result"]["outcome"];
                    if p.get("error").is_none()
                        && outcome["outcome"] == "selected"
                        && outcome["optionId"]
                            .as_str()
                            .is_some_and(|id| permission.reject.contains(id))
                    {
                        self.rejected.insert(key);
                    } else {
                        self.rejected.remove(&key);
                    }
                }
                Ok(Frame::Other)
            }
            Some("session/update") => update(session?, &params["update"]),
            None if p.get("result").is_some() || p.get("error").is_some() => {
                if let Some(id) = id {
                    let before = self.prompts.len();
                    self.prompts
                        .retain(|s, r| *r != id || outer.is_some_and(|o| o != s));
                    if before != self.prompts.len() {
                        return Ok(Frame::End);
                    }
                }
                Ok(Frame::Other)
            }
            None => Err(Gap::Malformed),
            _ => Ok(Frame::Other),
        }
    }
}
fn update<'a>(s: &'a str, u: &'a Value) -> Result<Frame<'a>, Gap> {
    let kind = match u["sessionUpdate"].as_str().ok_or(Gap::Malformed)? {
        "agent_message_chunk" => Kind::Agent,
        "user_message_chunk" => Kind::User,
        "agent_thought_chunk" => Kind::Thought,
        "tool_call" | "tool_call_update" => {
            let id = u["toolCallId"]
                .as_str()
                .filter(|s| !s.is_empty())
                .ok_or(Gap::MissingCall)?;
            return Ok(Frame::Tool(s, id, u));
        }
        "plan" => {
            return Ok(Frame::Plan(
                s,
                u["entries"].as_array().ok_or(Gap::Malformed)?,
            ));
        }
        "available_commands_update"
        | "current_mode_update"
        | "config_option_update"
        | "session_info_update"
        | "usage_update"
        | "compaction_update" => return Ok(Frame::Other),
        _ => return Err(Gap::UnknownUpdate),
    };
    let content = &u["content"];
    if content == "[REDACTED]" {
        return Err(Gap::SourceRedacted);
    }
    match content["type"].as_str() {
        Some("text") => Ok(Frame::Piece(
            s,
            kind,
            content["text"].as_str().ok_or(Gap::Malformed)?,
        )),
        Some("image" | "audio" | "resource" | "resource_link") => Ok(Frame::Other),
        _ => Err(Gap::Malformed),
    }
}

/// Construction evidence scoped to one Session binding.
#[derive(Clone, Default, Debug)]
pub struct Connection {
    /// Launch payload.
    pub launch: Value,
    /// Initialize result's agentInfo.
    pub agent: Value,
    /// session/new parameters including _meta.
    pub new: Value,
}
/// Bindings collected before reading Session logs.
#[derive(Default)]
pub struct Connections(BTreeMap<String, Connection>);
impl Connections {
    /// Session bindings observed in the supplied logs.
    pub fn bindings(&self) -> impl Iterator<Item = (&str, &Connection)> {
        self.0.iter().map(|(id, info)| (id.as_str(), info))
    }

    /// Ingest one connection log, returning physical line gaps.
    /// # Errors
    /// Propagates read failures.
    pub fn add(&mut self, reader: impl BufRead) -> io::Result<Report> {
        self.add_continuation(reader, &mut Value::Null)
    }

    /// As [`Self::add`], carrying pending `session/new` parameters across reads.
    /// Launch and initialize evidence is local to this segment.
    /// # Errors
    /// Propagates read failures.
    pub fn add_continuation(
        &mut self,
        reader: impl BufRead,
        pending: &mut Value,
    ) -> io::Result<Report> {
        let mut info = Connection {
            new: pending.take(),
            ..Connection::default()
        };
        let mut init = None;
        let mut gaps = Vec::new();
        let newest = records(reader, |line, row| {
            let row = match row {
                Ok(r) => r,
                Err(g) => {
                    gaps.push((line, g));
                    return;
                }
            };
            let p = &row["payload"];
            match row["kind"].as_str() {
                Some("launch") => info.launch = p.clone(),
                Some("frame") => match p["method"].as_str() {
                    Some("initialize") => init = p.get("id").cloned(),
                    Some("session/new") => info.new = p["params"].clone(),
                    None if init.is_some() && init.as_ref() == p.get("id") => {
                        info.agent = p["result"]["agentInfo"].clone();
                        init = None;
                    }
                    _ => (),
                },
                Some("session-bound") => {
                    let id = p.as_str().or_else(|| p["sessionId"].as_str());
                    if let Some(s) = id.filter(|s| !s.is_empty() && row["session_id"] == **s) {
                        let entry = self.0.entry(s.into()).or_default();
                        if entry.launch.is_null() || !info.new.is_null() {
                            *entry = info.clone();
                        }
                        info.new = Value::Null;
                    } else {
                        gaps.push((line, Gap::Malformed));
                    }
                }
                None => gaps.push((line, Gap::Malformed)),
                _ => (),
            }
        })?;
        *pending = info.new;
        Ok(Report { newest, gaps })
    }
}

/// Latest observed tool fields.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Tool {
    /// Protocol id.
    pub id: String,
    /// Human title.
    pub title: String,
    /// Operation category.
    pub kind: String,
    /// Latest status.
    pub status: String,
}
/// A logical event in first-observation order.
#[derive(Debug, PartialEq, Eq)]
pub struct Event {
    /// Session plus logical ordinal.
    pub id: String,
    /// First physical line.
    pub line: u64,
    /// Timestamp as recorded.
    pub timestamp: Option<String>,
    /// Prompt RPC if observed.
    pub request: Option<String>,
    /// Text class.
    pub kind: Kind,
    /// Reconstructed text.
    pub text: String,
    /// Invocation metadata.
    pub tool: Option<Tool>,
    /// Originating tool id for a result.
    pub output_of: Option<String>,
    /// Output produced by Recall itself.
    pub recall_output: bool,
}
/// Reconstructed Session and any incomplete evidence.
#[derive(Default)]
pub struct Transcript {
    /// Matching launch and negotiation.
    pub connection: Option<Connection>,
    /// Ordered transcript.
    pub events: Vec<Event>,
    /// Source freshness and diagnostics.
    pub report: Report,
}
/// Physical coverage of a single input stream.
#[derive(Default)]
pub struct Report {
    /// Last newline-terminated JSON record, zero for none.
    pub newest: u64,
    /// One-based gaps. Zero denotes the missing binding.
    pub gaps: Vec<(u64, Gap)>,
}
/// Incremental reconstruction for one Session. Feed only complete records.
/// A caller resuming from a checkpoint may replay unfinished message pieces
/// and earlier frames of the tools being updated before feeding new records.
#[derive(Default)]
pub struct Builder {
    wire: Wire,
    result: Transcript,
    calls: BTreeMap<String, usize>,
    outputs: BTreeMap<String, usize>,
    piece: Option<Kind>,
}
impl Builder {
    /// Restore prompt ownership using the previous recorded JSON request id.
    #[must_use]
    pub fn resume(session: &str, request: Option<String>) -> Self {
        let mut builder = Self::default();
        if let Some(id) = request {
            builder.wire.prompts.insert(session.into(), id);
        }
        builder
    }

    /// Request still active after the latest complete record.
    #[must_use]
    pub fn request(&self, session: &str) -> Option<&str> {
        self.wire.request(session)
    }

    /// First line of a message that another piece may extend.
    #[must_use]
    pub fn open_message(&self) -> Option<u64> {
        self.piece
            .and_then(|_| self.result.events.last().map(|e| e.line))
    }

    /// Consume a physical line, preserving gaps as message boundaries.
    pub fn record(&mut self, session: &str, line: u64, row: Result<&Value, Gap>) {
        if row.is_ok() {
            self.result.report.newest = line;
        }
        if let Err(gap) = row.and_then(|v| self.consume(session, line, v)) {
            self.piece = None;
            self.result.report.gaps.push((line, gap));
        }
    }

    /// Yield events and gaps in physical order.
    #[must_use]
    pub fn finish(self) -> Transcript {
        self.result
    }

    fn push(&mut self, s: &str, line: u64, row: &Value, kind: Kind, text: String) -> usize {
        let index = self.result.events.len();
        self.result.events.push(Event {
            id: format!("acp:{s}:{}", index + 1),
            line,
            timestamp: row["timestamp"].as_str().map(str::to_owned),
            request: self.wire.request(s).map(str::to_owned),
            kind,
            text,
            tool: None,
            output_of: None,
            recall_output: false,
        });
        index
    }
    fn consume(&mut self, s: &str, line: u64, row: &Value) -> Result<(), Gap> {
        if row["session_id"].as_str().is_some_and(|v| v != s) {
            return Err(Gap::Unassociated);
        }
        let frame = self.wire.consume(row)?;
        match frame {
            Frame::Prompt(id, _)
            | Frame::Tool(id, _, _)
            | Frame::Piece(id, _, _)
            | Frame::Plan(id, _)
                if id != s =>
            {
                return Err(Gap::Unassociated);
            }
            Frame::Piece(_, kind, text) => {
                if self.piece == Some(kind)
                    && let Some(last) = self.result.events.last_mut()
                {
                    last.text.push_str(text);
                } else {
                    self.push(s, line, row, kind, text.into());
                }
                self.piece = Some(kind);
                return Ok(());
            }
            Frame::Prompt(_, params) => {
                if params["prompt"] == "[REDACTED]" {
                    return Err(Gap::SourceRedacted);
                }
                let blocks = params["prompt"].as_array().ok_or(Gap::Malformed)?;
                let text = blocks
                    .iter()
                    .filter(|b| b["type"] == "text")
                    .map(|b| b["text"].as_str().ok_or(Gap::Malformed))
                    .collect::<Result<String, _>>()?;
                if !text.is_empty() {
                    self.push(s, line, row, Kind::User, text);
                }
            }
            Frame::Tool(_, id, u) => self.tool(s, line, row, id, u)?,
            Frame::Plan(_, entries) => {
                let plan = entries
                    .iter()
                    .map(|e| e["content"].as_str().ok_or(Gap::Malformed))
                    .collect::<Result<Vec<_>, _>>()?
                    .join("\n");
                self.push(s, line, row, Kind::Plan, plan);
            }
            Frame::End => (),
            Frame::Other => return Ok(()),
        }
        self.piece = None;
        Ok(())
    }
    fn tool(&mut self, s: &str, line: u64, row: &Value, id: &str, u: &Value) -> Result<(), Gap> {
        let mut text = String::new();
        if let Some(blocks) = u.get("content") {
            for b in blocks.as_array().ok_or(Gap::Malformed)? {
                if b["content"]["type"] == "text" {
                    text.push_str(b["content"]["text"].as_str().ok_or(Gap::Malformed)?);
                }
            }
        }
        if text.is_empty() && !u["rawOutput"].is_null() {
            text = render(&u["rawOutput"]);
        }
        let idx = if let Some(&idx) = self.calls.get(id) {
            idx
        } else {
            let idx = self.push(s, line, row, Kind::Call, String::new());
            self.calls.insert(id.into(), idx);
            idx
        };
        let call = &mut self.result.events[idx];
        let tool = call.tool.get_or_insert_with(|| Tool {
            id: id.into(),
            ..Tool::default()
        });
        for (key, field) in [("title", &mut tool.title), ("kind", &mut tool.kind)] {
            if let Some(value) = u[key].as_str() {
                value.clone_into(field);
            }
        }
        if let Some(status) = self.wire.tool_status(s, id, u) {
            status.clone_into(&mut tool.status);
        }
        if !u["rawInput"].is_null() {
            call.text = render(&u["rawInput"]);
        }
        let recall =
            call.text.contains("louiselm-recall") || tool.title.contains("louiselm-recall");
        if !text.is_empty() {
            if let Some(&out) = self.outputs.get(id) {
                self.result.events[out].text.push_str(&text);
            } else {
                let out = self.push(s, line, row, Kind::Output, text);
                self.result.events[out].output_of = Some(id.into());
                self.outputs.insert(id.into(), out);
            }
        }
        if let Some(&out) = self.outputs.get(id) {
            self.result.events[out].recall_output |= recall;
        }
        Ok(())
    }
}
fn render(value: &Value) -> String {
    value
        .as_str()
        .map_or_else(|| value.to_string(), str::to_owned)
}

/// Rebuild one Session. Chunking changes physical citations but never logical ids.
/// # Errors
/// Returns underlying read failures.
pub fn read_session(
    session: &str,
    reader: impl BufRead,
    connections: &Connections,
) -> io::Result<Transcript> {
    let mut b = Builder::default();
    b.result.connection = connections.0.get(session).cloned();
    if b.result.connection.is_none() {
        b.result.report.gaps.push((0, Gap::MissingConnection));
    }
    records(reader, |line, row| {
        b.record(session, line, row.as_ref().map_err(|g| *g));
    })?;
    Ok(b.result)
}
