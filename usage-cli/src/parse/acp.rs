//! ACP frame lifecycles with explicitly observed prompt RPC associations.

use crate::{
    command,
    model::{Call, Evidence, Parsed, Session, output, timestamp},
};
use louiselm_transcript::{Frame, Gap, Wire};
use serde_json::Value;

#[derive(Default)]
pub(super) struct State {
    wire: Wire,
}

impl State {
    pub fn consume(&mut self, event: &Value, source: &str, line: u64, parsed: &mut Parsed) {
        let (session, native_call, update) = match self.wire.consume(event) {
            Ok(Frame::Tool(session, id, update)) => (session, id, update),
            Err(gap @ (Gap::Unassociated | Gap::MissingCall)) => {
                parsed.note(gap.code());
                return;
            }
            _ => return,
        };
        // Claude ACP explicitly identifies its native tool in this metadata. Its
        // session and tool-use IDs match the native history (verified local source).
        let claude = update["_meta"]["claudeCode"]["toolName"].is_string();
        let adapter = if claude { "claude" } else { "acp" };
        let session_id = format!("{adapter}:{session}");
        parsed
            .sessions
            .entry(session_id.clone())
            .or_insert_with(|| Session {
                id: session_id.clone(),
                native_id: session.to_owned(),
                adapter: adapter.to_owned(),
                ..Session::default()
            });
        let candidate_id = format!("{session_id}:call:{native_call}");
        // Later updates can omit metadata already supplied on the initial call.
        let id = if !claude
            && parsed
                .calls
                .contains_key(&format!("claude:{session}:call:{native_call}"))
        {
            format!("claude:{session}:call:{native_call}")
        } else {
            candidate_id
        };
        let call = parsed.calls.entry(id.clone()).or_insert_with(|| Call {
            id,
            session_id,
            native_session_id: session.to_owned(),
            adapter: adapter.to_owned(),
            rpc_request_id: self.wire.request(session).map(str::to_owned),
            level: "leaf".into(),
            status: "unobserved".into(),
            time: timestamp(&event["timestamp"]),
            ..Call::default()
        });
        if let Some(tool) = update["_meta"]["claudeCode"]["toolName"]
            .as_str()
            .or_else(|| update["name"].as_str())
        {
            tool.clone_into(&mut call.tool);
        }
        if call.tool.is_empty() {
            "<acp tool>".clone_into(&mut call.tool);
        }
        if let Some(status) = self.wire.tool_status(session, native_call, update) {
            status.clone_into(&mut call.status);
        }
        if let Some(cmd) = update["rawInput"]["command"]
            .as_str()
            .or_else(|| update["rawInput"]["cmd"].as_str())
        {
            command::extract(call, cmd);
        }
        if !update["rawOutput"].is_null() {
            output(call, &update["rawOutput"]);
        } else if !update["content"].is_null() {
            let texts: Vec<Value> = update["content"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|c| {
                    c["content"]["text"]
                        .as_str()
                        .map(|s| serde_json::json!({"text":s}))
                })
                .collect();
            output(call, &Value::Array(texts));
        }
        call.evidence.push(Evidence {
            source_id: source.into(),
            record: line,
            row_id: None,
        });
    }
}
