//! Synthetic order and values. Shapes from acp-llm-adapter src/logsink.rs
//! (`bind_session`), src/proxy.rs and `tests/fixtures/large_replay.lua`, captured
//! proxy/sessions/01a216fd-02eb-7862-9812-9e04427565f9/log.jsonl.
#![allow(clippy::unwrap_used, reason = "Static synthetic records")]
use louiselm_transcript::{Connections, Gap, Kind, read_session};
use serde_json::json;
const LOG: &[u8] = include_bytes!("proxy/sessions/demo/log.jsonl");
#[test]
fn joins_by_binding_and_keeps_citations() {
    let mut connections = Connections::default();
    let data = &include_bytes!("proxy/connections/example.jsonl")[..];
    assert_eq!(connections.add(data).unwrap().gaps, []);
    let t = read_session("demo", LOG, &connections).unwrap();
    assert_eq!(t.report.gaps, []);
    let info = t.connection.unwrap();
    assert_eq!(info.launch["program"], "example");
    assert_eq!(info.agent["name"], "demo-agent");
    assert_eq!(info.new["_meta"]["mode"], "test");
    assert_eq!(
        t.events,
        read_session("demo", LOG, &connections).unwrap().events
    );
    assert_eq!(
        t.events.iter().map(|e| e.kind).collect::<Vec<_>>(),
        [
            Kind::User,
            Kind::Thought,
            Kind::Call,
            Kind::Output,
            Kind::Plan,
            Kind::Agent
        ]
    );
    let call = t.events[2].tool.as_ref().unwrap();
    assert_eq!(
        (&*call.title, &*call.kind, &*call.status),
        ("list", "execute", "completed")
    );
    assert_eq!(t.events[3].text, "violet");
    assert_eq!(t.events[5].text, "violet found");
    assert_eq!(t.events[5].line, 7);
    assert_eq!(t.events[5].id, "acp:demo:6");
    let missing = read_session("demo", LOG, &Connections::default()).unwrap();
    assert_eq!(missing.events, t.events);
    assert_eq!(missing.report.gaps, [(0, Gap::MissingConnection)]);
}
fn chunk(kind: &str, text: &str) -> String {
    format!(
        "{}\n",
        json!({"kind":"frame","payload":{"method":"session/update","params":{"sessionId":"demo","update":{"sessionUpdate":kind,"content":{"type":"text","text":text}}}}})
    )
}
#[test]
fn every_unicode_partition_preserves_messages_and_following_ids() {
    for kind in [
        "agent_message_chunk",
        "agent_thought_chunk",
        "user_message_chunk",
    ] {
        let word = "aé🎨 z";
        for mask in 0..16 {
            let mut log = String::new();
            let mut start = 0;
            for (bit, (end, _)) in word.char_indices().skip(1).enumerate() {
                if mask & (1 << bit) != 0 {
                    log += &chunk(kind, &word[start..end]);
                    start = end;
                }
            }
            log += &chunk(kind, &word[start..]);
            log += &chunk(
                if kind == "agent_message_chunk" {
                    "user_message_chunk"
                } else {
                    "agent_message_chunk"
                },
                "after",
            );
            let t = read_session("demo", log.as_bytes(), &Connections::default()).unwrap();
            assert_eq!(t.events.len(), 2);
            assert_eq!(t.events[0].text, word);
            assert_eq!(t.events[1].id, "acp:demo:2");
        }
    }
}
#[test]
fn gaps_do_not_fabricate_or_bridge_messages() {
    let msg = chunk("agent_message_chunk", "one");
    let input = format!("{msg}bad\n{msg}{}{{", chunk("new_kind", "ignored"));
    let t = read_session("demo", input.as_bytes(), &Connections::default()).unwrap();
    assert_eq!(
        t.report.gaps,
        [
            (0, Gap::MissingConnection),
            (2, Gap::Malformed),
            (4, Gap::UnknownUpdate),
            (5, Gap::Incomplete)
        ]
    );
    assert_eq!(t.events.len(), 2);
}

#[test]
fn interleaved_calls_keep_their_own_deltas() {
    let mut data = String::new();
    for (tag, id, text) in [
        ("tool_call", "first", "a"),
        ("tool_call", "second", "b"),
        ("tool_call_update", "first", "c"),
    ] {
        let row = json!({"kind":"frame","session_id":"demo","payload":{"method":"session/update","params":{"update":{"sessionUpdate":tag,"toolCallId":id,"content":[{"type":"content","content":{"type":"text","text":text}}]}}}});
        data.push_str(&row.to_string());
        data.push('\n');
    }
    let t = read_session("demo", data.as_bytes(), &Connections::default()).unwrap();
    assert_eq!(t.events[1].text, "ac");
    assert_eq!(t.events[3].text, "b");
}

// Shapes from proxy/connections/d8e892b1-0fc4-4495-aa37-f655b5a2a810.jsonl
// and proxy/sessions/01a11558-9567-78e3-af85-3088d7b3b7cd/log.jsonl.
// Synthetic IDs. Keep prompt -> thought -> reply, with extra boundary probes.
#[test]
fn scalar_bindings_require_a_matching_nonempty_outer_id() {
    let mut connections = Connections::default();
    for (outer, payload) in [
        ("other", json!("demo")),
        ("", json!("")),
        ("demo", json!({"sessionId":"other"})),
    ] {
        let row = json!({"kind":"session-bound","session_id":outer,"payload":payload});
        let report = connections.add(format!("{row}\n").as_bytes()).unwrap();
        assert_eq!(report.gaps, [(1, Gap::Malformed)]);
    }
    assert_eq!(connections.bindings().count(), 0);
    let bind = b"{\"kind\":\"session-bound\",\"session_id\":\"demo\",\"payload\":\"demo\"}\n";
    assert_eq!(connections.add(&bind[..]).unwrap().gaps, []);
    assert_eq!(
        read_session("demo", LOG, &connections).unwrap().report.gaps,
        []
    );
}

#[test]
fn proxy_masks_are_gaps_and_split_messages() {
    let prompt = json!({"kind":"frame","session_id":"demo","payload":{
        "method":"session/prompt","params":{"prompt":"[REDACTED]"}
    }});
    let masked = |kind, value| {
        json!({"kind":"frame","session_id":"demo","payload":{
            "method":"session/update","params":{"update":{"sessionUpdate":kind,"content":value}}
        }})
    };
    let thought = masked("agent_thought_chunk", "[REDACTED]");
    let reply = masked("agent_message_chunk", "[REDACTED]");
    let bad = masked("agent_message_chunk", "unexpected");
    let piece = chunk("agent_message_chunk", "part");
    let input = format!("{prompt}\n{thought}\n{piece}{reply}\n{piece}{bad}\n");
    let t = read_session("demo", input.as_bytes(), &Connections::default()).unwrap();
    assert_eq!(t.events.len(), 2);
    assert_eq!(
        t.report
            .gaps
            .iter()
            .map(|(line, gap)| (*line, gap.code()))
            .collect::<Vec<_>>(),
        [
            (0, "missing_connection"),
            (1, "source_redacted"),
            (2, "source_redacted"),
            (4, "source_redacted"),
            (6, "malformed_record")
        ]
    );
}

#[test]
fn refusal_survives_partial_updates_in_transcript() {
    // Sanitized candidate evidence as in usage-cli/tests/attribution.rs, then synthetic deltas.
    let mut builder = louiselm_transcript::Builder::default();
    for (line, update) in [
        json!({"sessionUpdate":"tool_call_update","toolCallId":"a","status":"failed","_meta":{"claudeCode":{"nonExecutionKind":"permission-rule"}}}),
        json!({"sessionUpdate":"tool_call_update","toolCallId":"a","title":"updated"}),
        json!({"sessionUpdate":"tool_call_update","toolCallId":"b","status":"completed","_meta":{"claudeCode":{"nonExecutionKind":"permission-rule"}}}),
    ].iter().enumerate() {
        let row = json!({"kind":"frame","session_id":"demo","payload":{"method":"session/update","params":{"update":update}}});
        builder.record("demo",line as u64+1,Ok(&row));
    }
    let events = builder.finish().events;
    assert_eq!(events[0].tool.as_ref().unwrap().status, "denied");
    assert_eq!(events[1].tool.as_ref().unwrap().status, "completed");
}

#[test]
fn only_the_matching_selected_rejection_explains_a_failure() {
    // Synthetic response ordering. The selected ID and kind are independent of labels.
    let mut builder = louiselm_transcript::Builder::default();
    for (line, payload) in [
        json!({"method":"session/request_permission","id":7,"params":{"sessionId":"demo","toolCall":{"toolCallId":"a"},"options":[{"optionId":"n","kind":"reject_once"}]}}),
        json!({"method":"session/request_permission","id":"7","params":{"sessionId":"demo","toolCall":{"toolCallId":"b"},"options":[{"optionId":"n","kind":"allow_once","name":"reject"}]}}),
        json!({"id":"7","result":{"outcome":{"outcome":"selected","optionId":"n"}}}),
        json!({"id":7,"result":{"outcome":{"outcome":"selected","optionId":"n"}}}),
        json!({"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"b","status":"failed"}}}),
        json!({"method":"session/update","params":{"update":{"sessionUpdate":"tool_call_update","toolCallId":"a","status":"failed"}}}),
    ].iter().enumerate() {
        let direction = if payload["result"].is_object() {"client_to_agent"} else {"agent_to_client"};
        let row = json!({"kind":"frame","session_id":"demo","direction":direction,"payload":payload});
        builder.record("demo",line as u64+1,Ok(&row));
    }
    let events = builder.finish().events;
    assert_eq!(events[0].tool.as_ref().unwrap().status, "failed");
    assert_eq!(events[1].tool.as_ref().unwrap().status, "denied");
}
