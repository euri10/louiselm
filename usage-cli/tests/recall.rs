//! Disposable Recall contracts. No inherited discovery, editor, or history paths.
#![allow(clippy::unwrap_used, reason = "Controlled disposable fixtures")]
mod common;
#[path = "recall/freshness.rs"]
mod freshness;
use common::Fixture;
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    process::Command,
};

impl Fixture {
    fn recall(&self, args: &[&str], exit: i32) -> Value {
        self.as_caller(args, exit, &[])
    }
    fn as_caller(&self, args: &[&str], exit: i32, vars: &[(&str, &str)]) -> Value {
        let o = Command::new(env!("CARGO_BIN_EXE_louiselm-recall"))
            .env_clear()
            .envs(vars.iter().copied())
            .env("HOME", &self.0)
            .arg("--db")
            .arg(self.0.join("private/recall.db"))
            .arg("--usage-db")
            .arg(self.0.join("state/index.sqlite3"))
            .args(args)
            .output()
            .unwrap();
        assert_eq!(o.status.code(), Some(exit), "{o:?}");
        assert!(o.stdout.len() <= 32768);
        if [2, 3].contains(&exit) {
            assert_eq!(o.stdout, b"");
            let v: Value = serde_json::from_slice(&o.stderr).unwrap();
            assert_eq!(
                v["error"]["code"],
                if exit == 2 {
                    "invalid_query"
                } else {
                    "storage_error"
                }
            );
            return v;
        }
        assert_eq!(o.stderr, b"");
        let v: Value = serde_json::from_slice(&o.stdout).unwrap();
        assert_eq!(v["mode"], "keyword");
        assert!(
            v["generation"].is_number() && v["newest"].is_object() && v["coverage"].is_object()
        );
        v
    }
    fn proxy(&self) -> String {
        let dir = self.0.join("proxy");
        fs::create_dir_all(dir.join("sessions/demo")).unwrap();
        fs::create_dir_all(dir.join("connections")).unwrap();
        fs::write(
            dir.join("sessions/demo/log.jsonl"),
            include_bytes!("../transcript/tests/proxy/sessions/demo/log.jsonl"),
        )
        .unwrap();
        fs::write(
            dir.join("connections/example.jsonl"),
            include_bytes!("../transcript/tests/proxy/connections/example.jsonl"),
        )
        .unwrap();
        format!("acp={}", dir.display())
    }

    fn default_proxy(&self) {
        self.proxy();
        let root = self.0.join(".local/state/acp-llm-adapter");
        fs::create_dir_all(&root).unwrap();
        fs::rename(self.0.join("proxy"), root.join("proxy")).unwrap();
    }
}
#[test]
fn private_search_contract() {
    let f = Fixture::new();
    let schema = f.recall(&["schema"], 0);
    assert_eq!(schema["fields"]["search"][0], "event_id");
    assert_eq!(schema["contract"]["semantic_weight"], 0.15);
    assert_eq!(
        f.recall(&["search", "nothing"], 0)["coverage"]["state"],
        "not_indexed"
    );
    let src = f.proxy();
    let indexed = f.recall(&["index", "--source", &src], 0);
    assert_eq!(indexed["coverage"]["state"], "indexed");
    let db = f.0.join("private/recall.db");
    assert_eq!(db.metadata().unwrap().mode() & 0o777, 0o600);
    assert_eq!(
        db.parent().unwrap().metadata().unwrap().mode() & 0o777,
        0o700
    );
    assert_eq!(
        f.recall(&["sources"], 0)["rows"].as_array().unwrap().len(),
        2
    );
    let second = f.log(
        "claude",
        "second.jsonl",
        &[json!({"sessionId":"second","type":"user","message":{"content":"violet"}})],
    );
    f.recall(&["index", "--source", &second], 0);
    let search = f.recall(&["search", "violet found", "--explain", "--limit", "1"], 0);
    let hit = &search["rows"][0];
    assert_eq!(hit["event_id"], "acp:demo:6");
    assert_eq!(hit["session_id"], "acp:demo");
    assert_eq!(hit["time_ms"], 1_767_323_045_000_i64);
    assert_eq!(hit["project"], "/demo");
    assert_eq!(hit["citation"]["line"], 7);
    assert!(
        hit["citation"]["path"]
            .as_str()
            .unwrap()
            .ends_with("log.jsonl")
    );
    assert_eq!(hit["explain"]["matched_words"], json!(["violet", "found"]));
    assert_eq!(hit["explain"]["keyword_rank"], 1);
    assert_eq!(hit["explain"]["weight"], 1.0);
    assert_eq!(hit["explain"]["score"], hit["score"]);
    assert_eq!(search["coverage"]["usage"], "missing");
    for (term, weight) in [("report", 0.9), ("ynth", 0.6)] {
        assert_eq!(
            f.recall(&["search", term, "--explain"], 0)["rows"][0]["explain"]["weight"],
            weight
        );
    }
    let cursor = search["next_cursor"].as_str().unwrap();
    let next = f.recall(
        &[
            "search",
            "violet found",
            "--explain",
            "--cursor",
            cursor,
            "--limit",
            "1",
        ],
        0,
    );
    assert_eq!(next["rows"][0]["event_id"], "claude:second:1");
    for field in ["project", "time_ms"] {
        assert_eq!(next["rows"][0].get(field), Some(&Value::Null));
    }
    assert!(next["next_cursor"].is_null());
    assert_eq!(
        f.recall(&["search", "ynth", "--fields", "event_id"], 0)["rows"],
        json!([{"event_id":"acp:demo:3"}])
    );
    assert_eq!(f.recall(&["search", "nothing"], 0)["rows"], json!([]));
    assert_eq!(
        f.recall(&["show", "acp:demo:6", "--around", "1"], 0)["rows"][0]["text"],
        "report"
    );
    assert_eq!(
        f.recall(&["show", "session", "acp:demo", "--limit", "1"], 0)["rows"][0]["text"],
        "find violet"
    );
    for args in [
        &["search", "x", "--fields", "bad"],
        &["search", "x", "--cursor", cursor],
        &["search", "x", "--limit", "0"],
    ] {
        f.recall(args, 2);
    }
    fs::set_permissions(&db, fs::Permissions::from_mode(0o644)).unwrap();
    f.recall(&["search", "x"], 3);
    fs::set_permissions(&db, fs::Permissions::from_mode(0o600)).unwrap();
    fs::set_permissions(db.parent().unwrap(), fs::Permissions::from_mode(0o755)).unwrap();
    f.recall(&["index", "--source", &src], 3);
}
#[test]
fn partial_index_and_native_mirror() {
    let f = Fixture::new();
    let src = f.proxy();
    let native=f.log("codex","native.jsonl",&[json!({"type":"session_meta","payload":{"id":"demo","session_id":"demo","originator":"louiselm.nvim"}}),json!({"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"violet found"}]}})]);
    f.ok(&["index", "--source", &native]);
    let usage = f.0.join("state/index.sqlite3");
    let bytes = fs::read(&usage).unwrap();
    let missing = &format!("acp={}", f.0.join("missing").display());
    let index = f.recall(
        &[
            "index", "--source", &native, "--source", &src, "--source", missing,
        ],
        4,
    );
    assert_eq!(index["coverage"]["state"], "partial");
    let results = f.recall(&["search", "found"], 0);
    assert_eq!(results["rows"].as_array().unwrap().len(), 1);
    assert_eq!(results["coverage"]["usage"], "attached");
    assert_eq!(results["rows"][0]["session_id"], "codex:demo");
    assert_eq!(results["coverage"]["mirrors"], 1);
    assert_eq!(bytes, fs::read(usage).unwrap());
}

#[test]
fn usage_joins_only_unique_recorded_turns() {
    let f = Fixture::new();
    let proxy = f.proxy();
    let db = rusqlite::Connection::open(f.0.join("turns.db")).unwrap();
    db.execute_batch(r#"CREATE TABLE turns(id TEXT PRIMARY KEY,agent TEXT,provider TEXT,acp_session_id TEXT,prepared_at TEXT,options TEXT,model TEXT,cost_baseline TEXT);
 CREATE TABLE turn_events(turn_id TEXT,sequence INTEGER,observed_at TEXT,kind TEXT,data TEXT);
 CREATE TABLE option_events(id TEXT,turn_id TEXT);
 INSERT INTO turns VALUES('a','bot','access','demo','2026-01-02T03:04:05Z','{"effort":"high","flag":true}','"smart"',NULL);
 INSERT INTO turn_events VALUES('a',1,'2026-01-02T03:04:05Z','dispatch','{"request_id":3}');"#).unwrap();
    let turns = format!("louiselm={}", f.0.join("turns.db").display());
    let filter = [
        "search",
        "found",
        "--project",
        "/demo",
        "--agent",
        "bot",
        "--provider",
        "access",
        "--session",
        "acp:demo",
        "--model",
        "smart",
        "--option",
        r#"effort="high""#,
        "--option",
        "flag=true",
        "--since",
        "2026-01-02T03:04:05Z",
        "--until",
        "2026-01-02T03:04:06Z",
    ];
    f.recall(&["index", "--source", &proxy], 0);
    let picker = ["search", "--fields", "agent,project,time_ms", "--", "found"];
    let mut metadata = json!({"agent":null,"project":"/demo","time_ms":1_767_323_045_000_i64});
    assert_eq!(f.recall(&picker, 0)["rows"][0], metadata);
    assert_eq!(f.recall(&filter, 0)["rows"], json!([]));
    f.ok(&["index", "--source", &turns]);
    metadata["agent"] = json!("bot");
    assert_eq!(f.recall(&picker, 0)["rows"][0], metadata);
    let default = f.recall(&["search", "found"], 0);
    for field in ["project", "time_ms"] {
        assert_eq!(default["rows"][0][field], metadata[field]);
    }
    assert_eq!(f.recall(&filter, 0)["rows"][0]["event_id"], "acp:demo:6");
    for (name, value) in [
        ("--project", "/wrong"),
        ("--agent", "other"),
        ("--model", "unknown"),
        ("--provider", "smart"),
        ("--session", "other"),
        ("--until", "2026-01-02T03:04:05Z"),
        ("--option", r#"flag="true""#),
    ] {
        assert_eq!(
            f.recall(&["search", "found", name, value], 0)["rows"],
            json!([])
        );
    }
    db.execute_batch("INSERT INTO turns SELECT 'b',agent,provider,acp_session_id,prepared_at,options,model,NULL FROM turns; INSERT INTO turn_events SELECT 'b',sequence,observed_at,kind,data FROM turn_events;").unwrap();
    f.ok(&["index", "--source", &turns]);
    assert_eq!(f.recall(&filter, 0)["rows"], json!([]));
}

#[test]
fn caller_and_own_output() {
    let f = Fixture::new();
    let src = f.proxy();
    let path = f.0.join("proxy/sessions/demo/log.jsonl");
    fs::write(
        &path,
        fs::read_to_string(&path)
            .unwrap()
            .replace("ls /synthetic", "louiselm-recall sources")
            .replace("\"violet\"", "\"violet uniqueoutput\""),
    )
    .unwrap();
    f.recall(&["index", "--source", &src], 0);
    let caller = [("CODEX_SESSION_ID", "demo")];
    assert_eq!(
        f.as_caller(&["search", "violet"], 0, &caller)["rows"],
        json!([])
    );
    let visible = f.as_caller(&["search", "violet", "--include-self"], 0, &caller);
    assert_eq!(visible["rows"].as_array().unwrap().len(), 1);
    assert_eq!(f.recall(&["search", "uniqueoutput"], 0)["rows"], json!([]));
    let all = f.recall(
        &["search", "uniqueoutput", "--include-recall", "--explain"],
        0,
    );
    let tool = &all["rows"][0];
    assert_eq!(tool["kind"], "tool_output");
    assert_eq!(tool["explain"]["weight"], 0.4);
}

#[test]
fn native_sources_and_parent() {
    let f = Fixture::new();
    let claude=f.log("claude","claude.jsonl",&[json!({"sessionId":"a","agentId":"sub","type":"assistant","message":{"content":[{"type":"text","text":"shared claude"}]}})]);
    let codex=f.log("codex","rollout.jsonl",&[json!({"type":"session_meta","payload":{"id":"b"}}),json!({"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"shared codex"}]}})]);
    let gemini=f.log("gemini","session-test.json",&[json!({"sessionId":"c","messages":[{"id":"m","type":"gemini","content":"shared gemini"}]})]);
    let copilot = f.log(
        "copilot",
        "events.jsonl",
        &[
            json!({"type":"session.start","data":{"sessionId":"d"}}),
            json!({"type":"assistant.message","data":{"content":"shared copilot"}}),
        ],
    );
    let db = rusqlite::Connection::open(f.0.join("opencode.db")).unwrap();
    db.execute_batch(r#"CREATE TABLE session(id TEXT,directory TEXT,parent_id TEXT); CREATE TABLE message(id TEXT,session_id TEXT,data TEXT); CREATE TABLE part(id TEXT,message_id TEXT,session_id TEXT,data TEXT,time_created INTEGER);
 INSERT INTO session VALUES('e','/demo',NULL);INSERT INTO message VALUES('m','e','{"role":"user"}'); INSERT INTO part VALUES('p','m','e','{"type":"text","text":"shared opencode"}',100);"#).unwrap();
    let open = format!("opencode={}", f.0.join("opencode.db").display());
    f.recall(
        &[
            "index", "--source", &claude, "--source", &codex, "--source", &gemini, "--source",
            &copilot, "--source", &open,
        ],
        0,
    );
    let rows = f.recall(&["search", "shared"], 0);
    assert_eq!(rows["rows"].as_array().unwrap().len(), 5);
    let child = f.recall(
        &[
            "search",
            "shared",
            "--children",
            "child",
            "--parent-session",
            "claude:a",
        ],
        0,
    );
    assert_eq!(child["rows"][0]["session_id"], "claude:a:agent:sub");
    assert_eq!(
        f.recall(&["search", "shared", "--children", "root"], 0)["rows"]
            .as_array()
            .unwrap()
            .len(),
        4
    );
}

#[test]
fn trigram_context_pages_preserve_the_match_and_both_sides() {
    let f = Fixture::new();
    let text = format!(
        "{}left_context_before_ÉclAvier_after_right_context{}",
        "près ".repeat(80),
        " fin".repeat(80)
    );
    let source = f.log(
        "claude",
        "text.jsonl",
        &[json!({"sessionId":"a","type":"user","message":{"content":text}})],
    );
    f.recall(&["index", "--source", &source], 0);
    let full = f.recall(&["search", "clavi"], 0);
    let snippet = full["rows"][0]["snippet"].as_str().unwrap();
    assert!(snippet.contains("left_context_before_ÉclAvier_after_right_context"));
    assert!(snippet.chars().count() >= 120);
    let args = ["search", "clavi", "--max-tokens", "53"];
    let mut page = f.recall(&args, 0);
    let mut joined = String::new();
    loop {
        let piece = page["rows"][0]["snippet"].as_str().unwrap();
        assert!(piece.len() <= 53);
        joined.push_str(piece);
        let Some(cursor) = page["next_cursor"].as_str() else {
            break;
        };
        page = f.recall(&[args.as_slice(), &["--cursor", cursor]].concat(), 0);
    }
    assert_eq!(joined, snippet);
}

#[test]
fn session_tail_selects_before_paging() {
    let f = Fixture::new();
    f.recall(&["index", "--source", &f.proxy()], 0);
    let args = [
        "show",
        "session",
        "acp:demo",
        "--tail",
        "2",
        "--max-tokens",
        "8",
    ];
    let first = f.recall(&args, 0);
    assert_eq!(first["rows"][0]["event_id"], "acp:demo:5");
    assert_eq!(first["rows"][1]["text"], "vi");
    let cursor = first["next_cursor"].as_str().unwrap();
    let mut next = [args.as_slice(), &["--cursor", cursor]].concat();
    let second = f.recall(&next, 0);
    assert_eq!(second["rows"][0]["text"], "olet fou");
    next[4] = "3";
    f.recall(&next, 2);
    let tail = f.recall(
        &[
            "show", "session", "demo", "--tail", "2", "--fields", "event_id",
        ],
        0,
    );
    assert_eq!(
        tail["rows"],
        json!([{"event_id":"acp:demo:5"},{"event_id":"acp:demo:6"}])
    );
    assert!(tail["next_cursor"].is_null());
    for session in ["acp:demo", "missing"] {
        assert_eq!(
            f.recall(&["show", "session", session, "--tail", "10"], 0)["rows"],
            f.recall(&["show", "session", session], 0)["rows"]
        );
    }
    for args in [
        &["show", "acp:demo:6", "--tail", "2"][..],
        &["show", "session", "acp:demo", "--tail", "0"],
        &[
            "show", "session", "acp:demo", "--tail", "2", "--around", "1",
        ],
    ] {
        f.recall(args, 2);
    }
}

#[test]
fn long_event_pages_are_lossless_and_generation_bound() {
    let f = Fixture::new();
    let text = "token née 🦋\n".repeat(4000);
    let src = f.log(
        "claude",
        "chat.jsonl",
        &[json!({"sessionId":"a","type":"assistant","message":{"content":text}})],
    );
    let index = ["index", "--source", &src];
    f.recall(&index, 0);
    let first = f.recall(&["search", "token", "--max-tokens", "8"], 0);
    assert!(first["rows"][0]["snippet"].as_str().unwrap().len() <= 8);
    let mut page = f.recall(&["show", "claude:a:1"], 0);
    let cursor = page["next_cursor"].as_str().unwrap().to_owned();
    let mut reconstructed = String::new();
    loop {
        reconstructed.push_str(page["rows"][0]["text"].as_str().unwrap());
        let Some(next) = page["next_cursor"].as_str() else {
            break;
        };
        page = f.recall(&["show", "claude:a:1", "--cursor", next], 0);
    }
    assert_eq!(text, reconstructed);
    f.recall(&index, 0);
    f.recall(&["show", "claude:a:1", "--cursor", &cursor], 0);
    fs::write(f.0.join("chat.jsonl"), b"").unwrap();
    f.recall(&index, 4);
    f.recall(&["show", "claude:a:1", "--cursor", &cursor], 2);
}

#[test]
fn weight_breaks_identical_text_tie() {
    let f = Fixture::new();
    let source=f.log("claude","text.jsonl",&[json!({"sessionId":"a","type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"1","content":"tie"}]}}),
        json!({"sessionId":"b","type":"user","message":{"content":"tie"}})]);
    f.recall(&["index", "--source", &source], 0);
    let hits = f.recall(&["search", "tie", "--explain"], 0);
    assert_eq!(hits["rows"][0]["kind"], "user");
    assert_eq!(hits["rows"][1]["kind"], "tool_output");
    assert!(
        hits["rows"][0]["score"].as_f64().unwrap() > hits["rows"][1]["score"].as_f64().unwrap()
    );
}

#[test]
fn verified_identity_routes_and_failed_lookup() {
    let f = Fixture::new();
    let src = f.proxy();
    f.recall(&["index", "--source", &src], 0);
    let fake = f.0.join("nvim");
    fs::write(
        &fake,
        r#"#!/bin/sh
case "$*" in
 *identity_from_handle*aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa*) echo bot/demo ;;
 *identity\(*demo*) echo bot/demo ;;
 *) exit 1 ;;
esac
"#,
    )
    .unwrap();
    fs::set_permissions(&fake, fs::Permissions::from_mode(0o700)).unwrap();
    let path = format!("{}:/usr/bin", f.0.display());
    for variable in [
        ("CODEX_SESSION_ID", "demo"),
        (
            "LOUISELM_SESSION_HANDLE",
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        ),
    ] {
        let result = f.as_caller(
            &["search", "found"],
            0,
            &[("PATH", &path), ("NVIM", "fixture"), variable],
        );
        assert_eq!(result["rows"], json!([]));
    }
    f.as_caller(
        &["search", "found"],
        3,
        &[
            ("PATH", &path),
            ("NVIM", "fixture"),
            ("CODEX_SESSION_ID", "unresolved"),
            (
                "LOUISELM_SESSION_HANDLE",
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            ),
        ],
    );
}

#[test]
fn freshness_stops_before_bad_tail_and_missing_connection_is_visible() {
    let f = Fixture::new();
    f.proxy();
    let log = f.0.join("proxy/sessions/demo/log.jsonl");
    let mut bytes = fs::read(&log).unwrap();
    bytes.extend_from_slice(b"broken\n{\"kind\":");
    fs::write(&log, bytes).unwrap();
    let index = f.recall(&["index", "--source", &format!("acp={}", log.display())], 4);
    let sources = f.recall(&["sources"], 0);
    let source = &sources["rows"][0];
    assert_eq!(
        source["diagnostics"],
        json!({"missing_connection":1,"malformed_record":1,"incomplete_tail":1})
    );
    assert_eq!(index["newest"][source["id"].as_str().unwrap()], 9);
    let empty = f.recall(&["search", "absent"], 0);
    assert_eq!(empty["newest"], index["newest"]);
    assert_eq!(empty["coverage"]["state"], "partial");
}

#[test]
fn usage_path_cannot_be_a_recall_store() {
    let f = Fixture::new();
    let source = f.log(
        "claude",
        "text.jsonl",
        &[json!({"sessionId":"a","type":"user","message":{"content":"sensitiveprompt"}})],
    );
    f.ok(&["index", "--source", &source]);
    let usage = f.0.join("state/index.sqlite3");
    let bytes = fs::read(&usage).unwrap();
    fs::create_dir(f.0.join("private")).unwrap();
    fs::set_permissions(f.0.join("private"), fs::Permissions::from_mode(0o700)).unwrap();
    let db = f.0.join("private/recall.db");
    std::os::unix::fs::symlink(&usage, &db).unwrap();
    f.recall(&["index", "--source", &source], 3);
    fs::remove_file(&db).unwrap();
    fs::copy(&usage, &db).unwrap();
    f.recall(&["index", "--source", &source], 3);
    assert_eq!(fs::read(db).unwrap(), bytes);
    assert_eq!(fs::read(usage).unwrap(), bytes);
}

#[test]
fn proxy_tool_and_native_result_use_stable_call_id() {
    let f = Fixture::new();
    let src = f.proxy();
    let native=f.log("codex","native.jsonl",&[json!({"type":"session_meta","payload":{"id":"demo"}}),json!({"type":"response_item","payload":{"type":"function_call_output","call_id":"t","output":"violet plus metadata"}})]);
    f.recall(&["index", "--source", &src, "--source", &native], 0);
    let result = f.recall(&["search", "violet"], 0);
    assert_eq!(result["rows"].as_array().unwrap().len(), 2);
    assert_eq!(
        f.recall(&["search", "metadata"], 0)["rows"][0]["session_id"],
        "codex:demo"
    );
    assert_eq!(result["coverage"]["mirrors"], 1);
}

#[test]
fn usage_supplies_native_tool_facts() {
    let f = Fixture::new();
    let native=f.log("codex","native.jsonl",&[
 json!({"type":"session_meta","payload":{"id":"abc","cwd":"/native"}}),
 json!({"type":"turn_context","payload":{"model":"native-model","effort":"high"}}),
 json!({"type":"response_item","payload":{"type":"function_call","call_id":"c","name":"shell","arguments":"{\"cmd\":\"ls /indigo\"}"}})
 ]);
    f.ok(&["index", "--source", &native]);
    f.recall(&["index", "--source", &native], 0);
    let answer = f.recall(
        &[
            "search",
            "indigo",
            "--model",
            "native-model",
            "--option",
            r#"codex.effort="high""#,
        ],
        0,
    );
    assert_eq!(answer["rows"][0]["kind"], "tool_call");
}

#[test]
fn isolated_default_discovery_and_incomplete_query() {
    let f = Fixture::new();
    f.default_proxy();
    let index = f.recall(&["index", "--all"], 0);
    assert_eq!(index["coverage"]["sources"], 2);
    let rows = f.recall(&["search", "violet"], 0);
    assert_eq!(rows["rows"].as_array().unwrap().len(), 1);
    for args in [
        vec!["search", " "],
        vec!["search", "x", "--option", "bad"],
        vec!["search", "x", "--since", "bad"],
        vec!["show", "missing"],
        vec!["schema", "missing"],
        vec!["index", "--source", "unknown=x"],
    ] {
        f.recall(&args, 2);
    }
}

#[test]
fn offline_model_contract() {
    let f = Fixture::new();
    let src = f.proxy();
    f.recall(&["index", "--source", &src], 0);
    let default = f.recall(&["search", "violet"], 0);
    assert_eq!(default["fallback"], "model_unavailable");
    assert_eq!(default["coverage"]["vectors"], 0.0);
    let keyword = f.recall(&["search", "violet", "--mode", "keyword"], 0);
    assert!(keyword["fallback"].is_null());
    assert!(keyword["coverage"]["vectors"].is_null());
    assert_eq!(keyword["rows"], default["rows"]);
    let failure = f.recall(&["search", "violet", "--mode", "semantic"], 2);
    assert!(
        failure["error"]["message"]
            .as_str()
            .unwrap()
            .contains("models install")
    );
    for weight in ["NaN", "1.1", "-1"] {
        f.recall(&["search", "violet", "--weight", weight], 2);
    }
    assert_eq!(f.recall(&["models", "status"], 0)["installed"], false);
    f.recall(&["models", "install", "--from", f.0.to_str().unwrap()], 3);
    assert_eq!(f.recall(&["models", "status"], 0)["installed"], false);
}

#[test]
fn codex_fork_calls_and_tokens_match_the_recall_citation() {
    let f = Fixture::new();
    let source = f.log("codex", "fork.jsonl", &[
        json!({"type":"session_meta","payload":{"id":"child","forked_from_id":"parent","cwd":"/child"}}),
        json!({"type":"session_meta","payload":{"id":"parent","forked_from_id":"root","cwd":"/parent"}}),
        json!({"type":"session_meta","payload":{"id":"root","cwd":"/root"}}),
        json!({"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"childonly"}]}}),
        json!({"type":"response_item","payload":{"type":"function_call","call_id":"c","name":"exec_command","arguments":r#"{"cmd":"git status"}"#}}),
        json!({"type":"token_usage_record","payload":{"session_id":"child","thread_id":"child","response_id":"r","usage":{"total_tokens":9}}}),
        json!({"type":"session_meta","payload":{"id":"other","cwd":"/other"}}),
        json!({"type":"response_item","payload":{"type":"function_call","call_id":"c","name":"other"}}),
    ]);
    let index = ["index", "--source", &source];
    f.recall(&index, 0);
    f.ok(&index);
    let hit = &f.recall(&["search", "childonly"], 0)["rows"][0];
    assert_eq!(hit["event_id"], "codex:child:1");
    let calls = f.ok(&[
        "calls",
        "--sort",
        "session_id:asc",
        "--fields",
        "session_id,project",
    ]);
    let tokens = f.ok(&[
        "stats",
        "requests",
        "--group-by",
        "session_id",
        "--fields",
        "session_id,reported_total_tokens",
    ]);
    assert_eq!(
        (&calls["rows"], &tokens["rows"]),
        (
            &json!([{"session_id":hit["session_id"],"project":"/child"},{"session_id":"codex:other","project":"/other"}]),
            &json!([{"session_id":hit["session_id"],"reported_total_tokens":9}])
        )
    );
}

#[test]
fn codex_fork_headers_keep_the_rollout_owner_across_refreshes() {
    // Observed rollout order: child metadata, copied ancestor metadata, history.
    // Synthetic nested fork, append split and matching proxy.
    let f = Fixture::new();
    f.default_proxy();
    fs::create_dir_all(f.0.join(".codex/sessions")).unwrap();
    let root = json!({"type":"session_meta","payload":{"id":"demo","cwd":"/root"}});
    let parent = json!({"type":"session_meta","payload":{"id":"parent","forked_from_id":"demo"}});
    let child = json!({"type":"session_meta","payload":{
        "id":"child","forked_from_id":"parent","cwd":"/child"
    }});
    let message = |text| {
        json!({"type":"response_item","payload":{
            "type":"message","role":"assistant","content":[{"type":"output_text","text":text}]
        }})
    };
    let rollout = ".codex/sessions/child.jsonl";
    f.log(
        "codex",
        ".codex/sessions/root.jsonl",
        &[root.clone(), message("violet found")],
    );
    f.log("codex", rollout, std::slice::from_ref(&child));
    let index = ["index", "--all"];
    assert_eq!(f.recall(&index, 0)["coverage"]["mirrors"], 1);
    f.log(
        "codex",
        rollout,
        &[child, parent, root.clone(), message("forkmarker")],
    );
    for args in [&index[..], &["index", "--rebuild", "--all"]] {
        let result = f.recall(args, 0);
        assert_eq!(result["coverage"]["gaps"], 0);
        assert_eq!(result["coverage"]["mirrors"], 1);
        assert_eq!(
            f.recall(&["search", "forkmarker", "--project", "/child"], 0)["rows"][0]["event_id"],
            "codex:child:1"
        );
        assert_eq!(
            f.recall(&["show", "codex:demo:1"], 0)["rows"][0]["text"],
            "violet found"
        );
    }
    f.log(
        "codex",
        ".codex/sessions/conflict.jsonl",
        &[root, message("different")],
    );
    assert_eq!(f.recall(&index, 4)["coverage"]["gaps"], 1);
    assert!(
        f.recall(&["sources"], 0)["rows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["diagnostics"]["overlapping_session"] == 1)
    );
}

#[test]
fn keyword_engines_share_the_event_contract() {
    for engine in ["fts5", "tantivy"] {
        let f = Fixture::new();
        let run = |args: &[&str]| {
            let mut command = vec!["--engine", engine];
            command.extend_from_slice(args);
            f.recall(&command, 0)
        };
        assert_eq!(run(&["schema"])["engine"], engine);
        assert_eq!(f.recall(&["schema"], 0)["engine"], "fts5");
        let proxy = f.proxy();
        let source=f.log("claude","other.jsonl",&[json!({"sessionId":"other","type":"user","message":{"content":"violet sk-fakeSecretTerm123"}})]);
        let index = ["index", "--source", &proxy, "--source", &source];
        run(&index);
        let page = run(&["search", "violet found", "--explain"]);
        assert_eq!(page["rows"].as_array().unwrap().len(), 2);
        let first = &page["rows"][0];
        assert_eq!(first["event_id"], "acp:demo:6");
        assert_eq!(
            first["explain"]["matched_words"],
            json!(["violet", "found"])
        );
        assert_eq!(first["citation"]["line"], 7);
        assert_eq!(run(&["search", "fakeSecretTerm123"])["rows"], json!([]));
        assert_eq!(
            run(&["search", "iol", "--session", "other"])["rows"][0]["session_id"],
            "claude:other"
        );
        assert_eq!(
            run(&["search", "violet", "--project", "/demo"])["rows"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        let path = f.0.join("other.jsonl");
        let write = |body: &str| {
            fs::write(
                &path,
                format!(
                    "{}\n",
                    json!({"sessionId":"other","type":"user","message":{"content":body}})
                ),
            )
            .unwrap();
        };
        let suffix = "Éclair_suffix";
        let short = format!("{} {suffix}", "a".repeat(4095 - suffix.len()));
        write(&short);
        run(&index);
        let hits = run(&["search", "LAIR_suf"]);
        assert!(
            hits["rows"][0]["snippet"]
                .as_str()
                .unwrap()
                .contains(suffix)
        );
        assert_eq!(
            run(&["search", "violet", "--session", "other"])["rows"],
            json!([])
        );
        write(&format!(" {short}"));
        run(&index);
        assert_eq!(
            run(&["search", suffix])["rows"][0]["session_id"],
            "claude:other"
        );
        if engine == "tantivy" {
            assert_eq!(run(&["search", "lair_suf"])["rows"], json!([]));
            assert!(
                f.recall(&["search", "violet"], 3)["error"]["message"]
                    .as_str()
                    .unwrap()
                    .contains("--db")
            );
        }
        run(&["forget", "--session", "other", "--dry-run"]);
        assert_eq!(
            run(&["search", suffix])["rows"][0]["session_id"],
            "claude:other"
        );
        run(&["forget", "--session", "other"]);
        run(&index);
        assert_eq!(run(&["search", suffix])["rows"], json!([]));
        assert_eq!(
            run(&["search", "violet"])["rows"][0]["event_id"],
            "acp:demo:1"
        );
    }
}

#[test]
fn tantivy_rejects_stale_or_public_files_and_reindexes_surviving_events() {
    let f = Fixture::new();
    let src = f.proxy();
    let index = ["--engine", "tantivy", "index", "--source", &src];
    let search = ["--engine", "tantivy", "search", "found"];
    f.recall(&index, 0);
    let private = f.0.join("private");
    let dir = fs::read_dir(&private)
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| p.extension().is_some_and(|ext| ext == "tantivy"))
        .unwrap();
    assert_eq!(dir.metadata().unwrap().mode() & 0o777, 0o700);
    for file in fs::read_dir(&dir).unwrap() {
        assert_eq!(file.unwrap().metadata().unwrap().mode() & 0o777, 0o600);
    }
    let meta = dir.join("meta.json");
    fs::set_permissions(&meta, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(
        f.recall(&search, 3)["error"]["message"]
            .as_str()
            .unwrap()
            .contains("private")
    );
    fs::set_permissions(&meta, fs::Permissions::from_mode(0o600)).unwrap();
    let db = rusqlite::Connection::open(private.join("recall.db")).unwrap();
    db.execute("UPDATE tantivy SET stamp='earlier-commit'", [])
        .unwrap();
    assert!(
        f.recall(&search, 3)["error"]["message"]
            .as_str()
            .unwrap()
            .contains("out of sync")
    );
    f.recall(&index, 0);
    assert_eq!(f.recall(&search, 0)["rows"][0]["event_id"], "acp:demo:6");
}

#[test]
fn strong_sibling_survives_usage_grouping_on_both_engines() {
    for engine in ["fts5", "tantivy"] {
        let f = Fixture::new();
        let mut events = Vec::new();
        for n in 0..12 {
            events.push(json!({"sessionId":"family","agentId":format!("{n:02}"),
                "type":"user","message":{"content":"orchid violet"}}));
            events.push(json!({"sessionId":format!("weak{n:02}"),
                "type":"user","message":{"content":"orchid"}}));
        }
        let source = f.log("claude", "sessions.jsonl", &events);
        f.recall(&["--engine", engine, "index", "--source", &source], 0);
        f.ok(&["index", "--source", &source]);
        // As with proxy-only hits, only usage knows the family.
        rusqlite::Connection::open(f.0.join("private/recall.db"))
            .unwrap()
            .execute("UPDATE events SET parent=NULL", [])
            .unwrap();
        for queries in [vec!["orchid violet"], vec!["orchid violet", "violet"]] {
            let run = |extra: &[&str], exit| {
                let mut args = vec!["--engine", engine, "search", "--limit", "10"];
                args.extend_from_slice(&queries);
                args.extend_from_slice(extra);
                f.recall(&args, exit)
            };
            let first = run(&[], 0);
            assert_eq!(first["coverage"]["usage"], "attached");
            let rows = first["rows"].as_array().unwrap();
            assert_eq!(rows[0]["session_id"], "claude:family:agent:00");
            assert_eq!(rows[1]["session_id"], "claude:family:agent:01");
            assert_eq!(rows[2]["session_id"], "claude:weak00");
            assert_eq!(rows[9]["session_id"], "claude:weak07");
            let family = &rows[0]["family"];
            assert_eq!(
                family,
                &json!({"root":"claude:family","later_round_hits":10,"list_with":"--family"})
            );
            assert!(rows[2].get("family").is_none());
            let cursor = first["next_cursor"].as_str().unwrap();
            let next = run(&["--cursor", cursor], 0);
            assert_eq!(next["rows"][0]["session_id"], "claude:weak08");
            assert_eq!(next["rows"][4]["session_id"], "claude:family:agent:02");
            assert_eq!(next["rows"][4]["family"]["later_round_hits"], 8);
            let root = family["root"].as_str().unwrap();
            let only = run(&["--family", root, "--fields", "session_id"], 0);
            assert_eq!(
                only["rows"][9],
                json!({"session_id":"claude:family:agent:09"})
            );
            assert_eq!(
                run(&["--family", root, "--cursor", cursor], 2)["error"]["message"],
                "Invalid or stale cursor"
            );
        }
    }
}

#[test]
fn multiple_queries_page_one_session_list_on_both_engines() {
    for engine in ["fts5", "tantivy"] {
        let f = Fixture::new();
        let other = f.log(
            "claude",
            "other.jsonl",
            &[json!({"sessionId":"other","type":"user","message":{"content":"orchid"}})],
        );
        f.recall(
            &[
                "--engine",
                engine,
                "index",
                "--source",
                &f.proxy(),
                "--source",
                &other,
            ],
            0,
        );
        let run = |args: &[&str], exit| {
            let mut command = vec!["--engine", engine, "search"];
            command.extend_from_slice(args);
            f.recall(&command, exit)
        };
        let excluded = f.as_caller(
            &[
                "--engine",
                engine,
                "search",
                "found",
                "orchid",
                "--fields",
                "session_id",
            ],
            0,
            &[("CODEX_SESSION_ID", "other")],
        );
        assert_eq!(excluded["rows"], json!([{"session_id":"acp:demo"}]));
        let single = run(&["found", "--explain"], 0);
        assert!(single["rows"][0].get("matched_queries").is_none());
        let queries = ["found", "orchid", "report", "absentword", "found"];
        let page = run(&queries, 0);
        let rows = page["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["event_id"], single["rows"][0]["event_id"]);
        assert_eq!(rows[0]["matched_queries"], json!([1, 3, 5]));
        assert_eq!(rows[1]["matched_queries"], json!([2]));
        assert_eq!(rows[1]["session_id"], "claude:other");
        assert!(page["next_cursor"].is_null());
        let first = run(&["found", "orchid", "--limit", "1"], 0);
        let cursor = first["next_cursor"].as_str().unwrap();
        let second = run(&["found", "orchid", "--limit", "1", "--cursor", cursor], 0);
        assert_eq!(second["rows"][0], rows[1]);
        assert!(second["next_cursor"].is_null());
        assert_eq!(
            run(&["orchid", "found", "--limit", "1", "--cursor", cursor], 2)["error"]["message"],
            "Invalid or stale cursor"
        );
        assert_eq!(
            run(
                &[
                    "orchid",
                    "found",
                    "--project",
                    "/demo",
                    "--fields",
                    "session_id,matched_queries"
                ],
                0
            )["rows"],
            json!([{"session_id":"acp:demo","matched_queries":[2]}])
        );
        let budget = ["orchid", "found", "--max-tokens", "3", "--mode", "keyword"];
        let start = run(&budget, 0);
        assert_eq!(start["rows"][0]["snippet"], "orc");
        let mut more = budget.to_vec();
        more.extend(["--cursor", start["next_cursor"].as_str().unwrap()]);
        let next = run(&more, 0);
        assert_eq!(next["rows"][0]["snippet"], "hid");
        assert_eq!(next["rows"][0]["matched_queries"], json!([1]));
    }
}

#[test]
fn multiple_queries_validate_the_whole_request() {
    let f = Fixture::new();
    f.recall(&["search"], 2);
    assert_eq!(
        f.recall(&["search", "a", "b", "c", "d", "e", "f"], 2)["error"]["message"],
        "Provide one to five search queries"
    );
    assert_eq!(
        f.recall(&["search", "one", "--fields", "matched_queries"], 2)["error"]["message"],
        "Unknown field. Inspect schema"
    );
    assert_eq!(
        f.recall(&["search", "ok", "  "], 2)["error"]["message"],
        "Provide a nonempty search query"
    );
    assert_eq!(
        f.recall(&["search", "ok", &"x".repeat(257)], 2)["error"]["message"],
        "Use up to 32 words of 256 bytes each"
    );
    let schema = f.recall(&["schema", "search"], 0);
    assert_eq!(schema["contract"]["search"]["max_queries"], 5);
    assert!(
        schema["fields"]["search"]
            .as_array()
            .unwrap()
            .contains(&json!("matched_queries"))
    );
}
