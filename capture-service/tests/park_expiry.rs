//! Exercise the real service reaper without access to any installed tracker.
#![cfg(unix)]
#![allow(clippy::unwrap_used, reason = "Fixture setup failures abort the test.")]

#[path = "support/socket_fixture.rs"]
mod socket_fixture;

use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::Command,
    thread,
    time::{Duration, Instant},
};

const ID: &str = "12345678-2222-4111-8111-111111111111";

fn command(root: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_louiselm-capture"));
    command
        .env_clear()
        .current_dir(root)
        .env("HOME", root)
        .env("XDG_STATE_HOME", root)
        .env("XDG_CONFIG_HOME", root)
        .env("XDG_DATA_HOME", root);
    command
}

fn park(root: &Path, ids: &str, guards: Option<Value>) {
    let cwd = root.join("a");
    let session = [
        "--id",
        ID,
        "--session-id",
        "agent/test",
        "--agent",
        "agent",
        "--acp-session-id",
        "test",
        "--cwd",
        cwd.to_str().unwrap(),
        "--load-session",
        "true",
    ];
    let mut park = command(root);
    park.args(["run", "park"])
        .args(session)
        .args(["--claims", ids]);
    if let Some(guards) = guards {
        park.arg("--claim-guards").arg(guards.to_string());
    }
    for cmd in [
        command(root).args([
            "run",
            "admit",
            "--id",
            ID,
            "--generated-work-max",
            "1",
            "--park-ttl-ms",
            "1",
        ]),
        command(root).args(["run", "attach"]).args(session),
        &mut park,
    ] {
        let output = cmd.output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}

fn record(root: &Path) -> Value {
    serde_json::from_slice(
        &fs::read(root.join(format!("louiselm/workflow/runs/{ID}.json"))).unwrap(),
    )
    .unwrap()
}

fn serve(root: &Path, workspace: &str) -> String {
    let log = root.join("diagnostics");
    thread::sleep(Duration::from_millis(5));
    let mut child = command(root)
        .arg("serve")
        .env("LOUISELM_RUNS_ENABLED", "true")
        .env("LOUISELM_ATTENTION_ENABLED", "true")
        .env("LOUISELM_BEADS_WORKSPACE", root.join(workspace))
        .env("LOUISELM_REAL_BR", root.join("br"))
        .stderr(fs::File::create(&log).unwrap())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while child.try_wait().unwrap().is_none()
        && !fs::read_to_string(&log).unwrap().contains('\n')
        && Instant::now() < deadline
    {
        thread::sleep(Duration::from_millis(10));
    }
    child.kill().unwrap();
    child.wait().unwrap();
    fs::read_to_string(log).unwrap()
}

fn fixture(script: &str) -> tempfile::TempDir {
    let dir = socket_fixture::root().unwrap();
    for workspace in ["a", "b"] {
        let beads = dir.path().join(workspace).join(".beads");
        fs::create_dir_all(&beads).unwrap();
        fs::write(beads.join("beads.db"), "").unwrap();
    }
    let br = dir.path().join("br");
    fs::write(&br, format!("#!/bin/sh\n{script}")).unwrap();
    fs::set_permissions(br, fs::Permissions::from_mode(0o700)).unwrap();
    dir
}

#[test]
fn ids_alone_never_authorize_release() {
    let dir = fixture("echo called >> ../observed");
    let root = dir.path();
    park(root, "synthetic-only", None);
    let diagnostics = serve(root, "b");
    assert!(
        !root.join("observed").exists(),
        "service invoked br in B for a Park from A"
    );
    assert!(diagnostics.contains(ID) && diagnostics.contains("missing claim guard"));
    assert_eq!(record(root)["cleanup"][0]["completed"], false);
}

// Simulate two transfers *inside* the update, after the last ownership read.
// A third write succeeds but loses its reply, and a fourth is acknowledged.
#[test]
fn expiry_fences_transfers_and_reclaim_and_replays_only_unconfirmed_cleanup() {
    let dir = fixture(
        r#"set -eu
[ "$PWD" = "$HOME/a" ] || exit 2
echo "$1 $2" >> ../calls
case "$1" in
show)
  owner='"agent/test"'
  revision=2026-12-17T17:00:00.123456789Z
  if [ -f "$2" ]; then
    revision=2026-12-17T17:00:01Z
    case "$2" in
      test-transfer) owner='"agent/other"' ;;
      test-reclaim) ;;
      *) owner=null ;;
    esac
  fi
  printf '[{"id":"%s","status":"in_progress","assignee":%s,"updated_at":"%s"}]' "$2" "$owner" "$revision"
  ;;
update)
  [ "$3" = --assignee ] && [ -z "$4" ] && [ "$5" = --actor ] && [ "$6" = reaper/agent/test ] || exit 3
  [ "$7" = --if-unchanged ] && [ "$8" = 2026-12-17T17:00:00.123456789Z ] || exit 4
  [ "$9" = --db ] && [ "${10}" = "$PWD/.beads/beads.db" ] && [ "${11}" = --json ] && [ "$#" = 11 ] || exit 5
  echo changed > "$2"
  case "$2" in
    test-transfer|test-reclaim) echo private >&2; exit 6 ;;
  esac
  echo "$2" >> ../released
  [ "$2" != test-lost ] || exit 1
  printf '[{"id":"%s","assignee":null}]' "$2"
  ;;
*) exit 7 ;;
esac"#,
    );
    let root = dir.path();
    let ids = ["test-transfer", "test-reclaim", "test-lost", "test-ok"];
    let guards: serde_json::Map<_, _> = ids
        .iter()
        .map(|id| {
            (
                (*id).to_owned(),
                json!({
                    "database_path":root.join("a/.beads/beads.db"),
                    "updated_at":"2026-12-17T17:00:00.123456789Z"
                }),
            )
        })
        .collect();
    park(root, &ids.join(","), Some(Value::Object(guards)));
    assert!(serve(root, "b").contains("tracker mismatch"));
    assert!(!root.join("calls").exists());
    let first = serve(root, "a");
    assert!(first.contains("--if-unchanged") && !first.contains("private"));
    assert_eq!(record(root)["cleanup"][3]["completed"], true);
    let second = serve(root, "a");
    assert!(second.contains("claim revision changed"));
    let journal = record(root);
    for (index, complete) in [true, false, true, true].into_iter().enumerate() {
        assert_eq!(journal["cleanup"][index]["completed"], complete);
    }
    assert_eq!(
        fs::read_to_string(root.join("released")).unwrap(),
        "test-lost\ntest-ok\n"
    );
    let calls = fs::read_to_string(root.join("calls")).unwrap();
    assert_eq!(calls.matches("update ").count(), 4);
    assert_eq!(calls.matches("show test-ok").count(), 1);
}
