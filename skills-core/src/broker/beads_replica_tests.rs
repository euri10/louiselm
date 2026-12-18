#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    reason = "Disposable upstream fixtures assert tracker outcomes."
)]

use super::*;
use crate::Digest;
use std::{os::unix::fs::PermissionsExt, process::Command};

fn native(
    program: &Path,
    workspace: &Path,
    beads: Option<&Path>,
    args: &[&str],
) -> serde_json::Value {
    let mut command = Command::new(program);
    command.args(args).env_clear().current_dir(workspace);
    if let Some(beads) = beads {
        command.env("BEADS_DIR", beads);
    }
    let output = command.output().unwrap();
    assert!(
        output.status.success(),
        "upstream fixture failed (BEADS_DIR={beads:?}, cwd={workspace:?}): {output:?}"
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn replica_build_explicitly_imports_the_exported_history() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source");
    fs::create_dir_all(source.join(".beads")).unwrap();
    let program = fixture.path().join("br");
    fs::write(
        &program,
        br#"#!/bin/sh
set -eu
test "$1" = sync
case "$2" in
  --flush-only)
    test "$FSQLITE_TRUSTED_UNIX_GID" = 1500
    test "$FSQLITE_TRUSTED_UNIX_DATABASE" = "$PWD/.beads/beads.db"
    test "$BEADS_JSONL" = "$PWD/.beads/issues.jsonl"
    printf issues > "$BEADS_JSONL"
    if [ ! -f omit-history ]; then
      printf history > "${BEADS_JSONL%/*}/issues.history.jsonl"
    fi
    ;;
  --import-only)
    test -z "${FSQLITE_TRUSTED_UNIX_DATABASE+x}"
    test -z "${FSQLITE_TRUSTED_UNIX_GID+x}"
    test -f "$BEADS_DIR/issues.history.jsonl"
    printf database > "$BEADS_DIR/beads.db"
    ;;
  *) exit 1 ;;
esac
"#,
    )
    .unwrap();
    fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).unwrap();
    let tracker = TrackerConfig {
        program_digest: Digest::of(&fs::read(&program).unwrap()),
        program,
        workspace_root: source,
        scratch: fixture.path().into(),
        trusted_group: Some(1500),
    };
    let files = export(&tracker, "fixture/replica").unwrap();
    assert_eq!(files[".beads/issues.history.jsonl"], b"history");
    assert_eq!(files[".beads/beads.db"], b"database");
    fs::remove_file(tracker.workspace_root.join(".beads/issues.history.jsonl")).unwrap();
    fs::write(tracker.workspace_root.join("omit-history"), []).unwrap();
    assert!(matches!(
        export(&tracker, "fixture/replica"),
        Err(BrokerError::TrackerConfiguration(
            "incomplete tracker export"
        ))
    ));
}

#[test]
#[ignore = "requires explicit upstream br and a disposable tracker snapshot"]
fn real_br_replica_preserves_representative_tracker_history() {
    let program = PathBuf::from(std::env::var_os("LOUISELM_TEST_BR").expect("upstream br"));
    let snapshot = PathBuf::from(
        std::env::var_os("LOUISELM_TEST_TRACKER_SNAPSHOT").expect("disposable tracker snapshot"),
    );
    let issue = std::env::var("LOUISELM_TEST_TRACKER_ISSUE").expect("snapshot issue");
    let beads = snapshot.join(".beads");
    if let Ok(wal) = fs::metadata(beads.join("beads.db-wal")) {
        assert_eq!(wal.len(), 0, "snapshot database must be checkpointed");
    }
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source");
    fs::create_dir_all(source.join(".beads")).unwrap();
    for name in [
        "beads.db",
        "config.yaml",
        "issues.jsonl",
        "issues.history.jsonl",
        "metadata.json",
        "policy.yaml",
    ] {
        fs::copy(beads.join(name), source.join(".beads").join(name)).unwrap();
    }
    let tracker = TrackerConfig {
        program_digest: Digest::of(&fs::read(&program).unwrap()),
        program: program.clone(),
        workspace_root: source.clone(),
        scratch: fixture.path().into(),
        trusted_group: None,
    };
    let replica = fixture.path().join("replica");
    fs::create_dir(&replica).unwrap();
    let files = export(&tracker, "fixture/replica").unwrap();
    assert!(files.contains_key(".beads/issues.history.jsonl"));
    beads_replica::publish(&replica, "first", &files).unwrap();
    let current = replica.join("current/.beads");
    let mut before = native(&program, &source, None, &["show", &issue, "--json"]);
    let mut after = native(
        &program,
        fixture.path(),
        Some(&current),
        &["show", &issue, "--json"],
    );
    // This local database path is deliberately not part of portable JSONL.
    for view in [&mut before, &mut after] {
        view[0].as_object_mut().unwrap().remove("source_repo_path");
    }
    assert!(before == after, "native issue views differ");
    for name in ["issues.jsonl", "issues.history.jsonl"] {
        let original = fs::read(beads.join(name)).unwrap();
        assert!(
            original == fs::read(source.join(".beads").join(name)).unwrap(),
            "source {name} changed"
        );
        assert!(
            original == fs::read(current.join(name)).unwrap(),
            "replica {name} changed"
        );
    }
    let events = |database: &Path| {
        let output = Command::new("/usr/bin/sqlite3")
            .arg(format!("file:{}?mode=ro", database.display()))
            .arg("select count(*) from events")
            .output()
            .unwrap();
        assert!(output.status.success(), "event count unavailable");
        String::from_utf8(output.stdout).unwrap()
    };
    let source_events = events(&source.join(".beads/beads.db"));
    assert_ne!(source_events.trim(), "0");
    assert_eq!(source_events, events(&current.join("beads.db")));
}

#[test]
#[ignore = "requires explicit upstream br (and optionally bvr), no network"]
#[expect(
    clippy::too_many_lines,
    reason = "One disposable real-upstream lifecycle proves read parity, mutation refresh and canonical isolation."
)]
fn real_br_replica_preserves_native_reads_after_refresh() {
    let program = PathBuf::from(std::env::var_os("LOUISELM_TEST_BR").expect("upstream br"));
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source");
    fs::create_dir(&source).unwrap();
    native(
        &program,
        &source,
        None,
        &[
            "init",
            "--prefix",
            "fixture",
            "--actor",
            "fixture/setup",
            "--json",
        ],
    );
    let issue = native(
        &program,
        &source,
        None,
        &[
            "create",
            "Replica target",
            "--actor",
            "fixture/setup",
            "--json",
        ],
    );
    let id = issue["id"].as_str().unwrap();
    let tracker = TrackerConfig {
        program_digest: Digest::of(&fs::read(&program).unwrap()),
        program: program.clone(),
        workspace_root: source.clone(),
        scratch: fixture.path().into(),
        trusted_group: None,
    };
    let replica = fixture.path().join("replica");
    fs::create_dir(&replica).unwrap();
    beads_replica::publish(
        &replica,
        "first",
        &export(&tracker, "fixture/replica").unwrap(),
    )
    .unwrap();
    let current = replica.join("current/.beads");
    let first = native(
        &program,
        fixture.path(),
        Some(&current),
        &["show", id, "--json"],
    );
    assert_eq!(first[0]["title"], "Replica target");
    native(
        &program,
        &source,
        None,
        &[
            "comments",
            "add",
            id,
            "--message",
            "canonical comment",
            "--actor",
            "fixture/replica",
            "--json",
        ],
    );
    let before = native(
        &program,
        fixture.path(),
        Some(&current),
        &["comments", "list", id, "--json"],
    );
    assert_eq!(before.as_array().unwrap().len(), 0);
    beads_replica::publish(
        &replica,
        "second",
        &export(&tracker, "fixture/replica").unwrap(),
    )
    .unwrap();
    let after = native(
        &program,
        fixture.path(),
        Some(&current),
        &["comments", "list", id, "--json"],
    );
    assert_eq!(after.as_array().unwrap().len(), 1);
    assert_eq!(after[0]["text"], "canonical comment");
    assert_eq!(
        native(
            &program,
            fixture.path(),
            Some(&current),
            &["ready", "--json"]
        )[0]["id"],
        id
    );
    if let Some(viewer) = std::env::var_os("LOUISELM_TEST_BVR") {
        let next = native(
            Path::new(&viewer),
            fixture.path(),
            Some(&current),
            &["--robot-next"],
        );
        assert_eq!(next["id"], id);
    }
    // Local edits are disposable and have no route back to canonical state.
    native(
        &program,
        fixture.path(),
        Some(&current),
        &[
            "update",
            id,
            "--title",
            "local only",
            "--actor",
            "fixture/session",
            "--json",
        ],
    );
    assert_eq!(
        native(&program, &source, None, &["show", id, "--json"])[0]["title"],
        "Replica target"
    );
    assert_divergent_edits_refused(&tracker, &current, id);
}

fn assert_divergent_edits_refused(tracker: &TrackerConfig, peer: &Path, id: &str) {
    let source = &tracker.workspace_root;
    let canonical = source.join(".beads");
    native(
        &tracker.program,
        source,
        None,
        &[
            "update",
            id,
            "--title",
            "canonical edit",
            "--no-auto-flush",
            "--actor",
            "fixture/replica",
            "--json",
        ],
    );
    // A flush must leave the canonical receipt usable on the next refresh.
    export(tracker, "fixture/replica").unwrap();
    assert_eq!(
        native(&tracker.program, source, None, &["show", id, "--json"])[0]["title"],
        "canonical edit"
    );
    export(tracker, "fixture/replica").unwrap();
    // Simulate receiving the other writer's earlier edit without resolving it.
    let pair = ["issues.jsonl", "issues.history.jsonl"];
    for name in pair {
        fs::copy(peer.join(name), canonical.join(name)).unwrap();
    }
    assert!(matches!(
        export(tracker, "fixture/replica"),
        Err(BrokerError::TrackerConfiguration(
            "cannot export canonical tracker"
        ))
    ));
    let refused = Command::new(&tracker.program)
        .env_clear()
        .current_dir(source)
        .args(["show", id, "--json"])
        .output()
        .unwrap();
    assert_eq!(refused.status.code(), Some(6));
    let error: serde_json::Value = serde_json::from_slice(&refused.stdout).unwrap();
    assert_eq!(error["error"]["code"], "SYNC_CONFLICT");
    for name in pair {
        assert!(
            fs::read(peer.join(name)).unwrap() == fs::read(canonical.join(name)).unwrap(),
            "conflict refusal changed {name}"
        );
    }
}

#[test]
fn rehearsal_separates_native_export_and_import_refusals() {
    use crate::broker::{operator::AuthorizationResponse, rehearsal::Code};
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source");
    fs::create_dir_all(source.join(".beads")).unwrap();
    let program = fixture.path().join("br");
    for (flag, expected) in [
        ("--flush-only", "tracker_export"),
        ("--import-only", "tracker_import"),
    ] {
        // The latter models installed stock case 12, before any worker exists.
        fs::write(
            &program,
            format!(
                r#"#!/bin/sh
echo 'private tracker diagnostic' >&2
if [ "$2" = "{flag}" ]; then exit 1; fi
printf issues > "$BEADS_JSONL"
printf history > "${{BEADS_JSONL%/*}}/issues.history.jsonl"
"#
            ),
        )
        .unwrap();
        fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).unwrap();
        let tracker = TrackerConfig {
            program_digest: Digest::of(&fs::read(&program).unwrap()),
            program: program.clone(),
            workspace_root: source.clone(),
            scratch: fixture.path().into(),
            trusted_group: None,
        };
        let mut check = Check::TrackerExport;
        let error = rehearsal_export(&tracker, Export::Replica, &mut check).unwrap_err();
        let response = AuthorizationResponse::RehearsalRefused {
            check,
            code: Code::from_error(&error),
        };
        assert_eq!(
            serde_json::to_value(response).unwrap(),
            serde_json::json!({"kind":"rehearsal_refused","check":expected,"code":"refused"})
        );
    }
}

#[test]
fn rehearsal_completion_rechecks_canonical_inputs_without_rebuilding_a_replica() {
    let fixture = tempfile::tempdir().unwrap();
    let source = fixture.path().join("source");
    fs::create_dir_all(source.join(".beads")).unwrap();
    let program = fixture.path().join("br");
    fs::write(
        &program,
        br#"#!/bin/sh
set -eu
case "$2" in
  --flush-only)
    printf issues > "$BEADS_JSONL"
    cat history > "${BEADS_JSONL%/*}/issues.history.jsonl"
    ;;
  --import-only)
    test ! -f "${TMPDIR%/*}/no-more-replicas"
    printf database > "$BEADS_DIR/beads.db"
    ;;
  *) exit 1 ;;
esac
"#,
    )
    .unwrap();
    fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).unwrap();
    let tracker = TrackerConfig {
        program_digest: Digest::of(&fs::read(&program).unwrap()),
        program,
        workspace_root: source.clone(),
        scratch: fixture.path().into(),
        trusted_group: None,
    };
    fs::write(source.join("history"), b"original").unwrap();
    let mut check = Check::TrackerExport;
    let (prepared, files) = rehearsal_export(&tracker, Export::Replica, &mut check).unwrap();
    assert_eq!(files[".beads/beads.db"], b"database");
    fs::write(fixture.path().join("no-more-replicas"), b"").unwrap();
    let recheck = || {
        rehearsal_export(&tracker, Export::Canonical, &mut Check::TrackerExport)
            .unwrap()
            .0
    };
    assert_eq!(recheck(), prepared);
    fs::write(source.join("history"), b"changed").unwrap();
    assert_ne!(recheck(), prepared);
    fs::write(source.join("history"), b"original").unwrap();
    fs::write(source.join(".beads/policy.yaml"), b"new policy").unwrap();
    assert_ne!(recheck(), prepared);
}
