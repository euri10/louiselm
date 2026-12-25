//! Exercise both commands in an isolated home, never on operator histories.
#![allow(clippy::unwrap_used, reason = "Controlled fixture files and JSON")]
mod common;
use common::Fixture;
use serde_json::{Value, json};
use std::{fs, process::Command};

const QUERIES: &str = "tests/fixtures/recall-queries.json";
const SOURCE: &str = "acp=transcript/tests/proxy";

fn run(f: &Fixture, args: &[&str], code: i32) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_louiselm-recall"))
        .env_clear()
        .env("HOME", &f.0)
        .arg("--db")
        .arg(f.0.join("private/bench.db"))
        .arg("--usage-db")
        .arg(f.0.join("state/index.sqlite3"))
        .args(args)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(code), "{output:?}");
    let bytes = if matches!(code, 2 | 3) {
        assert_eq!(output.stdout, b"");
        &output.stderr
    } else {
        assert_eq!(output.stderr, b"");
        &output.stdout
    };
    assert!(bytes.len() <= 32768);
    let text = std::str::from_utf8(bytes).unwrap();
    for secret in ["private-query", "violet", "acp:demo"] {
        assert!(!text.contains(secret));
    }
    serde_json::from_slice(bytes).unwrap()
}

fn provenance(result: &Value) {
    assert_eq!(result["generation"], 1);
    assert_eq!(result["corpus"]["events"], 6);
    assert_eq!(result["corpus"]["sha256"].as_str().unwrap().len(), 64);
    assert!(result["machine"]["arch"].is_string());
    assert!(result["machine"]["cpus"].as_u64().unwrap() > 0);
    assert_eq!(result.get("model_fingerprint"), Some(&Value::Null));
    assert_eq!(result["queries"], 4);
}

#[test]
fn bench_measures_a_fresh_index_and_preserves_input() {
    let f = Fixture::new();
    let native = f.log(
        "codex",
        "native.jsonl",
        &[json!({"type":"session_meta","payload":{"id":"fixture"}})],
    );
    f.ok(&["index", "--source", &native]);
    let usage = f.0.join("state/index.sqlite3");
    let before = fs::read(&usage).unwrap();
    let log = "transcript/tests/proxy/sessions/demo/log.jsonl";
    let original = fs::read(log).unwrap();
    let args = [
        "bench",
        "--source",
        SOURCE,
        "--queries",
        QUERIES,
        "--repeat",
        "2",
    ];
    let result = run(&f, &args, 0);
    provenance(&result);
    for field in [
        "full_index_ms",
        "new_line_ms",
        "index_bytes",
        "peak_rss_bytes",
    ] {
        assert!(result[field].as_f64().unwrap() > 0.0);
    }
    let refresh = result["new_line_refresh_ms"].as_f64().unwrap();
    let search = result["new_line_search_ms"].as_f64().unwrap();
    assert!(refresh > 0.0 && search > 0.0);
    assert!((result["new_line_ms"].as_f64().unwrap() - refresh - search).abs() < 1e-6);
    let times = &result["search_ms"]["keyword"];
    assert_eq!(times["samples"], 8);
    assert!(times["p95"].as_f64().unwrap() >= times["p50"].as_f64().unwrap());
    assert_eq!(
        result["search_ms"]["hybrid"]["unavailable"],
        "model_unavailable"
    );
    assert_eq!(fs::read(usage).unwrap(), before);
    assert_eq!(fs::read(log).unwrap(), original);
    assert!(!f.0.join("private/bench.probe.jsonl").exists());
    let path = f.0.join("private/bench.db");
    let bytes = fs::read(&path).unwrap();
    assert_eq!(run(&f, &args, 2)["error"]["code"], "invalid_query");
    assert_eq!(fs::read(path).unwrap(), bytes);
}

#[test]
fn eval_scores_expected_ids_misses_and_cutoff() {
    let f = Fixture::new();
    run(&f, &["index", "--source", SOURCE], 0);
    let result = run(&f, &["eval", "--queries", QUERIES, "--k", "1"], 0);
    provenance(&result);
    assert_eq!(result["k"], 1);
    // One of two events, one Session, a suppressed event and a miss.
    assert_eq!(result["scores"]["keyword"]["recall_at_k"], 0.375);
    assert_eq!(result["scores"]["keyword"]["mrr"], 0.5);
    for mode in ["semantic", "hybrid"] {
        assert_eq!(
            result["scores"][mode],
            json!({"unavailable":"model_unavailable"})
        );
    }
    let wider = run(&f, &["eval", "--queries", QUERIES], 0);
    assert_eq!(wider["scores"]["keyword"]["recall_at_k"], 0.375);
    assert_eq!(
        wider["scores"]["keyword"]["mrr"],
        result["scores"]["keyword"]["mrr"]
    );
    assert_eq!(wider["corpus"], result["corpus"]);
}

#[test]
fn malformed_judgments_are_private_and_rejected_before_indexing() {
    let f = Fixture::new();
    let queries = f.0.join("queries.json");
    for invalid in [
        json!([]),
        json!([{"query":"  ","event_ids":["a"]}]),
        json!([{"query":"private-query","event_ids":["a","a"]}]),
        json!([{"query":"private-query","event_ids":[]}]),
        json!([{"query":"private-query","session_ids":["a"],"event_ids":["b"]}]),
        json!([{"query":"private-query","event_ids":["a"],"extra":1}]),
    ] {
        fs::write(&queries, invalid.to_string()).unwrap();
        let err = run(
            &f,
            &[
                "bench",
                "--source",
                SOURCE,
                "--queries",
                queries.to_str().unwrap(),
            ],
            2,
        );
        assert!(err["error"]["message"].as_str().unwrap().contains("quer"));
        assert!(!f.0.join("private/bench.db").exists());
    }
}

#[test]
fn schema_and_partial_bench_report_actual_coverage() {
    let f = Fixture::new();
    for cmd in ["eval", "bench"] {
        let schema = run(&f, &["schema", cmd], 0);
        assert!(
            schema["contract"]["commands"]
                .as_array()
                .unwrap()
                .contains(&json!(cmd))
        );
    }
    let missing = format!("acp={}", f.0.join("missing").display());
    let partial = run(&f, &["bench", "--source", SOURCE, "--source", &missing], 4);
    assert_eq!(partial["coverage"]["state"], "partial");
    assert_eq!(partial["search_ms"]["keyword"]["samples"], 20);
    assert_eq!(partial["corpus"]["events"], 6);
}

#[test]
fn eval_counts_rotated_sessions_beyond_cutoff() {
    let f = Fixture::new();
    let source = f.log(
        "claude",
        "sessions.jsonl",
        &[
            json!({"sessionId":"a","type":"user","message":{"content":"match"}}),
            json!({"sessionId":"a","type":"user","agentId":"first","message":{"content":"match"}}),
            json!({"sessionId":"a","type":"user","agentId":"sub","message":{"content":"match"}}),
            json!({"sessionId":"b","type":"user","message":{"content":"match"}}),
        ],
    );
    run(&f, &["index", "--source", &source], 0);
    // Only the attached usage index has the link, as for a proxy-only hit.
    f.ok(&["index", "--source", &source]);
    rusqlite::Connection::open(f.0.join("private/bench.db"))
        .unwrap()
        .execute("UPDATE events SET parent=NULL", [])
        .unwrap();
    let path = f.0.join("cases.json");
    fs::write(
        &path,
        json!([{"query":"match","session_ids":["claude:a:agent:sub"]}]).to_string(),
    )
    .unwrap();
    let score = |k| {
        run(
            &f,
            &["eval", "--queries", path.to_str().unwrap(), "--k", k],
            0,
        )["scores"]["keyword"]
            .clone()
    };
    assert_eq!(score("3"), json!({"recall_at_k":0.0,"mrr":1.0/4.0}));
    assert_eq!(score("4"), json!({"recall_at_k":1.0,"mrr":1.0/4.0}));
}

#[test]
fn tantivy_bench_counts_all_files_and_eval_uses_the_selected_engine() {
    let f = Fixture::new();
    let result = run(
        &f,
        &[
            "--engine",
            "tantivy",
            "bench",
            "--source",
            SOURCE,
            "--queries",
            QUERIES,
            "--repeat",
            "1",
        ],
        0,
    );
    provenance(&result);
    assert_eq!(result["engine"], "tantivy");
    assert!(result["new_line_ms"].as_f64().unwrap() > 0.0);
    assert!(
        result["index_bytes"].as_u64().unwrap()
            > fs::metadata(f.0.join("private/bench.db")).unwrap().len()
    );
    let eval = run(
        &f,
        &["--engine", "tantivy", "eval", "--queries", QUERIES],
        0,
    );
    assert_eq!(eval["scores"]["keyword"]["recall_at_k"], 0.375);
    assert_eq!(eval["scores"]["keyword"]["mrr"], 0.5);
}
