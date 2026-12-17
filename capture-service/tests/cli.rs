//! Behavioral coverage for cli.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Test fixtures abort on setup failure and assert failures directly."
)]

use std::{
    fs,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

use louiselm_capture::PairingRegistry;

#[cfg(unix)]
#[path = "support/socket_fixture.rs"]
mod socket_fixture;

#[test]
fn argument_errors_are_redacted_and_do_not_create_storage() {
    for args in [
        vec!["list", "private-argument"],
        vec!["status", "--private-argument"],
        vec!["run", "admit", "--id", "private-argument", "--id", "other"],
        vec![
            "ingest-local",
            "--file",
            "private-argument",
            "--duration-ms",
            "0",
        ],
    ] {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data");
        let state = root.path().join("state");
        let output = command(&data, &state).args(args).output().unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert_eq!(output.stdout, [] as [u8; 0]);
        assert!(!String::from_utf8_lossy(&output.stderr).contains("private-argument"));
        assert!(!data.exists());
        assert!(!state.exists());
    }
}

#[test]
fn nested_help_succeeds_without_creating_storage() {
    for args in [
        vec!["--help"],
        vec!["run", "admit", "--help"],
        vec!["pair", "--help"],
    ] {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data");
        let state = root.path().join("state");
        let output = command(&data, &state).args(args).output().unwrap();
        assert!(output.status.success());
        assert!(String::from_utf8_lossy(&output.stdout).contains("Usage:"));
        assert_eq!(output.stderr, [] as [u8; 0]);
        assert!(!data.exists());
        assert!(!state.exists());
    }
}

#[test]
fn phone_enrollment_help_names_both_keys() {
    let root = tempfile::tempdir().unwrap();
    let data = root.path().join("data");
    let state = root.path().join("state");
    let inspect = command(&data, &state)
        .args(["phone-control", "--help"])
        .output()
        .unwrap();
    assert!(inspect.status.success());
    assert!(String::from_utf8_lossy(&inspect.stdout).contains("submitted phone keys"));
    let approve = command(&data, &state)
        .args(["phone-control", "approve", "--help"])
        .output()
        .unwrap();
    assert!(approve.status.success());
    let help = String::from_utf8_lossy(&approve.stdout);
    assert!(help.contains("Act key from the same pending enrollment"));
    assert!(help.contains("Unlocked-device read key from the same pending enrollment"));
    assert!(!data.exists());
    assert!(!state.exists());
}

#[test]
fn transcription_help_documents_the_default_and_override() {
    for args in [
        vec!["--help"],
        vec!["transcribe-once", "--help"],
        vec!["serve", "--help"],
    ] {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("data");
        let state = root.path().join("state");
        let output = command(&data, &state).args(args).output().unwrap();
        assert!(output.status.success());
        let help = String::from_utf8_lossy(&output.stdout);
        assert!(help.contains("LOUISELM_TRANSCRIPTION_MODEL (default: gpt-transcribe)"));
        assert!(help.contains("LOUISELM_CAPTURE_OPENAI_API_KEY"));
        assert_eq!(output.stderr, [] as [u8; 0]);
        assert!(!data.exists());
        assert!(!state.exists());
    }
}

#[test]
fn serve_requires_explicit_capabilities_before_creating_storage() {
    let root = tempfile::tempdir().unwrap();
    let data = root.path().join("data");
    let state = root.path().join("state");
    let mut child = command(&data, &state)
        .arg("serve")
        .env("LOUISELM_CAPTURE_OPENAI_API_KEY", "unused-test-credential")
        .env(
            "GOOGLE_APPLICATION_CREDENTIALS",
            root.path().join("absent.json"),
        )
        .env("LOUISELM_ATTENTION_ENABLED", "false")
        .env("LOUISELM_RUNS_ENABLED", "false")
        .env("LOUISELM_RECEIVER_ENABLED", "false")
        .env("LOUISELM_TRANSCRIPTION_ENABLED", "false")
        .env("LOUISELM_PUSH_ENABLED", "false")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while child.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("disabled service started instead of refusing startup");
        }
        thread::sleep(Duration::from_millis(10));
    }
    let output = child.wait_with_output().unwrap();
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("no capabilities enabled"));
    assert!(!data.exists());
    assert!(!state.exists());
}

#[test]
fn transcription_uses_only_the_capture_key() {
    let root = tempfile::tempdir().unwrap();
    let data = root.path().join("data");
    let state = root.path().join("state");

    let legacy = command(&data, &state)
        .arg("transcribe-once")
        .env("OPENAI_API_KEY", "unused-test-credential")
        .env_remove("LOUISELM_CAPTURE_OPENAI_API_KEY")
        .output()
        .unwrap();
    assert!(!legacy.status.success());
    assert!(
        String::from_utf8_lossy(&legacy.stderr)
            .contains("LOUISELM_CAPTURE_OPENAI_API_KEY is required")
    );

    // An empty disposable store exercises client construction and drop without
    // sending any transcription request.
    let once = command(&data, &state)
        .arg("transcribe-once")
        .env_remove("OPENAI_API_KEY")
        .env_remove("LOUISELM_TRANSCRIPTION_MODEL")
        .env("LOUISELM_CAPTURE_OPENAI_API_KEY", "unused-test-credential")
        .output()
        .unwrap();
    assert!(
        once.status.success(),
        "{}",
        String::from_utf8_lossy(&once.stderr)
    );
    assert_eq!(once.stdout, b"0\n");
    assert_eq!(once.stderr, [] as [u8; 0]);

    let capture = command(&data, &state)
        .arg("serve")
        .env_remove("OPENAI_API_KEY")
        .env("LOUISELM_CAPTURE_OPENAI_API_KEY", "unused-test-credential")
        .env("LOUISELM_TRANSCRIPTION_ENABLED", "true")
        .env("LOUISELM_RUNS_ENABLED", "true")
        .env_remove("LOUISELM_BEADS_WORKSPACE")
        .output()
        .unwrap();
    assert!(!capture.status.success());
    assert!(String::from_utf8_lossy(&capture.stderr).contains("LOUISELM_BEADS_WORKSPACE"));
}

#[cfg(unix)]
#[test]
fn run_br_shim_brokers_generation_and_passes_reads_through() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let recorded = temporary.path().join("arguments");
    let fake = temporary.path().join("fake-command");
    fs::write(
        &fake,
        format!(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > '{}'\n",
            recorded.display()
        ),
    )
    .expect("fake command");
    fs::set_permissions(&fake, fs::Permissions::from_mode(0o700)).expect("fake mode");
    let shim = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../scripts/run-tools/br");

    let generated = Command::new(&shim)
        .args(["q", "captured", "idea"])
        .env("LOUISELM_CAPTURE", &fake)
        .env("LOUISELM_REAL_BR", &fake)
        .output()
        .expect("shim generation");
    assert!(generated.status.success());
    assert_eq!(
        fs::read_to_string(&recorded).expect("generated arguments"),
        "--require-interface=1\nrun\ngenerate\n--command\nq\n--\ncaptured\nidea\n"
    );

    let read = Command::new(&shim)
        .args(["ready", "--json"])
        .env("LOUISELM_CAPTURE", &fake)
        .env("LOUISELM_REAL_BR", &fake)
        .output()
        .expect("shim read");
    assert!(read.status.success());
    assert_eq!(
        fs::read_to_string(&recorded).expect("read arguments"),
        "ready\n--json\n"
    );
}

#[test]
fn local_ingest_and_list_expose_the_durable_inbox() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let audio = temporary.path().join("idea.wav");
    let id = "11111111-1111-4111-8111-111111111111";

    let mut ingest = command(&data, &state);
    ingest.args([
        "ingest-local",
        "--file",
        audio.to_str().expect("audio path"),
        "--id",
        id,
        "--recorded-at-ms",
        "1765000000000",
        "--duration-ms",
        "4200",
        "--mime",
        "audio/wav",
    ]);
    let list = || {
        let output = command(&data, &state).arg("list").output().unwrap();
        assert!(output.status.success(), "{:?}", output.stderr);
        serde_json::from_slice::<Vec<serde_json::Value>>(&output.stdout).expect("list JSON")
    };

    fs::write(&audio, []).unwrap();
    let rejected = ingest.output().unwrap();
    assert_eq!(rejected.status.code(), Some(1));
    assert_eq!(rejected.stdout, [] as [u8; 0]);
    let error = String::from_utf8_lossy(&rejected.stderr);
    assert!(error.contains("audio is empty") && error.contains("record again"));
    assert_eq!(list().len(), 0);

    fs::write(&audio, b"speech").expect("audio");
    let ingest = ingest.output().expect("ingest command");
    assert!(ingest.status.success(), "{:?}", ingest.stderr);

    let listed = list();
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0]["record"]["id"], id);
    assert_eq!(listed[0]["state"]["transcription"]["status"], "pending");
    assert_eq!(listed[0]["transcript"], serde_json::Value::Null);
    assert!(
        listed[0]["audio_path"]
            .as_str()
            .expect("audio path")
            .ends_with("audio.wav")
    );
}

#[test]
fn run_admission_exposes_the_approved_generated_work_ceiling() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let run_id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    let arguments = ["run", "admit", "--id", run_id];

    let admitted = command(&data, &state)
        .args(arguments)
        .args(["--generated-work-max", "5", "--park-ttl-ms", "3600000"])
        .output()
        .expect("admit Run");
    assert!(admitted.status.success(), "{:?}", admitted.stderr);
    let response: serde_json::Value =
        serde_json::from_slice(&admitted.stdout).expect("admission JSON");
    assert_eq!(response["id"], run_id);
    assert_eq!(response["state"], "active");
    assert_eq!(response["generated_work"]["ceiling"], 5);
    assert_eq!(response["generated_work"]["consumed"], 0);
    assert_eq!(response["generated_work"]["reserved"], 0);
    assert!(
        response["token"]
            .as_str()
            .is_some_and(|token| !token.is_empty())
    );

    let lowering = command(&data, &state)
        .args(arguments)
        .args(["--generated-work-max", "4", "--park-ttl-ms", "3600000"])
        .output()
        .expect("lower ceiling");
    assert!(!lowering.status.success());
}

#[cfg(unix)]
#[test]
fn ambiguous_cli_retry_reuses_the_supplied_mutation_identity() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let run_id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    let mutation_id = "11111111-2222-4333-8444-555555555555";
    let admitted = command(&data, &state)
        .args([
            "run",
            "admit",
            "--id",
            run_id,
            "--generated-work-max",
            "1",
            "--park-ttl-ms",
            "3600000",
        ])
        .output()
        .expect("admit Run");
    assert!(admitted.status.success(), "{:?}", admitted.stderr);
    let admission: serde_json::Value =
        serde_json::from_slice(&admitted.stdout).expect("admission JSON");
    let token = admission["token"].as_str().expect("generate token");
    let attached = command(&data, &state)
        .args([
            "run",
            "attach",
            "--id",
            run_id,
            "--session-id",
            "codex/session-1",
            "--agent",
            "codex",
            "--acp-session-id",
            "session-1",
            "--cwd",
            "/tmp/project",
            "--load-session",
            "true",
        ])
        .output()
        .expect("attach Run");
    assert!(attached.status.success(), "{:?}", attached.stderr);

    let counter = temporary.path().join("create-count");
    let issue = temporary.path().join("issue.json");
    let fake_br = temporary.path().join("fake-br");
    fs::write(
        &fake_br,
        format!(
            "#!/bin/sh\nset -eu\ncase \"$1\" in\n  create)\n    external_ref=\n    shift\n    while [ \"$#\" -gt 0 ]; do\n      if [ \"$1\" = --external-ref ]; then external_ref=$2; break; fi\n      shift\n    done\n    count=0\n    if [ -f '{counter}' ]; then count=$(cat '{counter}'); fi\n    count=$((count + 1))\n    printf '%s' \"$count\" > '{counter}'\n    printf '[{{\"id\":\"qa-generated\",\"external_ref\":\"%s\"}}]\\n' \"$external_ref\" > '{issue}'\n    exit 1\n    ;;\n  list) cat '{issue}' ;;\n  *) exit 2 ;;\nesac\n",
            counter = counter.display(),
            issue = issue.display(),
        ),
    )
    .expect("fake br");
    fs::set_permissions(&fake_br, fs::Permissions::from_mode(0o700)).expect("fake br mode");
    let database = temporary.path().join("beads.db");
    let invoke = || {
        let mut process = command(&data, &state);
        process
            .args([
                "run",
                "generate",
                "--command",
                "create",
                "--",
                "--title",
                "Generated",
            ])
            .env("LOUISELM_RUN_ID", run_id)
            .env("LOUISELM_RUN_TOKEN", token)
            .env("LOUISELM_MUTATION_ID", mutation_id)
            .env("LOUISELM_REAL_BR", &fake_br)
            .env("BEADS_DB", &database);
        process
    };

    let first = invoke().output().expect("ambiguous first attempt");
    assert!(!first.status.success());
    assert!(
        String::from_utf8(first.stderr)
            .expect("first stderr")
            .contains(mutation_id)
    );
    let second = invoke().output().expect("reconciled retry");
    assert!(second.status.success(), "{:?}", second.stderr);
    assert_eq!(fs::read_to_string(counter).expect("create count"), "1");
}

#[cfg(unix)]
#[test]
fn distinct_logical_mutations_receive_distinct_identities_and_both_create() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let run_id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    let first_mutation_id = "11111111-2222-4333-8444-555555555555";
    let second_mutation_id = "22222222-3333-4444-8555-666666666666";
    let admitted = command(&data, &state)
        .args([
            "run",
            "admit",
            "--id",
            run_id,
            "--generated-work-max",
            "2",
            "--park-ttl-ms",
            "3600000",
        ])
        .output()
        .expect("admit Run");
    assert!(admitted.status.success(), "{:?}", admitted.stderr);
    let admission: serde_json::Value =
        serde_json::from_slice(&admitted.stdout).expect("admission JSON");
    let token = admission["token"].as_str().expect("generate token");
    let attached = command(&data, &state)
        .args([
            "run",
            "attach",
            "--id",
            run_id,
            "--session-id",
            "codex/session-1",
            "--agent",
            "codex",
            "--acp-session-id",
            "session-1",
            "--cwd",
            "/tmp/project",
            "--load-session",
            "true",
        ])
        .output()
        .expect("attach Run");
    assert!(attached.status.success(), "{:?}", attached.stderr);

    let counter = temporary.path().join("create-count");
    let issue = temporary.path().join("issue.json");
    let fake_br = temporary.path().join("fake-br");
    fs::write(
        &fake_br,
        format!(
            "#!/bin/sh\nset -eu\ncase \"$1\" in\n  create)\n    external_ref=\n    shift\n    while [ \"$#\" -gt 0 ]; do\n      if [ \"$1\" = --external-ref ]; then external_ref=$2; break; fi\n      shift\n    done\n    count=0\n    if [ -f '{counter}' ]; then count=$(cat '{counter}'); fi\n    count=$((count + 1))\n    printf '%s' \"$count\" > '{counter}'\n    printf '[{{\"id\":\"qa-generated\",\"external_ref\":\"%s\"}}]\\n' \"$external_ref\" > '{issue}'\n    exit 1\n    ;;\n  list) cat '{issue}' ;;\n  *) exit 2 ;;\nesac\n",
            counter = counter.display(),
            issue = issue.display(),
        ),
    )
    .expect("fake br");
    fs::set_permissions(&fake_br, fs::Permissions::from_mode(0o700)).expect("fake br mode");
    let database = temporary.path().join("beads.db");
    let invoke = |mutation_id: &str| {
        let mut process = command(&data, &state);
        process
            .args([
                "run",
                "generate",
                "--command",
                "create",
                "--",
                "--title",
                "Generated",
            ])
            .env("LOUISELM_RUN_ID", run_id)
            .env("LOUISELM_RUN_TOKEN", token)
            .env("LOUISELM_MUTATION_ID", mutation_id)
            .env("LOUISELM_REAL_BR", &fake_br)
            .env("BEADS_DB", &database);
        process.output().expect("ambiguous attempt")
    };

    let first = invoke(first_mutation_id);
    assert!(!first.status.success());
    assert!(
        String::from_utf8(first.stderr)
            .expect("first stderr")
            .contains(first_mutation_id)
    );
    let second = invoke(second_mutation_id);
    assert!(!second.status.success());
    let second_stderr = String::from_utf8(second.stderr).expect("second stderr");
    assert!(second_stderr.contains(second_mutation_id));
    assert!(!second_stderr.contains(first_mutation_id));
    assert_eq!(fs::read_to_string(counter).expect("create count"), "2");
}

/// Admit and attach a Run, returning its generate token.
fn admitted_run(
    data: &std::path::Path,
    state: &std::path::Path,
    run_id: &str,
    max: &str,
) -> String {
    let admitted = command(data, state)
        .args([
            "run",
            "admit",
            "--id",
            run_id,
            "--generated-work-max",
            max,
            "--park-ttl-ms",
            "3600000",
        ])
        .output()
        .expect("admit Run");
    assert!(admitted.status.success(), "{:?}", admitted.stderr);
    let admission: serde_json::Value =
        serde_json::from_slice(&admitted.stdout).expect("admission JSON");
    let token = admission["token"]
        .as_str()
        .expect("generate token")
        .to_owned();
    let attached = command(data, state)
        .args([
            "run",
            "attach",
            "--id",
            run_id,
            "--session-id",
            "codex/session-1",
            "--agent",
            "codex",
            "--acp-session-id",
            "session-1",
            "--cwd",
            "/tmp/project",
            "--load-session",
            "true",
        ])
        .output()
        .expect("attach Run");
    assert!(attached.status.success(), "{:?}", attached.stderr);
    token
}

#[test]
fn generator_reservations_round_trip_through_the_cli_and_replay_safely() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let run_id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    let mutation_id = "11111111-2222-4333-8444-555555555555";
    let token = admitted_run(&data, &state, run_id, "5");
    // The Run id and generate token arrive through the environment, matching
    // `run generate`. Passing the token as an argument would expose it in the
    // process table to every other user on the host.
    let ledger = |arguments: &[&str]| {
        let output = command(&data, &state)
            .args(arguments)
            .env("LOUISELM_RUN_ID", run_id)
            .env("LOUISELM_RUN_TOKEN", &token)
            .output()
            .expect("ledger command");
        assert!(output.status.success(), "{output:?}");
        serde_json::from_slice::<serde_json::Value>(&output.stdout).expect("ledger JSON")
    };

    let reserved = ledger(&[
        "run",
        "reserve",
        "--mutation-id",
        mutation_id,
        "--kind",
        "skill_generator",
        "--units",
        "3",
    ]);
    assert_eq!(reserved["state"], "reserved");
    assert_eq!(reserved["generated_work"]["reserved"], 3);
    assert_eq!(reserved["generated_work"]["consumed"], 0);
    assert_eq!(reserved["generated_work"]["ceiling"], 5);

    // Replaying the same reservation is idempotent rather than additive.
    let replayed = ledger(&[
        "run",
        "reserve",
        "--mutation-id",
        mutation_id,
        "--kind",
        "skill_generator",
        "--units",
        "3",
    ]);
    assert_eq!(replayed["state"], "pending");
    assert_eq!(replayed["generated_work"]["reserved"], 3);

    let confirmed = ledger(&[
        "run",
        "confirm",
        "--mutation-id",
        mutation_id,
        "--issue-id",
        "louiselm-generated-1",
    ]);
    assert_eq!(confirmed["state"], "confirmed");
    assert_eq!(confirmed["generated_work"]["consumed"], 1);
    assert_eq!(confirmed["generated_work"]["reserved"], 2);

    // Replaying one output does not consume a second unit.
    let reconfirmed = ledger(&[
        "run",
        "confirm",
        "--mutation-id",
        mutation_id,
        "--issue-id",
        "louiselm-generated-1",
    ]);
    assert_eq!(reconfirmed["generated_work"]["consumed"], 1);
    assert_eq!(reconfirmed["generated_work"]["reserved"], 2);

    let released = ledger(&["run", "release", "--mutation-id", mutation_id]);
    assert_eq!(released["state"], "released");
    assert_eq!(released["generated_work"]["consumed"], 1);
    assert_eq!(released["generated_work"]["reserved"], 0);

    // Releasing an unknown reservation is a no-op, not a failure.
    let repeated = ledger(&["run", "release", "--mutation-id", mutation_id]);
    assert_eq!(repeated["generated_work"]["reserved"], 0);
}

#[test]
fn a_cli_reservation_beyond_the_ceiling_reports_exhausted_and_parks() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let run_id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    let token = admitted_run(&data, &state, run_id, "2");
    let reserve = |mutation_id: &str, units: &str| {
        let output = command(&data, &state)
            .args([
                "run",
                "reserve",
                "--mutation-id",
                mutation_id,
                "--kind",
                "skill_generator",
                "--units",
                units,
            ])
            .env("LOUISELM_RUN_ID", run_id)
            .env("LOUISELM_RUN_TOKEN", &token)
            .output()
            .expect("reserve");
        assert!(output.status.success(), "{output:?}");
        serde_json::from_slice::<serde_json::Value>(&output.stdout).expect("reserve JSON")
    };

    // Three units against a ceiling of two never starts, and the refusal is a
    // Park rather than an error, so an operator can decide to raise or stop.
    let exhausted = reserve("11111111-2222-4333-8444-555555555555", "3");
    assert_eq!(exhausted["state"], "exhausted");
    assert_eq!(exhausted["generated_work"]["reserved"], 0);
    assert_eq!(exhausted["generated_work"]["consumed"], 0);

    // The Run is parked, so a subsequent reservation is refused too.
    let after_park = reserve("22222222-3333-4444-8555-666666666666", "1");
    assert_eq!(after_park["state"], "exhausted");
}

#[test]
fn cli_reservations_refuse_a_wrong_token_and_malformed_arguments() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let run_id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    let token = admitted_run(&data, &state, run_id, "5");
    let attempt = |arguments: &[&str], run_token: &str| {
        command(&data, &state)
            .args(arguments)
            .env("LOUISELM_RUN_ID", run_id)
            .env("LOUISELM_RUN_TOKEN", run_token)
            .output()
            .expect("reservation attempt")
    };
    let reserve_arguments = [
        "run",
        "reserve",
        "--mutation-id",
        "11111111-2222-4333-8444-555555555555",
        "--kind",
        "skill_generator",
        "--units",
        "1",
    ];

    let forged = attempt(&reserve_arguments, "an-entirely-wrong-token");
    assert!(!forged.status.success());
    let zero_units = attempt(
        &[
            "run",
            "reserve",
            "--mutation-id",
            "11111111-2222-4333-8444-555555555555",
            "--kind",
            "skill_generator",
            "--units",
            "0",
        ],
        &token,
    );
    assert!(!zero_units.status.success());
    let unknown_mutation = attempt(
        &[
            "run",
            "confirm",
            "--mutation-id",
            "not-a-uuid",
            "--issue-id",
            "x",
        ],
        &token,
    );
    assert!(!unknown_mutation.status.success());

    // None of the refusals touched the ledger.
    let survivor = attempt(&reserve_arguments, &token);
    assert!(survivor.status.success(), "{survivor:?}");
    let state_json: serde_json::Value =
        serde_json::from_slice(&survivor.stdout).expect("reserve JSON");
    assert_eq!(state_json["state"], "reserved");
    assert_eq!(state_json["generated_work"]["reserved"], 1);
    assert_eq!(state_json["generated_work"]["consumed"], 0);
}

#[test]
fn pairing_refuses_loopback_until_a_private_profile_is_configured() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let refused = command(
        &temporary.path().join("data"),
        &temporary.path().join("state"),
    )
    .arg("pair")
    .output()
    .expect("pair command");
    assert!(!refused.status.success());
    assert!(
        String::from_utf8(refused.stderr)
            .expect("stderr")
            .contains("configure-network")
    );

    let configured = command(
        &temporary.path().join("data"),
        &temporary.path().join("state"),
    )
    .args([
        "configure-network",
        "--profile",
        "lan",
        "--bind",
        "192.168.1.20:7391",
        "--url",
        "https://192.168.1.20:7391",
    ])
    .output()
    .expect("configure command");
    assert!(configured.status.success(), "{:?}", configured.stderr);

    let status = command(
        &temporary.path().join("data"),
        &temporary.path().join("state"),
    )
    .arg("status")
    .output()
    .expect("status command");
    assert!(status.status.success(), "{:?}", status.stderr);
    let status: serde_json::Value = serde_json::from_slice(&status.stdout).expect("status JSON");
    assert_eq!(status["network"]["profile"], "lan");
    assert_eq!(status["network"]["bind"], "192.168.1.20:7391");
    assert_eq!(
        status["network"]["receiver_url"],
        "https://192.168.1.20:7391"
    );
    assert_eq!(status["paired_device_count"], 0);
    assert_eq!(status["delivery"]["state"], "reachable");
    assert_eq!(status["delivery"]["warning"], serde_json::Value::Null);

    let output = command(
        &temporary.path().join("data"),
        &temporary.path().join("state"),
    )
    .arg("pair")
    .output()
    .expect("pair command");
    assert!(output.status.success(), "{:?}", output.stderr);
    let rendered = String::from_utf8(output.stdout).expect("terminal QR");
    assert!(!rendered.contains("receiver_url"));
    assert!(!rendered.contains("\"token\""));

    let lines = rendered.lines().collect::<Vec<_>>();
    let width = lines
        .iter()
        .map(|line| line.chars().count())
        .max()
        .expect("QR width");
    assert!(width <= lines.len() * 2 + 2);

    let svg_path = temporary.path().join("pairing.svg");
    let svg_output = command(
        &temporary.path().join("data"),
        &temporary.path().join("state"),
    )
    .args(["pair", "--svg", svg_path.to_str().expect("SVG path")])
    .output()
    .expect("SVG pair command");
    assert!(svg_output.status.success(), "{:?}", svg_output.stderr);
    assert_eq!(
        String::from_utf8(svg_output.stdout).expect("SVG command output"),
        format!("{}\n", svg_path.display())
    );

    let svg = fs::read_to_string(&svg_path).expect("pairing SVG");
    assert!(svg.contains("shape-rendering=\"crispEdges\""));
    assert!(svg.contains("fill=\"#fff\""));
    assert!(svg.contains("fill=\"#000\""));
    assert!(!svg.contains("receiver_url"));
    assert!(!svg.contains("\"token\""));

    #[cfg(unix)]
    assert_eq!(
        fs::metadata(&svg_path)
            .expect("SVG metadata")
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
}

#[test]
fn status_warns_when_paired_devices_only_have_a_loopback_receiver() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let registry =
        PairingRegistry::open(state.join("louiselm/capture/pairing")).expect("pairing registry");
    let offer = registry
        .issue(
            "https://192.0.2.1:7391",
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            1_000,
            5_000,
        )
        .expect("offer");
    registry
        .consume(&offer.token, "garden-phone", 2_000)
        .expect("paired device");

    let output = command(&data, &state)
        .arg("status")
        .output()
        .expect("status command");
    assert!(output.status.success(), "{:?}", output.stderr);
    let status: serde_json::Value = serde_json::from_slice(&output.stdout).expect("status JSON");
    assert_eq!(status["paired_device_count"], 1);
    assert_eq!(status["delivery"]["state"], "degraded");
    assert_eq!(
        status["delivery"]["warning"],
        "paired devices cannot reach the loopback-only receiver"
    );
    assert_eq!(
        status["devices"][0]["last_delivery_at_ms"],
        serde_json::Value::Null
    );
}

fn command(data: &std::path::Path, state: &std::path::Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_louiselm-capture"));
    command
        .env("LOUISELM_CAPTURE_DATA_DIR", data)
        .env("LOUISELM_CAPTURE_STATE_DIR", state)
        .env("LOUISELM_CAPTURE_CONFIG_DIR", state);
    command
}

#[cfg(unix)]
#[test]
fn legacy_project_recovery_cli_sends_the_explicit_desktop_request() {
    use std::{
        io::{BufRead, BufReader, Write},
        os::unix::net::UnixListener,
    };

    let temporary = socket_fixture::root().unwrap();
    let data = temporary.path().join("data");
    let state = temporary.path().join("state");
    let workflow = state.join("louiselm/workflow");
    fs::create_dir_all(&workflow).unwrap();
    let capability = "11111111-1111-4111-8111-111111111111";
    fs::write(workflow.join("operator-capability"), capability).unwrap();
    let listener = UnixListener::bind(workflow.join("phone-control-admin.sock")).unwrap();
    listener.set_nonblocking(true).unwrap();
    let server = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut stream = loop {
            match listener.accept() {
                Ok((stream, _)) => break stream,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    assert!(Instant::now() < deadline, "CLI never connected");
                    thread::sleep(Duration::from_millis(10));
                }
                Err(error) => panic!("admin listener: {error}"),
            }
        };
        let mut line = String::new();
        BufReader::new(&mut stream).read_line(&mut line).unwrap();
        let request: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(
            request,
            serde_json::json!({
                "v":1,"type":"recover_legacy_project","capability":capability,
                "device_id":"device","grant_id":"grant","grant_revision":7,
                "scope_digest":"digest","project_id":"project"
            })
        );
        stream.write_all(b"{\"v\":1,\"type\":\"legacy_project_recovered\",\"device_id\":\"device\",\"project_id\":\"project\"}\n").unwrap();
    });
    let output = command(&data, &state)
        .args([
            "phone-control",
            "recover-legacy-project",
            "--device-id",
            "device",
            "--grant-id",
            "grant",
            "--grant-revision",
            "7",
            "--scope-digest",
            "digest",
            "--project-id",
            "project",
            "--discard-damaged-confirmations",
        ])
        .output()
        .unwrap();
    server.join().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let response: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(response["type"], "legacy_project_recovered");
}

#[test]
fn metadata_and_interface_refusal_do_not_create_state() {
    let temporary = tempfile::tempdir().unwrap();
    let state = temporary.path().join("state");
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_louiselm-capture"))
        .args(["--require-interface=1", "metadata"])
        .env("XDG_STATE_HOME", &state)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let metadata: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(metadata["version"], env!("CARGO_PKG_VERSION"));
    assert_eq!(metadata["interfaces"]["capture"], 1);
    assert_eq!(metadata["interfaces"]["run"], 1);
    assert_eq!(metadata["interfaces"]["attention"], 3);
    assert_eq!(metadata["interfaces"]["receiver"], 2);
    let refused = std::process::Command::new(env!("CARGO_BIN_EXE_louiselm-capture"))
        .args(["--require-interface=999", "status"])
        .env("XDG_STATE_HOME", &state)
        .output()
        .unwrap();
    assert!(!refused.status.success());
    assert!(String::from_utf8_lossy(&refused.stderr).contains("incompatible capture interface"));
    assert!(
        !state.exists(),
        "metadata/refusal must have no storage effects"
    );
}

#[test]
fn list_isolates_damaged_records_and_reports_only_safe_diagnostics() {
    let root = tempfile::tempdir().unwrap();
    let data = root.path().join("data");
    let state = root.path().join("state");
    let audio = root.path().join("idea.wav");
    fs::write(&audio, b"speech").unwrap();
    let healthy = "11111111-1111-4111-8111-111111111111";
    let damaged = "22222222-2222-4222-8222-222222222222";
    for id in [healthy, damaged] {
        assert!(
            command(&data, &state)
                .args([
                    "ingest-local",
                    "--file",
                    audio.to_str().unwrap(),
                    "--id",
                    id,
                    "--recorded-at-ms",
                    "1000",
                    "--duration-ms",
                    "120",
                    "--mime",
                    "audio/wav"
                ])
                .output()
                .unwrap()
                .status
                .success()
        );
    }
    let captures = data.join("louiselm/captures");
    fs::write(
        captures.join(healthy).join("transcript.json"),
        serde_json::json!({
            "schema_version":1, "capture_id":healthy, "provider":"local", "model":"test",
            "created_at_ms":1100, "text":"one\n\ntwo"
        })
        .to_string(),
    )
    .unwrap();
    let check = |message: &str| {
        let output = command(&data, &state).arg("list").output().unwrap();
        assert!(output.status.success());
        assert_eq!(output.stderr.len(), 0);
        assert!(!String::from_utf8_lossy(&output.stdout).contains("private"));
        let rows: Vec<serde_json::Value> = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["record"]["id"], healthy);
        assert_eq!(rows[0]["transcript"]["text"], "one\n\ntwo");
        assert_eq!(rows[1]["record"]["id"], damaged);
        assert!(rows[1]["transcript"].is_null());
        let job = &rows[1]["state"]["transcription"];
        assert_eq!(job["status"], "failed");
        assert_eq!(job["last_error"], message);
        let status = command(&data, &state).arg("status").output().unwrap();
        assert!(status.status.success());
        let summary: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
        assert_eq!(summary["captures"], 2);
        assert_eq!(summary["transcription"]["failed"], 1);
    };
    let directory = captures.join(damaged);
    let path = directory.join("transcript.json");
    fs::write(&path, "{").unwrap();
    check("transcript is invalid");
    fs::write(
        &path,
        serde_json::json!({
            "schema_version":1, "capture_id":damaged, "provider":"local", "model":"test",
            "created_at_ms":1100, "text":"private", "unknown":true
        })
        .to_string(),
    )
    .unwrap();
    check("transcript is invalid");
    fs::write(&path, r#"{"schema_version":"private"}"#).unwrap();
    check("transcript is invalid");
    let retry = command(&data, &state)
        .args(["retry", damaged])
        .output()
        .unwrap();
    assert!(!retry.status.success());
    assert!(String::from_utf8_lossy(&retry.stderr).contains("transcript is invalid"));
    assert!(!String::from_utf8_lossy(&retry.stderr).contains("private"));
    fs::remove_file(&path).unwrap();
    fs::create_dir(&path).unwrap();
    check("transcript is unreadable");
    fs::write(directory.join("state.json"), "{").unwrap();
    check("capture metadata or audio is unavailable");
}
