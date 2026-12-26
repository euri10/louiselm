//! Both binaries resolve relative index names under the same privacy policy.
#![allow(clippy::unwrap_used, reason = "Controlled disposable fixtures")]

use serde_json::Value;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::Command;

const USAGE: &str = env!("CARGO_BIN_EXE_louiselm-usage");
const RECALL: &str = env!("CARGO_BIN_EXE_louiselm-recall");
const STATS: &[&str] = &["stats", "commands", "--limit", "1"];
const INDEX: &[&str] = &["index", "--source", "claude=events.jsonl"];

fn private_dir() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(
        dir.path().join("events.jsonl"),
        b"{\"sessionId\":\"demo\",\"type\":\"user\",\"message\":{\"content\":\"violet\"}}\n",
    )
    .unwrap();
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
