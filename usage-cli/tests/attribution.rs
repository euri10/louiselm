//! Historical cohorts and ACP RPC identity; never a timestamp guess.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    reason = "Controlled disposable fixtures"
)]

mod common;
use common::Fixture;
use rusqlite::Connection;
use serde_json::{Value, json};

fn turns(fixture: &Fixture) -> String {
    let path = fixture.0.join("turns.sqlite3");
    let db = Connection::open(&path).unwrap();
    db.execute_batch("CREATE TABLE turns(id TEXT PRIMARY KEY,agent TEXT,provider TEXT,acp_session_id TEXT,prepared_at TEXT,options TEXT,model TEXT,cost_baseline TEXT);
      CREATE TABLE turn_events(turn_id TEXT,sequence INTEGER,observed_at TEXT,kind TEXT,data TEXT);
      CREATE TABLE option_events(id TEXT,turn_id TEXT);
      INSERT INTO turns VALUES('durable-a','configured-agent','Access service','session-a','2026-09-17T08:00:00Z','{\"effort\":\"high\"}','\"model-a\"',NULL);
      INSERT INTO turns VALUES('durable-b','configured-agent','Access service','session-a','2026-09-17T08:01:00Z','{\"effort\":\"high\"}','\"model-a\"',NULL);
      INSERT INTO turn_events VALUES('durable-a',1,'2026-09-17T08:00:00Z','dispatch','{\"request_id\":8}');
      INSERT INTO turn_events VALUES('durable-a',2,'2026-09-17T08:00:02Z','outcome','{\"outcome\":\"completed\",\"peer_response\":true,\"usage\":{\"input_tokens\":100,\"output_tokens\":10}}');
      INSERT INTO turn_events VALUES('durable-b',1,'2026-09-17T08:01:00Z','dispatch','{\"request_id\":9}');
      INSERT INTO turn_events VALUES('durable-b',2,'2026-09-17T08:01:02Z','outcome','{\"outcome\":\"completed\",\"peer_response\":true}');
      INSERT INTO option_events VALUES('changed-and-returned','durable-b');").unwrap();
    format!("louiselm={}", path.display())
}

fn imports(fixture: &Fixture) -> (String, Connection) {
    let source = turns(fixture);
    let db = Connection::open(fixture.0.join("turns.sqlite3")).unwrap();
    db.execute_batch(
        "PRAGMA user_version=7;
         CREATE TABLE import_batches(id TEXT PRIMARY KEY);
         CREATE TABLE import_turns(turn_id TEXT PRIMARY KEY, batch_id TEXT);
         CREATE TABLE import_options(event_id TEXT PRIMARY KEY, batch_id TEXT);
         CREATE TABLE import_withdrawals(batch_id TEXT PRIMARY KEY);
         INSERT INTO import_batches VALUES ('first'), ('second');
         INSERT INTO import_turns VALUES ('durable-a','first');
         INSERT INTO import_options VALUES ('changed-and-returned','second');",
    )
    .unwrap();
    (source, db)
}

#[test]
fn withdrawing_one_of_two_imports_removes_only_its_turn_on_refresh() {
    let fixture = Fixture::new();
    let (source, db) = imports(&fixture);
    db.execute("INSERT INTO import_turns VALUES ('durable-b','second')", [])
        .unwrap();
    let index = ["index", "--source", &source];
    let stats = ["stats", "turns"];
    fixture.ok(&index);
    assert_eq!(fixture.ok(&stats)["rows"][0]["turns"], 2);

    db.execute("INSERT INTO import_withdrawals VALUES ('second')", [])
        .unwrap();
    fixture.ok(&index);
    let active = fixture.ok(&stats);
    assert_eq!(active["rows"][0]["turns"], 1);
    assert_eq!(active["rows"][0]["reported_input_tokens"], 100);
    assert_eq!(fixture.ok(&index)["unchanged_sources"], 1);

    let fresh = Fixture::new();
    fresh.ok(&index);
    assert_eq!(fresh.ok(&stats)["rows"], active["rows"]);
}

#[test]
fn withdrawing_an_option_keeps_the_unowned_turn_and_restores_its_fixed_cohort() {
    let fixture = Fixture::new();
    let (source, db) = imports(&fixture);
    let index = ["index", "--source", &source];
    let fixed = ["stats", "turns", "--cohort", "fixed"];
    fixture.ok(&index);
    assert_eq!(fixture.ok(&fixed)["rows"][0]["turns"], 1);
    db.execute("INSERT INTO import_withdrawals VALUES ('second')", [])
        .unwrap();
    fixture.ok(&index);
    assert_eq!(fixture.ok(&fixed)["rows"][0]["turns"], 2);
}

#[test]
fn only_older_stores_can_omit_the_withdrawal_table() {
    let fixture = Fixture::new();
    let (source, db) = imports(&fixture);
    db.execute_batch("DROP TABLE import_withdrawals; PRAGMA user_version=6;")
        .unwrap();
    let index = ["index", "--source", &source];
    fixture.ok(&index);
    assert_eq!(fixture.ok(&["stats", "turns"])["rows"][0]["turns"], 2);

    db.execute_batch("PRAGMA user_version=7;").unwrap();
    let result = fixture.run(&index);
    assert_eq!(result.status.code(), Some(4));
    let report: Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(report["diagnostics"][0]["code"], "storage_error");
}

#[test]
fn fixed_cohorts_preserve_reported_usage_missing_values_and_mixed_exclusions() {
    let fixture = Fixture::new();
    let source = turns(&fixture);
    fixture.ok(&["index", "--source", &source]);
    let all = fixture.ok(&["stats", "turns", "--group-by", "provider,model"]);
    assert_eq!(all["rows"][0]["turns"], 2);
    assert_eq!(all["rows"][0]["reported_input_tokens"], 100);
    assert_eq!(all["rows"][0]["input_measured_records"], 1);
    let fixed = fixture.ok(&["stats", "turns", "--cohort", "fixed"]);
    assert_eq!(fixed["rows"][0]["turns"], 1);
    assert_eq!(fixed["coverage"]["mixed_turns_excluded"], 1);
    let changed = fixture.ok(&["show", "turn", "louiselm:durable-b"]);
    assert_eq!(changed["record"]["mixed_options"], true);
    assert!(changed["record"]["usage"]["input_tokens"].is_null());
}

#[test]
fn discovered_options_lead_to_a_non_null_durable_cohort_without_guessing() {
    let fixture = Fixture::new();
    let source = turns(&fixture);
    let db = Connection::open(fixture.0.join("turns.sqlite3")).unwrap();
    db.execute_batch("INSERT INTO turns SELECT 'undispatched',agent,provider,acp_session_id,prepared_at,'{\"unstarted_option\":true}',model,cost_baseline FROM turns WHERE id='durable-a';
      INSERT INTO turns SELECT 'missing',agent,provider,acp_session_id,prepared_at,'{}',model,cost_baseline FROM turns WHERE id='durable-a';
      INSERT INTO turn_events VALUES('missing',1,'2026-09-17T09:00:00Z','dispatch','{\"request_id\":10}');").unwrap();
    let native = fixture.log("codex", "native.jsonl", &[
        json!({"type":"session_meta","payload":{"id":"native"}}),
        json!({"type":"turn_context","payload":{"effort":"high","summary":"concise"}}),
        json!({"type":"response_item","payload":{"type":"function_call","call_id":"call","name":"shell","arguments":"{\"command\":\"git status\"}"}}),
        json!({"type":"event_msg","payload":{"type":"token_usage_record","response_id":"response","usage":{"input_tokens":10}}}),
    ]);
    fixture.ok(&["index", "--source", &source, "--source", &native]);
    let options = fixture.ok(&["schema", "options", "turns", "--limit", "1"]);
    assert_eq!(options["scope"]["subject"], "turns");
    assert_eq!(options["coverage"]["subject_records"], 3);
    assert_eq!(options["coverage"]["mixed_option_records"], 1);
    assert_eq!(
        options["rows"],
        json!([{"option_id":"effort","type":"text","observations":2,"missing_records":1}])
    );
    assert!(options["next_cursor"].is_null());
    let key = options["rows"][0]["option_id"].as_str().unwrap();
    let dimension = format!("option:{key}");
    let fields = format!("{dimension},turns,input_measured_records");
    let stats = fixture.ok(&[
        "stats",
        "turns",
        "--cohort",
        "fixed",
        "--group-by",
        &dimension,
        "--fields",
        &fields,
        "--limit",
        "2",
    ]);
    assert!(
        stats["rows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row[&dimension]["value"] == "high" && row["turns"] == 1)
    );
    assert_eq!(stats["coverage"]["mixed_turns_excluded"], 1);
    let calls = fixture.ok(&["schema", "options", "calls", "--limit", "1"]);
    assert_eq!(calls["rows"][0]["option_id"], "codex.effort");
    assert_eq!(calls["coverage"]["subject_records"], 1);
    let cursor = calls["next_cursor"].as_str().unwrap();
    assert_eq!(
        fixture.ok(&[
            "schema", "options", "calls", "--limit", "1", "--cursor", cursor
        ])["rows"][0]["option_id"],
        "codex.summary"
    );
    assert_eq!(
        fixture
            .run(&["schema", "options", "turns", "--cursor", cursor])
            .status
            .code(),
        Some(2)
    );
    let requests = fixture.ok(&["schema", "options", "requests"]);
    assert_eq!(requests["rows"], json!([]));
    assert_eq!(requests["coverage"]["subject_records"], 1);
    assert_eq!(requests["scope"]["options_supported"], false);
    let unscoped = fixture.run(&["schema", "options"]);
    assert_eq!(unscoped.status.code(), Some(2));
    let error: Value = serde_json::from_slice(&unscoped.stderr).unwrap();
    assert!(
        error["error"]["message"]
            .as_str()
            .unwrap()
            .contains("schema options turns")
    );
}

#[test]
fn acp_call_joins_recorded_rpc_identity_and_not_a_nearby_native_turn() {
    let fixture = Fixture::new();
    let source = turns(&fixture);
    // Wire shape observed in local proxy session logs; values/order synthetic.
    let acp = fixture.log("acp","wire.jsonl", &[
        json!({"kind":"frame","direction":"client_to_agent","payload":{"id":8,"method":"session/prompt","params":{"sessionId":"session-a"}}}),
        json!({"kind":"frame","direction":"agent_to_client","payload":{"method":"session/update","params":{"sessionId":"session-a","update":{"sessionUpdate":"tool_call","toolCallId":"call-a","name":"shell","rawInput":{"command":"git status"}}}}}),
        json!({"kind":"frame","direction":"agent_to_client","payload":{"method":"session/update","params":{"sessionId":"session-a","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-a","status":"completed","rawOutput":"clean"}}}}),
    ]);
    fixture.ok(&["index", "--source", &source, "--source", &acp]);
    let calls = fixture.ok(&["calls", "--provider", "Access service"]);
    assert_eq!(calls["rows"].as_array().unwrap().len(), 1);
    assert_eq!(calls["rows"][0]["turn_id"], "louiselm:durable-a");
    assert_eq!(calls["rows"][0]["options"]["effort"], "high");
    assert_eq!(fixture.ok(&["stats", "commands"])["rows"][0]["calls"], 1);
}

#[test]
fn native_and_acp_observations_count_once_with_an_explicit_louiselm_origin() {
    let fixture = Fixture::new();
    let native = fixture.log("codex","native.jsonl", &[
        json!({"type":"session_meta","payload":{"id":"session-a","session_id":"session-a","originator":"louiselm.nvim"}}),
        json!({"type":"response_item","payload":{"type":"function_call","call_id":"call-a","name":"exec_command","arguments":"{\"cmd\":\"git status\"}"}}),
    ]);
    let acp = fixture.log("acp","wire.jsonl", &[
        json!({"kind":"frame","payload":{"method":"session/update","params":{"sessionId":"session-a","update":{"sessionUpdate":"tool_call","toolCallId":"call-a","name":"shell","rawInput":{"command":"git status"}}}}}),
    ]);
    fixture.ok(&["index", "--source", &native, "--source", &acp]);
    let stats = fixture.ok(&["stats", "commands"]);
    assert_eq!(stats["rows"][0]["calls"], 1);
    assert_eq!(
        fixture.ok(&["calls"])["rows"][0]["session_id"],
        "codex:session-a"
    );
}

#[test]
fn repeated_rpc_ids_on_resume_remain_unassociated() {
    let fixture = Fixture::new();
    let source = turns(&fixture);
    let db = Connection::open(fixture.0.join("turns.sqlite3")).unwrap();
    db.execute_batch("INSERT INTO turns SELECT 'durable-c',agent,provider,acp_session_id,prepared_at,options,model,cost_baseline FROM turns WHERE id='durable-a'; INSERT INTO turn_events VALUES('durable-c',1,'2026-09-17T09:00:00Z','dispatch','{\"request_id\":8}');").unwrap();
    let acp = fixture.log("acp","wire.jsonl", &[
        json!({"kind":"frame","payload":{"id":8,"method":"session/prompt","params":{"sessionId":"session-a"}}}),
        json!({"kind":"frame","payload":{"method":"session/update","params":{"sessionId":"session-a","update":{"sessionUpdate":"tool_call","toolCallId":"call-a","name":"shell"}}}}),
    ]);
    fixture.ok(&["index", "--source", &source, "--source", &acp]);
    let calls = fixture.ok(&["calls"]);
    assert!(calls["rows"][0]["provider"].is_null());
    assert!(calls["rows"][0]["turn_id"].is_null());
}

#[test]
fn proxy_text_and_command_operands_never_reach_usage() {
    let f = Fixture::new();
    let log = f.0.join("log.jsonl");
    std::fs::write(
        &log,
        include_str!("../transcript/tests/proxy/sessions/demo/log.jsonl"),
    )
    .unwrap();
    f.ok(&["index", "--source", &format!("acp={}", log.display())]);
    let bytes = std::fs::read(f.0.join("state/index.sqlite3")).unwrap();
    for private in ["violet", "/synthetic", "look", "let found"] {
        assert!(
            !bytes
                .windows(private.len())
                .any(|w| w == private.as_bytes()),
            "{private}"
        );
    }
}

// dotfiles-56pz.J2FgLEGK/del2.log, 6df9067d-2133-4ccb-82de-894ca4d18d56:
// pending, title, then failed + permission-rule (louiselm-claude-denied-tool-k4vvz).
// Sanitized values. Late update, controls and native mirror are synthetic.
#[test]
fn denial_is_not_a_failed_call_even_with_a_native_error_mirror() {
    let f = Fixture::new();
    let frame = |update: Value| json!({"kind":"frame","payload":{"method":"session/update","params":{"sessionId":"s","update":update}}});
    let acp = f.log("acp","wire.jsonl", &[
        frame(json!({"sessionUpdate":"tool_call","toolCallId":"a","title":"Terminal","status":"pending","_meta":{"claudeCode":{"toolName":"Bash"}}})),
        frame(json!({"sessionUpdate":"tool_call_update","toolCallId":"a","title":"example"})),
        frame(json!({"sessionUpdate":"tool_call_update","toolCallId":"a","status":"failed","_meta":{"claudeCode":{"nonExecutionKind":"permission-rule"}}})),
        frame(json!({"sessionUpdate":"tool_call_update","toolCallId":"a","title":"later"})),
        frame(json!({"sessionUpdate":"tool_call_update","toolCallId":"b","status":"failed","_meta":{"claudeCode":{"toolName":"Bash","nonExecutionKind":"user-rejected"}}})),
        frame(json!({"sessionUpdate":"tool_call_update","toolCallId":"c","status":"failed","_meta":{"claudeCode":{"toolName":"Bash","nonExecutionKind":"future"}},"rawOutput":"permission-rule"})),
        frame(json!({"sessionUpdate":"tool_call_update","toolCallId":"d","status":"failed","_meta":{"claudeCode":{"toolName":"Bash"}},"rawOutput":"denied"})),
    ]);
    f.ok(&["index", "--source", &acp]);
    let stats = || {
        f.ok(&[
            "stats",
            "tools",
            "--group-by",
            "status",
            "--fields",
            "status,calls,failed_calls,denied_calls",
        ])
    };
    let rows = stats();
    for (status, failures) in [("failed", 2), ("denied", 0)] {
        let group = rows["rows"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["status"] == status)
            .unwrap();
        assert_eq!(group["calls"], 2);
        assert_eq!(group["failed_calls"], failures);
        assert_eq!(group["denied_calls"], 2 - failures);
    }
    let native = f.log("claude","native.jsonl", &[
        json!({"sessionId":"s","type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Bash","input":{"command":"git status"}}]}}),
        json!({"sessionId":"s","type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"a","is_error":true,"content":"no"}]}}),
    ]);
    f.ok(&["index", "--source", &native]);
    let call = &f.ok(&["show", "call", "claude:s:call:a"])["record"];
    assert_eq!(call["status"], "denied");
    assert_eq!(call["observation_count"], 2);
    assert_eq!(call["tool"], "Bash");
    assert_eq!(call["retained_output_bytes"], 2);
    assert_eq!(stats()["rows"], rows["rows"]);
    let commands = f.ok(&[
        "stats",
        "commands",
        "--fields",
        "calls,failed_calls,denied_calls",
    ]);
    let command = &commands["rows"][0];
    assert_eq!(command["calls"], 1);
    assert_eq!(command["failed_calls"], 0);
    assert_eq!(command["denied_calls"], 1);

    let alone = Fixture::new();
    alone.ok(&["index", "--source", &native]);
    let call = &alone.ok(&["show", "call", "claude:s:call:a"])["record"];
    assert_eq!(call["status"], "failed");
}
