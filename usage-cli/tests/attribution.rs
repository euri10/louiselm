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

#[test]
fn stores_with_and_without_the_empty_import_tables_read_the_same() {
    let counts = |version: &str| {
        let fixture = Fixture::new();
        let source = turns(&fixture);
        Connection::open(fixture.0.join("turns.sqlite3"))
            .unwrap()
            .execute_batch(version)
            .unwrap();
        fixture.ok(&["index", "--source", &source]);
        fixture.ok(&["stats", "turns"])["rows"].clone()
    };
    let older = counts("PRAGMA user_version=5;");
    assert_eq!(older[0]["turns"], 2);
    assert_eq!(counts("PRAGMA user_version=7;"), older);
    let tables = "PRAGMA user_version=7;
        CREATE TABLE import_batches(id TEXT PRIMARY KEY);
        CREATE TABLE import_turns(turn_id TEXT PRIMARY KEY, batch_id TEXT);
        CREATE TABLE import_options(event_id TEXT PRIMARY KEY, batch_id TEXT);
        CREATE TABLE import_withdrawals(batch_id TEXT PRIMARY KEY);";
    assert_eq!(counts(tables), older);
}

#[test]
fn a_store_with_imported_history_is_refused_instead_of_counted() {
    for imported in [
        "UPDATE turns SET id='import:sha256:PRIVATE_ID:bb' WHERE id='durable-a'",
        "UPDATE option_events SET id='import-option:sha256:PRIVATE_ID:bb'",
    ] {
        let fixture = Fixture::new();
        let source = turns(&fixture);
        let db = Connection::open(fixture.0.join("turns.sqlite3")).unwrap();
        assert_eq!(db.execute(imported, []).unwrap(), 1);
        let index = ["index", "--source", &source];
        let errors = ["sources", "--state", "storage_error"];
        db.execute_batch("ALTER TABLE option_events RENAME TO unavailable")
            .unwrap();
        assert_eq!(fixture.run(&index).status.code(), Some(4));
        let generic = fixture.ok(&errors);
        assert_eq!(
            generic["rows"][0]["diagnostics"],
            json!({"storage_error":1})
        );
        db.execute_batch("ALTER TABLE unavailable RENAME TO option_events")
            .unwrap();
        let result = fixture.run(&index);
        assert_eq!(result.status.code(), Some(4));
        let report: Value = serde_json::from_slice(&result.stdout).unwrap();
        assert_eq!(report["diagnostics"][0]["code"], "storage_error");
        assert_eq!(
            report["diagnostics"][0]["reason"],
            "unsupported_imported_turns"
        );
        let sources = fixture.ok(&errors);
        assert_ne!(generic["generation"], sources["generation"]);
        assert_eq!(
            sources["rows"][0]["diagnostics"],
            json!({"unsupported_imported_turns":1})
        );
        assert!(!report.to_string().contains("PRIVATE_ID"));
        assert!(!sources.to_string().contains("PRIVATE_ID"));
        assert_eq!(result.stderr, b"");
        assert_eq!(fixture.ok(&["stats", "turns"])["rows"], json!([]));
        assert_eq!(fixture.run(&index).status.code(), Some(4));
        assert_eq!(fixture.ok(&errors)["generation"], sources["generation"]);
        db.execute_batch("DROP TABLE option_events").unwrap();
        assert_eq!(fixture.run(&index).status.code(), Some(4));
        assert_eq!(
            fixture.ok(&errors)["rows"][0]["diagnostics"],
            json!({"storage_error":1})
        );
    }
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
fn selected_option_sorts_fixed_turns_by_the_requested_direction() {
    let f = Fixture::new();
    let source = turns(&f);
    let db = Connection::open(f.0.join("turns.sqlite3")).unwrap();
    db.execute_batch(r#"INSERT INTO turns SELECT 'low',agent,provider,acp_session_id,prepared_at,
        '{"effort":"low"}',model,cost_baseline FROM turns WHERE id='durable-a';
        INSERT INTO turn_events VALUES('low',1,'2026-09-17T09:00:00Z','dispatch','{"request_id":10}');"#).unwrap();
    f.ok(&["index", "--source", &source]);
    let args = [
        "stats",
        "turns",
        "--cohort",
        "fixed",
        "--group-by",
        "provider,model,option:effort",
        "--sort",
    ];
    for (sort, first, second) in [
        ("option:effort:asc", "high", "low"),
        ("option:effort:desc", "low", "high"),
        ("option:effort", "low", "high"),
    ] {
        let result = f.ok(&[&args[..], &[sort]].concat());
        assert_eq!(result["rows"][0]["option:effort"]["value"], first);
        assert_eq!(result["rows"][1]["option:effort"]["value"], second);
    }
    for (sort, reason) in [
        (
            "option:effort:sideways",
            "Sort direction must be asc or desc",
        ),
        ("option:other:asc", "Unknown sort field"),
    ] {
        let output = f.run(&[&args[..], &[sort]].concat());
        assert_eq!(output.status.code(), Some(2));
        let error: Value = serde_json::from_slice(&output.stderr).unwrap();
        assert!(error["error"]["message"].as_str().unwrap().contains(reason));
    }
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
