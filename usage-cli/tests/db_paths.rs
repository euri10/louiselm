//! Both binaries resolve relative index names under the same privacy policy.
#![allow(clippy::unwrap_used, reason = "Controlled disposable fixtures")]

use serde_json::{Value, json};
use std::fs;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::process::Command;

const USAGE: &str = env!("CARGO_BIN_EXE_louiselm-usage");
const RECALL: &str = env!("CARGO_BIN_EXE_louiselm-recall");
const STATS: &[&str] = &["stats", "commands", "--limit", "1"];
const INDEX: &[&str] = &["index", "--source", "claude=events.jsonl"];

fn private_dir() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    sessions(dir.path(), &["demo"], "/demo");
    dir
}

fn run(dir: &Path, binary: &str, db: &str, args: &[&str], exit: i32) -> Value {
    let output = Command::new(binary)
        .env_clear()
        .env("HOME", dir)
        .current_dir(dir)
        .args(["--db", db])
        .args(args)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(exit), "{output:?}");
    serde_json::from_slice(if exit == 0 {
        &output.stdout
    } else {
        &output.stderr
    })
    .unwrap()
}

#[test]
fn second_first_run_retries_the_same_file_after_schema_commit() {
    for (binary, schema) in [
        (USAGE, include_str!("../src/schema.sql")),
        (RECALL, include_str!("../src/recall/schema.sql")),
    ] {
        let dir = private_dir();
        let path = dir.path().join("new.db");
        let busy = || {
            let error = run(dir.path(), binary, "new.db", INDEX, 3);
            assert_eq!(error["error"]["code"], "storage_error");
            let message = error["error"]["message"].as_str().unwrap();
            assert!(
                message.contains("busy") && message.contains("retry"),
                "{message}"
            );
            assert!(!message.contains("rebuild"));
        };
        // Stop the creator first after exclusive creation, then just before commit.
        fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .unwrap();
        busy();
        assert_eq!(fs::metadata(&path).unwrap().len(), 0);
        let mut creator = rusqlite::Connection::open(&path).unwrap();
        let transaction = creator.transaction().unwrap();
        transaction.execute_batch(schema).unwrap();
        busy();
        transaction.commit().unwrap();
        run(dir.path(), binary, "new.db", INDEX, 0);
    }
}

#[test]
fn foreign_tables_without_version_markers_are_not_an_empty_index() {
    let dir = private_dir();
    let path = dir.path().join("foreign.db");
    let db = rusqlite::Connection::open(&path).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    db.execute_batch("CREATE TABLE unrelated(id);").unwrap();
    let original = fs::read(&path).unwrap();
    for binary in [USAGE, RECALL] {
        let error = run(dir.path(), binary, "foreign.db", INDEX, 3);
        assert!(
            error["error"]["message"]
                .as_str()
                .unwrap()
                .contains("Unsupported index schema")
        );
        assert_eq!(fs::read(&path).unwrap(), original);
    }
}

#[test]
fn bare_query_matches_explicit_paths() {
    let dir = private_dir();
    let cwd = dir.path();
    run(cwd, USAGE, "./t.sqlite3", INDEX, 0);
    let absolute = cwd.join("t.sqlite3");
    let expected = run(cwd, USAGE, absolute.to_str().unwrap(), STATS, 0);
    for name in ["./t.sqlite3", "t.sqlite3"] {
        assert_eq!(run(cwd, USAGE, name, STATS, 0), expected);
    }
}

#[test]
fn missing_query_names_the_index_without_creating_it() {
    let dir = private_dir();
    let error = run(dir.path(), USAGE, "missing.sqlite3", STATS, 3);
    assert_eq!(error["error"]["code"], "index_missing");
    assert!(
        error["error"]["message"]
            .as_str()
            .unwrap()
            .contains("missing.sqlite3")
    );
    assert!(!dir.path().join("missing.sqlite3").exists());
}

#[test]
fn bare_recall_index_and_usage_attachment() {
    let dir = private_dir();
    let cwd = dir.path();
    run(cwd, RECALL, "recall.db", INDEX, 0);
    run(cwd, USAGE, "usage.db", INDEX, 0);
    let result = run(
        cwd,
        RECALL,
        "recall.db",
        &["--usage-db", "usage.db", "search", "violet"],
        0,
    );
    assert_eq!(result["coverage"]["usage"], "attached");
    assert_eq!(result["rows"][0]["session_id"], "claude:demo");
}

#[test]
fn bare_names_still_require_a_private_directory() {
    let dir = private_dir();
    let cwd = dir.path();
    run(cwd, USAGE, "./existing.db", INDEX, 0);
    fs::set_permissions(cwd, fs::Permissions::from_mode(0o755)).unwrap();
    for (db, args) in [("existing.db", STATS), ("new.db", INDEX)] {
        let error = run(cwd, USAGE, db, args, 3);
        assert_eq!(error["error"]["code"], "storage_error");
        assert!(
            error["error"]["message"]
                .as_str()
                .unwrap()
                .contains("private directory")
        );
    }
    assert!(!cwd.join("new.db").exists());
}

fn sessions(cwd: &Path, names: &[&str], project: &str) {
    let mut events = String::new();
    for name in names {
        let event =
            json!({"sessionId":name,"cwd":project,"type":"user","message":{"content":"violet"}});
        events.push_str(&event.to_string());
        events.push('\n');
    }
    fs::write(cwd.join("events.jsonl"), events).unwrap();
}

fn assert_stale(error: &Value) {
    assert_eq!(error["error"]["code"], "invalid_query");
    assert_eq!(error["error"]["message"], "Invalid or stale cursor");
}

#[test]
fn cursor_rejects_another_recall_database_at_the_same_generation() {
    let dir = private_dir();
    let cwd = dir.path();
    sessions(cwd, &["first", "second"], "/demo");
    run(cwd, RECALL, "original.db", INDEX, 0);
    let query = ["search", "violet", "--limit", "1"];
    let page = run(cwd, RECALL, "original.db", &query, 0);
    let cursor = page["next_cursor"].as_str().unwrap();
    let next = [query.as_slice(), &["--cursor", cursor]].concat();
    let tail = run(cwd, RECALL, "original.db", &next, 0);
    assert_eq!(tail["rows"].as_array().unwrap().len(), 1);
    assert_ne!(page["rows"][0]["session_id"], tail["rows"][0]["session_id"]);
    assert!(tail["next_cursor"].is_null());

    fs::copy(cwd.join("original.db"), cwd.join("copy.db")).unwrap();
    assert_stale(&run(cwd, RECALL, "copy.db", &next, 2));
    sessions(cwd, &["third", "fourth"], "/demo");
    for engine in ["fts5", "tantivy"] {
        let db = format!("{engine}.db");
        let engine_args = ["--engine", engine];
        let index = run(
            cwd,
            RECALL,
            &db,
            &[engine_args.as_slice(), INDEX].concat(),
            0,
        );
        assert_eq!(index["generation"], page["generation"]);
        assert_eq!(index["engine"], engine);
        assert_stale(&run(
            cwd,
            RECALL,
            &db,
            &[engine_args.as_slice(), &next].concat(),
            2,
        ));
    }
    fs::copy(cwd.join("fts5.db"), cwd.join("original.db")).unwrap();
    assert_stale(&run(cwd, RECALL, "original.db", &next, 2));
    fs::rename(cwd.join("fts5.db"), cwd.join("original.db")).unwrap();
    assert_stale(&run(cwd, RECALL, "original.db", &next, 2));
}

#[test]
fn cursor_rejects_another_usage_database_at_the_same_generation() {
    let dir = private_dir();
    let cwd = dir.path();
    sessions(cwd, &["first", "second"], "/demo");
    run(cwd, RECALL, "recall.db", INDEX, 0);
    run(cwd, USAGE, "original.db", INDEX, 0);
    sessions(cwd, &["first", "second"], "/elsewhere");
    run(cwd, USAGE, "other.db", INDEX, 0);
    let search = |usage: &str, extra: &[&str], exit| {
        let mut args = vec![
            "--usage-db",
            usage,
            "search",
            "violet",
            "--project",
            "/demo",
            "--limit",
            "1",
        ];
        args.extend_from_slice(extra);
        run(cwd, RECALL, "recall.db", &args, exit)
    };
    let page = search("original.db", &[], 0);
    let other = search("other.db", &[], 0);
    assert_eq!(
        page["coverage"]["usage_generation"],
        other["coverage"]["usage_generation"]
    );
    assert_eq!(other["rows"], json!([]));
    let next = ["--cursor", page["next_cursor"].as_str().unwrap()];
    assert_eq!(
        search("original.db", &next, 0)["rows"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_stale(&search("other.db", &next, 2));
    fs::copy(cwd.join("other.db"), cwd.join("original.db")).unwrap();
    assert_stale(&search("original.db", &next, 2));
}
