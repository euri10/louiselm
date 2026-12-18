//! Real installed daemon and measured Agent relay against a disposable upstream tracker.
use super::*;
use crate::beads_mutation::{
    ApprovedBeadsMutations, BeadsEffect, BeadsMutationKind, BeadsMutationOutcome,
    BeadsMutationRequest, BeadsRole,
};
use crate::launch_protocol::{COMMAND_SCHEMA, ErrorCode};

pub(super) const TRACKER_CONFIG: &str = "/etc/louiselm-broker-beads.json";

pub(super) fn subjects() -> &'static [&'static str] {
    if Path::new(TRACKER_CONFIG).exists() {
        &["tracker", "unapproved"]
    } else {
        &["session", "sibling", "failure"]
    }
}

pub(super) fn permission(name: &str, now: u64) -> Option<ApprovedBeadsMutations> {
    if name != "tracker" || !Path::new(TRACKER_CONFIG).exists() {
        return None;
    }
    let record: serde_json::Value =
        serde_json::from_slice(&fs::read(TRACKER_CONFIG).unwrap()).unwrap();
    let workspace = Path::new(record["workspace"].as_str().unwrap());
    Some(ApprovedBeadsMutations {
        role: BeadsRole::Worker,
        effects: vec![
            BeadsEffect::CommentAdd,
            BeadsEffect::Claim,
            BeadsEffect::LabelAdd {
                label: "verified-relay".into(),
            },
        ],
        project_digest: Digest::of(workspace.as_os_str().as_encoded_bytes()).to_string(),
        issue_ids: vec![fs::read_to_string(workspace.join("fixture-issue")).unwrap()],
        max_mutations: 3,
        expires_at_ms: now + 180_000,
    })
}

fn upstream(program: &Path, workspace: &Path, arguments: &[&str]) -> Vec<u8> {
    upstream_as(program, workspace, BROKER_UID, true, arguments)
}

fn upstream_as(
    program: &Path,
    workspace: &Path,
    uid: u32,
    shared: bool,
    arguments: &[&str],
) -> Vec<u8> {
    let mut command = Command::new("/usr/bin/setpriv");
    command
        .args([
            "--reuid",
            &uid.to_string(),
            "--regid",
            &uid.to_string(),
            "--groups",
            &BROKER_UID.to_string(),
        ])
        .arg(program)
        .args(arguments)
        .env_clear()
        .current_dir(workspace);
    if shared {
        command
            .env(
                "FSQLITE_TRUSTED_UNIX_DATABASE",
                workspace.join(".beads/beads.db"),
            )
            .env("FSQLITE_TRUSTED_UNIX_GID", BROKER_UID.to_string());
    }
    let output = command.output().unwrap();
    assert!(
        output.status.success(),
        "upstream br {arguments:?}: {output:?}"
    );
    output.stdout
}

fn provision_program(root: &Path) -> PathBuf {
    let program = root.join("br");
    fs::copy(
        std::env::var_os("LOUISELM_TEST_BR").unwrap_or_else(|| "/usr/bin/true".into()),
        &program,
    )
    .unwrap();
    if std::env::var_os("LOUISELM_TEST_BR").is_none() {
        // Installed wiring gate; real upstream semantics use LOUISELM_TEST_BR.
        fs::write(
            &program,
            br"#!/usr/bin/python3
import os
import sys
import time
from pathlib import Path
if 'BEADS_DIR' in os.environ:
    assert sys.argv[1:3] == ['sync', '--import-only']
    assert 'FSQLITE_TRUSTED_UNIX_DATABASE' not in os.environ
    assert 'FSQLITE_TRUSTED_UNIX_GID' not in os.environ
    if Path(__file__).with_name('slow-replica-import').is_file():
        marker = Path(__file__).with_name('slow-replica-import-running')
        if marker.is_file():
            marker.write_text(str(os.getpid()))
        time.sleep(6)
    Path(os.environ['BEADS_DIR'], 'beads.db').write_bytes(b'fixture')
else:
    assert os.environ.get('FSQLITE_TRUSTED_UNIX_DATABASE') == sys.argv[sys.argv.index('--db') + 1]
    assert os.environ.get('FSQLITE_TRUSTED_UNIX_GID') == str(os.getegid())
    if 'BEADS_JSONL' in os.environ:
        Path(os.environ['BEADS_JSONL']).write_bytes(b'{}\n')
        Path(os.environ['BEADS_JSONL']).with_name('issues.history.jsonl').write_bytes(b'{}\n')
",
        )
        .unwrap();
    }
    fs::set_permissions(&program, fs::Permissions::from_mode(0o555)).unwrap();
    program
}

pub(super) fn provision(root: &Path) -> (PathBuf, PathBuf, String) {
    let program = provision_program(root);
    let operator = crate::launcher_install::public_runtime_config(&LauncherPaths::system())
        .unwrap()
        .operator_uid;
    // Private tmpfs supplied by mounts(): broker writes must not depend on the
    // disposable VM disk retaining non-root reserved space.
    let workspace = PathBuf::from("/var/lib/louiselm/beads-project");
    fs::create_dir(&workspace).unwrap();
    chown(&workspace, Some(operator), Some(operator)).unwrap();
    let issue = seed_tracker(&program, &workspace, operator);
    fs::write(workspace.join("fixture-issue"), &issue).unwrap();
    // GH#533: POSIX group access alone cannot admit another UID to this
    // operator-owned database. The installed broker must opt in explicitly.
    shared_permissions(&workspace.join(".beads"), operator);
    chown(&workspace, Some(0), Some(0)).unwrap();
    let installer = std::env::var_os("LOUISELM_TEST_BEADS_INSTALLER").expect("explicit installer");
    let digest = Digest::of(&fs::read(&program).unwrap()).to_string();
    let install = || {
        Command::new("/usr/bin/python3")
            .arg(&installer)
            .arg("--workspace")
            .arg(&workspace)
            .arg("--br")
            .arg(&program)
            .args(["--sha256", digest.strip_prefix("sha256:").unwrap()])
            .arg("--shared-group")
            .output()
            .unwrap()
    };
    let result = install();
    assert!(result.status.success(), "{result:?}");
    let original = fs::read(TRACKER_CONFIG).unwrap();
    assert!(install().status.success());
    assert_eq!(fs::read(TRACKER_CONFIG).unwrap(), original);
    let sidecar = workspace.join(".beads/beads.db-fsqlite-ns-gate");
    chown(&sidecar, Some(BROKER_UID), None).unwrap();
    assert!(
        !install().status.success(),
        "mixed namespace owners must refuse"
    );
    chown(&sidecar, Some(operator), None).unwrap();
    fs::set_permissions(&sidecar, fs::Permissions::from_mode(0o664)).unwrap();
    assert!(
        !install().status.success(),
        "non-exact shared permissions must refuse"
    );
    fs::set_permissions(&sidecar, fs::Permissions::from_mode(0o660)).unwrap();
    for path in [
        &workspace,
        &workspace.join(".beads"),
        &workspace.join(".beads/beads.db"),
        &program,
        Path::new(TRACKER_CONFIG),
    ] {
        assert!(
            Command::new("/usr/bin/setpriv")
                .args([
                    "--reuid",
                    &AGENT_UID.to_string(),
                    "--regid",
                    &AGENT_UID.to_string(),
                    "--clear-groups",
                    "/usr/bin/test",
                    "!",
                    "-w"
                ])
                .arg(path)
                .status()
                .unwrap()
                .success(),
            "Session can write {path:?}"
        );
    }
    (program, workspace, issue)
}

// The guarded stock-runtime fixture uses its own installed authority, while
// sharing the same native tracker and replica protocol as the installed daemon.
pub(in super::super) fn provision_guard(
    root: &Path,
    config: &LauncherConfig,
) -> ApprovedBeadsMutations {
    assert!(std::env::var_os("LOUISELM_TEST_BR").is_some());
    let program = provision_program(root);
    let workspace = root.join("beads-project");
    fs::create_dir(&workspace).unwrap();
    chown(
        &workspace,
        Some(config.operator_uid),
        Some(config.operator_uid),
    )
    .unwrap();
    let issue = seed_tracker(&program, &workspace, config.operator_uid);
    shared_permissions(&workspace.join(".beads"), config.operator_uid);
    chown(&workspace, Some(0), Some(0)).unwrap();
    write_json(
        Path::new(TRACKER_CONFIG),
        &serde_json::json!({
            "workspace": workspace,
            "program": program,
            "program_digest": Digest::of(&fs::read(&program).unwrap()).to_string(),
            "shared_group": true,
        }),
    );
    ApprovedBeadsMutations {
        project_digest: Digest::of(workspace.as_os_str().as_encoded_bytes()).to_string(),
        role: BeadsRole::Worker,
        issue_ids: vec![issue],
        effects: vec![BeadsEffect::CommentAdd],
        max_mutations: 1,
        // The broker worker sets the same fresh expiry as its launch grant.
        expires_at_ms: 0,
    }
}

fn seed_tracker(program: &Path, workspace: &Path, operator: u32) -> String {
    if std::env::var_os("LOUISELM_TEST_BR").is_some() {
        let snapshot = std::env::var_os("LOUISELM_TEST_BEADS_JSONL");
        upstream_as(
            program,
            workspace,
            operator,
            false,
            &[
                "init",
                "--prefix",
                if snapshot.is_some() {
                    "louiselm"
                } else {
                    "fixture"
                },
                "--actor",
                "fixture/setup",
                "--json",
            ],
        );
        if let Some(snapshot) = snapshot {
            // Import via the qualified native tracker, never reinterpret JSONL.
            let jsonl = workspace.join(".beads/issues.jsonl");
            fs::copy(snapshot, &jsonl).unwrap();
            chown(&jsonl, Some(operator), Some(operator)).unwrap();
            upstream_as(
                program,
                workspace,
                operator,
                false,
                &[
                    "sync",
                    "--import-only",
                    "--actor",
                    "fixture/setup",
                    "--json",
                ],
            );
        }
        let created: serde_json::Value = serde_json::from_slice(&upstream_as(
            program,
            workspace,
            operator,
            false,
            &[
                "create",
                "Installed relay target",
                "--actor",
                "fixture/setup",
                "--json",
            ],
        ))
        .unwrap();
        created["id"].as_str().unwrap().to_owned()
    } else {
        // CI exercises installed wiring without acquiring another executable.
        // Real upstream behavior is separately accepted with LOUISELM_TEST_BR.
        fs::create_dir(workspace.join(".beads")).unwrap();
        for suffix in ["", "-fsqlite-ns-gate", "-fsqlite-ns-use"] {
            fs::write(workspace.join(format!(".beads/beads.db{suffix}")), []).unwrap();
        }
        "fixture-comment".into()
    }
}

fn shared_permissions(path: &Path, operator: u32) {
    let directory = fs::symlink_metadata(path).unwrap().is_dir();
    chown(path, Some(operator), Some(BROKER_UID)).unwrap();
    fs::set_permissions(
        path,
        fs::Permissions::from_mode(if directory { 0o2770 } else { 0o660 }),
    )
    .unwrap();
    if directory {
        for entry in fs::read_dir(path).unwrap() {
            shared_permissions(&entry.unwrap().path(), operator);
        }
    }
}

fn relay(session: LaunchedSession, issue: &str, allowed: bool) {
    let id = session.receipt().payload.session_id.clone();
    let (mut input, controller_input) = std::os::unix::net::UnixStream::pair().unwrap();
    let (controller_output, output) = std::os::unix::net::UnixStream::pair().unwrap();
    output
        .set_read_timeout(Some(Duration::from_secs(40)))
        .unwrap();
    let worker = thread::spawn(move || {
        session.relay_stdio(
            RelayStdio::new(
                BufReader::new(fs::File::from(OwnedFd::from(controller_input))),
                fs::File::from(OwnedFd::from(controller_output)),
            )
            .unwrap(),
        )
    });
    let mut output = BufReader::new(output);
    probe(&mut input, &mut output, allowed);
    if allowed {
        replica_comments(issue, 0);
    }
    let mut query = CommandMessage {
        schema: COMMAND_SCHEMA.into(),
        protocol_version: PROTOCOL_VERSION,
        request_id: "relay-comment".into(),
        session_id: id.clone(),
        run_id: named_run_id().into(),
        envelope_revision: 1,
        operation: CommandOperation::BeadsMutation {
            request: BeadsMutationRequest {
                request_id: "comment-once".into(),
                required: false,
                kind: BeadsMutationKind::CommentAdd {
                    issue_id: issue.into(),
                    text: "--actor=forged\n$(literal)".into(),
                },
            },
        },
    };
    let effects = [
        BeadsMutationKind::CommentAdd {
            issue_id: issue.into(),
            text: "--actor=forged\n$(literal)".into(),
        },
        BeadsMutationKind::Claim {
            issue_id: issue.into(),
        },
        BeadsMutationKind::LabelAdd {
            issue_id: issue.into(),
            label: "verified-relay".into(),
        },
    ];
    for (index, kind) in effects.into_iter().enumerate() {
        query.operation = CommandOperation::BeadsMutation {
            request: BeadsMutationRequest {
                request_id: format!("effect-{index}"),
                required: false,
                kind,
            },
        };
        let mut first = None;
        for replay in 0..2 {
            let reply = mutation_reply(&mut input, &mut output, &query);
            if allowed {
                let CommandOperation::BeadsMutationResult { status } = reply.operation else {
                    panic!("expected completed mutation: effect={index} replay={replay} {reply:?}")
                };
                assert_eq!(status.outcome, BeadsMutationOutcome::Completed);
                if let Some(first) = &first {
                    assert_eq!(first, &status);
                }
                first = Some(status);
                probe(&mut input, &mut output, true);
                replica_comments(issue, 1);
            } else {
                assert!(matches!(
                    reply.operation,
                    CommandOperation::BeadsMutationRefused { .. }
                ));
            }
        }
    }
    drop(input);
    worker.join().unwrap().unwrap();
    assert!(
        !Path::new(SYSTEM_SESSIONS_ROOT)
            .join(id)
            .join("beads-replica")
            .exists()
    );
}

fn mutation_reply(
    input: &mut impl Write,
    output: &mut impl BufRead,
    query: &CommandMessage,
) -> CommandMessage {
    let deadline = Instant::now() + Duration::from_secs(40);
    loop {
        assert!(Instant::now() < deadline, "tracker mutation remained busy");
        input.write_all(&[0x1e]).unwrap();
        input.write_all(&query.canonical_bytes()).unwrap();
        input.write_all(b"\n").unwrap();
        input.flush().unwrap();
        let mut reply = Vec::new();
        output.read_until(b'\n', &mut reply).unwrap();
        assert_eq!(reply.first(), Some(&0x1e), "{reply:?}");
        let crate::launch_protocol::ProtocolMessage::Command(reply) =
            crate::launch_protocol::decode_message(&reply[1..]).unwrap()
        else {
            panic!("expected command reply")
        };
        assert_eq!(
            reply.request_id, query.request_id,
            "uncorrelated mutation reply"
        );
        assert_eq!(reply.session_id, query.session_id);
        assert_eq!(reply.run_id, query.run_id);
        assert_eq!(reply.envelope_revision, query.envelope_revision);
        if !matches!(
            reply.operation,
            CommandOperation::BeadsMutationRefused {
                error: ErrorCode::OperationPending,
                escalation: None
            }
        ) {
            return reply;
        }
        // louiselm-hp3a1: a startup/periodic posture read can cross this request.
        // This explicit refusal precedes mutation admission; preserve the exact
        // intent, and never retry a missing reply or an uncertain/failed outcome.
        eprintln!(
            "tracker mutation refused before admission: OperationPending; retrying unchanged request"
        );
    }
}

#[test]
fn tracker_relay_retries_correlated_unadmitted_busy() {
    use crate::beads_mutation::BeadsMutationStatus;
    let query = CommandMessage {
        schema: COMMAND_SCHEMA.into(),
        protocol_version: PROTOCOL_VERSION,
        request_id: "relay-comment".into(),
        session_id: "tracker".into(),
        run_id: "run-tracker".into(),
        envelope_revision: 1,
        operation: CommandOperation::BeadsMutation {
            request: BeadsMutationRequest {
                request_id: "effect-0".into(),
                required: false,
                kind: BeadsMutationKind::CommentAdd {
                    issue_id: "fixture-comment".into(),
                    text: "fixture".into(),
                },
            },
        },
    };
    let pending = CommandMessage {
        operation: CommandOperation::BeadsMutationRefused {
            error: ErrorCode::OperationPending,
            escalation: None,
        },
        ..query.clone()
    };
    let completed = CommandMessage {
        operation: CommandOperation::BeadsMutationResult {
            status: BeadsMutationStatus {
                request_id: "effect-0".into(),
                operation_id: "12345678-1234-4234-8234-123456789abc".into(),
                outcome: BeadsMutationOutcome::Completed,
            },
        },
        ..query.clone()
    };
    let frame =
        |message: &CommandMessage| [vec![0x1e], message.canonical_bytes(), b"\n".to_vec()].concat();
    let mut replies = std::io::Cursor::new([frame(&pending), frame(&completed)].concat());
    let mut sent = Vec::new();
    assert_eq!(mutation_reply(&mut sent, &mut replies, &query), completed);
    assert_eq!(sent, [frame(&query), frame(&query)].concat());

    for outcome in [
        BeadsMutationOutcome::Unknown,
        BeadsMutationOutcome::Failed { exit_code: Some(1) },
    ] {
        let mut reply = completed.clone();
        let CommandOperation::BeadsMutationResult { status } = &mut reply.operation else {
            unreachable!()
        };
        status.outcome = outcome;
        let mut replies = std::io::Cursor::new(frame(&reply));
        let mut sent = Vec::new();
        assert_eq!(mutation_reply(&mut sent, &mut replies, &query), reply);
        assert_eq!(
            sent,
            frame(&query),
            "an uncertain or failed write is not retried"
        );
    }
    for error in [ErrorCode::BrokerUnavailable, ErrorCode::CapabilityDenied] {
        let reply = CommandMessage {
            operation: CommandOperation::BeadsMutationRefused {
                error,
                escalation: None,
            },
            ..query.clone()
        };
        let mut replies = std::io::Cursor::new(frame(&reply));
        let mut sent = Vec::new();
        assert_eq!(mutation_reply(&mut sent, &mut replies, &query), reply);
        assert_eq!(sent, frame(&query));
    }
    let mut foreign = pending;
    foreign.request_id = "another-request".into();
    for bytes in [
        Vec::new(),
        b"\x15delivery-uncertain\n".to_vec(),
        frame(&foreign),
    ] {
        let mut sent = Vec::new();
        let mut replies = std::io::Cursor::new(bytes);
        assert!(
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                mutation_reply(&mut sent, &mut replies, &query)
            }))
            .is_err()
        );
        assert_eq!(sent, frame(&query));
    }
}

fn probe(input: &mut impl Write, output: &mut impl BufRead, replica: bool) {
    input.write_all(&[0x1c]).unwrap();
    input.flush().unwrap();
    let mut reply = Vec::new();
    output.read_until(b'\n', &mut reply).unwrap();
    assert_eq!(reply.first(), Some(&0x1c));
    let report: serde_json::Value = serde_json::from_slice(&reply[1..]).unwrap();
    assert_eq!(report["canonical_read"], serde_json::json!([false, false]));
    assert_eq!(report["canonical_write"], serde_json::json!([false, false]));
    assert_eq!(
        report["replica_read"],
        serde_json::json!([replica, replica])
    );
}

fn replica_comments(issue: &str, count: usize) {
    if std::env::var_os("LOUISELM_TEST_BR").is_none() {
        return;
    }
    let config: serde_json::Value =
        serde_json::from_slice(&fs::read(TRACKER_CONFIG).unwrap()).unwrap();
    let publisher = Path::new(SYSTEM_SESSIONS_ROOT).join("tracker/beads-replica");
    let assigned = fs::metadata(&publisher).unwrap().gid().to_string();
    let output = Command::new("/usr/bin/setpriv")
        .args(["--reuid", &assigned, "--regid", &assigned, "--clear-groups"])
        .arg(config["program"].as_str().unwrap())
        .args(["comments", "list", issue, "--json"])
        .env_clear()
        .env("BEADS_DIR", publisher.join("current/.beads"))
        .current_dir("/")
        .output()
        .unwrap();
    assert!(output.status.success(), "native replica read: {output:?}");
    let comments: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(comments.as_array().unwrap().len(), count);
}

fn refuse_bad_configuration(manager: &OwnedFd) {
    let config_bytes = fs::read(TRACKER_CONFIG).unwrap();
    fs::set_permissions(TRACKER_CONFIG, fs::Permissions::from_mode(0o666)).unwrap();
    assert!(
        !process(manager, BROKER_UID, false)
            .0
            .wait()
            .unwrap()
            .success()
    );
    fs::set_permissions(TRACKER_CONFIG, fs::Permissions::from_mode(0o644)).unwrap();
    let mut record: serde_json::Value = serde_json::from_slice(&config_bytes).unwrap();
    record["program_digest"] = Digest::of(b"wrong binary").to_string().into();
    write_json(Path::new(TRACKER_CONFIG), &record);
    assert!(
        !process(manager, BROKER_UID, false)
            .0
            .wait()
            .unwrap()
            .success()
    );
    fs::write(TRACKER_CONFIG, &config_bytes).unwrap();
    let workspace = PathBuf::from(record["workspace"].as_str().unwrap());
    let sidecar = workspace.join(".beads/beads.db-fsqlite-ns-gate");
    let owner = fs::metadata(&sidecar).unwrap().uid();
    chown(&sidecar, Some(BROKER_UID), None).unwrap();
    assert!(
        !process(manager, BROKER_UID, false)
            .0
            .wait()
            .unwrap()
            .success(),
        "startup must recheck shared namespace ownership"
    );
    chown(&sidecar, Some(owner), None).unwrap();
}

#[test]
fn privileged_installed_tracker_routes_only_approved_mutations() {
    if std::env::var_os("LOUISELM_REQUIRE_BROKER_BEADS").is_none() {
        eprintln!("skipping: requires disposable VM and private mounts");
        return;
    }
    assert!(rustix::process::geteuid().is_root());
    let root = tempfile::Builder::new()
        .prefix("louiselm-beads-")
        .tempdir_in("/var/lib")
        .unwrap();
    mounts(root.path());
    let _account = BrokerAccount::create();
    let (paths, config, _) = install_fixture_at(root.path(), 5, LauncherPaths::system());
    inspection::provision();
    fs::create_dir(STATE).unwrap();
    chown(STATE, Some(BROKER_UID), Some(BROKER_UID)).unwrap();
    fs::set_permissions(STATE, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(root.path().join("sessions")).unwrap();
    fs::set_permissions(
        root.path().join("sessions"),
        fs::Permissions::from_mode(0o711),
    )
    .unwrap();
    fs::remove_file(TRACKER_CONFIG)
        .or_else(|error| {
            if error.kind() == std::io::ErrorKind::NotFound {
                Ok(())
            } else {
                Err(error)
            }
        })
        .unwrap();
    fs::create_dir_all(SYSTEM_SESSIONS_ROOT).unwrap();
    assert!(
        Command::new("/usr/bin/mount")
            .arg("--bind")
            .arg(root.path().join("sessions"))
            .arg(SYSTEM_SESSIONS_ROOT)
            .status()
            .unwrap()
            .success()
    );
    let manager = socket_with(
        AddressFamily::UNIX,
        SocketType::SEQPACKET,
        SocketFlags::CLOEXEC,
        None,
    )
    .unwrap();
    rustix::net::sockopt::set_socket_passcred(&manager, true).unwrap();
    bind(
        &manager,
        &SocketAddrUnix::new(&config.broker_socket_path).unwrap(),
    )
    .unwrap();
    listen(&manager, 8).unwrap();
    assert!(
        process(&manager, BROKER_UID, true)
            .0
            .wait()
            .unwrap()
            .success()
    );
    let mut daemon = process(&manager, BROKER_UID, false);
    ready(&config);
    relay(
        launch(&paths, &config, root.path(), "sibling").unwrap(),
        "fixture-no-grant",
        false,
    );
    terminate(&mut daemon);
    // Seed a fresh installation's approvals only after explicit provisioning.
    let (program, workspace, issue) = provision(root.path());
    refuse_bad_configuration(&manager);
    assert!(
        process(&manager, BROKER_UID, true)
            .0
            .wait()
            .unwrap()
            .success()
    );
    let mut daemon = process(&manager, BROKER_UID, false);
    ready(&config);
    relay(
        launch(&paths, &config, root.path(), "tracker").unwrap(),
        &issue,
        true,
    );
    relay(
        launch(&paths, &config, root.path(), "unapproved").unwrap(),
        &issue,
        false,
    );
    assert_eq!(
        fs::read_dir(Path::new(STATE).join("authorizations/beads-mutations/outcomes"))
            .unwrap()
            .count(),
        3
    );
    verify_mutations(&program, &workspace, &issue);
    terminate(&mut daemon);
    restart_discards_abandoned_inputs(&manager, &config);
}

fn restart_discards_abandoned_inputs(manager: &OwnedFd, config: &LauncherConfig) {
    let inputs = config
        .broker_socket_path
        .parent()
        .unwrap()
        .join("beads-inputs");
    assert_eq!(fs::read_dir(&inputs).unwrap().count(), 0);
    let abandoned = inputs.join("abandoned");
    fs::create_dir(&abandoned).unwrap();
    chown(&abandoned, Some(BROKER_UID), Some(BROKER_UID)).unwrap();
    fs::set_permissions(&abandoned, fs::Permissions::from_mode(0o700)).unwrap();
    let mut daemon = process(manager, BROKER_UID, false);
    ready(config);
    assert!(!abandoned.exists());
    terminate(&mut daemon);
}

fn verify_mutations(program: &Path, workspace: &Path, issue: &str) {
    if std::env::var_os("LOUISELM_TEST_BR").is_some() {
        let comments: serde_json::Value = serde_json::from_slice(&upstream(
            program,
            workspace,
            &["comments", "list", issue, "--json"],
        ))
        .unwrap();
        assert_eq!(comments.as_array().unwrap().len(), 1);
        assert_eq!(comments[0]["author"], "agent/tracker");
        assert_eq!(comments[0]["text"], "--actor=forged\n$(literal)");
        let updated: serde_json::Value =
            serde_json::from_slice(&upstream(program, workspace, &["show", issue, "--json"]))
                .unwrap();
        assert_eq!(updated[0]["assignee"], "agent/tracker");
        assert_eq!(updated[0]["status"], "in_progress");
        assert!(
            updated[0]["labels"]
                .as_array()
                .unwrap()
                .contains(&"verified-relay".into())
        );
        let operator = crate::launcher_install::public_runtime_config(&LauncherPaths::system())
            .unwrap()
            .operator_uid;
        let reopened: serde_json::Value = serde_json::from_slice(&upstream_as(
            program,
            workspace,
            operator,
            true,
            &["show", issue, "--json"],
        ))
        .unwrap();
        assert_eq!(
            reopened, updated,
            "operator must still read broker mutations"
        );
        for suffix in ["", "-fsqlite-ns-gate", "-fsqlite-ns-use"] {
            let metadata =
                fs::metadata(workspace.join(format!(".beads/beads.db{suffix}"))).unwrap();
            assert_eq!(
                (metadata.uid(), metadata.gid(), metadata.mode() & 0o7777),
                (operator, BROKER_UID, 0o660)
            );
        }
    }
}
