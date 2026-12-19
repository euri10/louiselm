//! Real dedicated broker, installed software signer and measured supervisor in the VM.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Disposable privileged fixtures assert setup and exact observable outcomes."
)]

use super::*;
use crate::{
    broker::{ApprovedCommands, GrantRequest, InstalledBroker},
    install::{InstalledState, STATE_SCHEMA},
    launch::{PROTOCOL_VERSION, REQUEST_SCHEMA},
    launch_protocol::{
        CommandMessage, CommandOperation, CommandOutcome, TOOL_EXECUTION_SCHEMA,
        ToolExecutionRequest,
    },
    launch_supervisor::{InstalledLaunchSigner, LaunchSupervisor},
    launcher_install::{IdentityPool, InstallRequest, SystemCommandRunner},
    registry::Registry,
    release::Component,
};
use std::{
    io::{BufRead, BufReader, Write},
    os::{fd::OwnedFd, unix::fs::symlink},
    process::{Child, Command, Stdio},
    time::{SystemTime, UNIX_EPOCH},
};

const BROKER_UID: u32 = 4_019_000;
const AGENT_UID: u32 = 4_020_000;
const COMMAND: &str = "printf authorized > effect; printf done";
const WORKER: &str = "launch_supervisor::system::installed_tests::installed_broker_worker";
const ACCOUNT: &str = "louiselm-broker-gate";

#[path = "installed_failed_launch_delivery_tests.rs"]
mod failed_launch_delivery;
#[path = "installed_failure_tests.rs"]
mod failures;

#[path = "installed_consumed_recovery_tests.rs"]
mod consumed_recovery;

#[path = "installed_recovery_tests.rs"]
mod recovery;

#[path = "installed_cold_resume_tests.rs"]
mod cold_resume;

#[path = "installed_verification_tests.rs"]
mod verification;

#[path = "installed_certification_tests.rs"]
mod certification;

#[path = "installed_socket_tests.rs"]
mod socket_activation;

#[path = "installed_daemon_tests.rs"]
mod daemon;

#[path = "installed_receipt_history_tests.rs"]
mod receipt_history;

#[path = "installed_workspace_tests.rs"]
pub(super) mod workspace;

#[path = "installed_codex_chain_tests.rs"]
mod codex_chain;

#[path = "installed_provider_credentials_tests.rs"]
mod provider_credentials;

#[path = "installed_skill_masks_tests.rs"]
mod skill_masks;

#[path = "installed_guard_tests.rs"]
mod guard;

#[path = "installed_guard_cleanup.rs"]
mod guard_cleanup;

#[path = "installed_launcher_cleanup.rs"]
mod launcher_cleanup;

struct BrokerAccount;

impl BrokerAccount {
    fn create() -> Self {
        assert!(
            Command::new("/usr/bin/getent")
                .args(["passwd", &BROKER_UID.to_string()])
                .output()
                .unwrap()
                .stdout
                .is_empty(),
            "fixture UID must be unused"
        );
        assert!(
            Command::new("/usr/sbin/groupadd")
                .args(["--gid", &BROKER_UID.to_string(), ACCOUNT])
                .status()
                .unwrap()
                .success()
        );
        assert!(
            Command::new("/usr/sbin/useradd")
                .args([
                    "--no-create-home",
                    "--no-log-init",
                    "--uid",
                    &BROKER_UID.to_string(),
                    "--gid",
                    &BROKER_UID.to_string(),
                    "--home-dir",
                    "/nonexistent",
                    "--shell",
                    "/usr/sbin/nologin",
                    ACCOUNT
                ])
                .status()
                .unwrap()
                .success()
        );
        Self
    }

    fn cleanup() -> Result<(), String> {
        let status = Command::new("/usr/sbin/userdel")
            .arg(ACCOUNT)
            .status()
            .map_err(|error| format!("userdel failed: {error}"))?;
        if !status.success() {
            return Err(format!("userdel failed: {status}"));
        }
        let status = Command::new("/usr/bin/getent")
            .args(["group", ACCOUNT])
            .status()
            .map_err(|error| format!("group lookup failed: {error}"))?;
        if status.success() {
            let status = Command::new("/usr/sbin/groupdel")
                .arg(ACCOUNT)
                .status()
                .map_err(|error| format!("groupdel failed: {error}"))?;
            if !status.success() {
                return Err(format!("groupdel failed: {status}"));
            }
        } else if status.code() != Some(2) {
            return Err(format!("group lookup failed: {status}"));
        }
        Ok(())
    }
}

impl Drop for BrokerAccount {
    fn drop(&mut self) {
        if let Err(error) = Self::cleanup() {
            if std::thread::panicking() {
                eprintln!("fixture account cleanup failed: {error}");
            } else {
                panic!("fixture account cleanup failed: {error}");
            }
        }
    }
}

struct BrokerChild(Child);
impl Drop for BrokerChild {
    fn drop(&mut self) {
        // Test teardown owns the child even when an assertion unwinds.
        if self.0.try_wait().unwrap().is_none() {
            self.0.kill().unwrap();
        }
        self.0.wait().unwrap();
    }
}

fn paths(root: &Path) -> LauncherPaths {
    LauncherPaths {
        release_prefix: root.join("release"),
        state_root: root.join("release/launcher"),
        sudoers: root.join("sudoers"),
        subuid: root.join("subuid"),
        subgid: root.join("subgid"),
        passwd: PathBuf::from("/etc/passwd"),
        group: PathBuf::from("/etc/group"),
        nsswitch: PathBuf::from("/etc/nsswitch.conf"),
        ssh_keygen: PathBuf::from("/usr/bin/ssh-keygen"),
        getent: PathBuf::from("/usr/bin/getent"),
        visudo: PathBuf::from("/usr/sbin/visudo"),
        bwrap: PathBuf::from("/usr/bin/bwrap"),
        broker_socket: root.join("rendezvous/control.sock"),
        systemd_units: root.join("systemd"),
    }
}

fn request() -> LaunchRequest {
    request_for(None, crate::registry::NetworkPolicy::Denied)
}

fn request_for(codex: Option<&Path>, network: crate::registry::NetworkPolicy) -> LaunchRequest {
    let manifest = workspace::fixture_manifest_for(codex, network);
    LaunchRequest {
        schema: REQUEST_SCHEMA.into(),
        protocol_version: PROTOCOL_VERSION,
        request_id: "launch".into(),
        authorization_id: "approval".into(),
        session_id: "session".into(),
        run_id: "run".into(),
        agent_id: "agent".into(),
        envelope_id: "envelope".into(),
        envelope_revision: 1,
        skills: manifest.skills.clone(),
        session_input_manifest_id: manifest.digest().to_string(),
    }
}

fn fixture_expiry(root: &Path, now_ms: u64) -> u64 {
    now_ms
        + if root.join("cold-resume").exists() || root.join("brokered").exists() {
            120_000
        } else {
            30_000
        }
}

fn fixture_run_envelope(
    grant: &GrantRequest,
    verification_plan_digest: String,
    now_ms: u64,
) -> crate::broker::run_envelope::RunEnvelope {
    crate::broker::run_envelope::RunEnvelope {
        schema: "louiselm.broker.run-envelope/2".into(),
        run_id: grant.request.run_id.clone(),
        envelope_id: grant.request.envelope_id.clone(),
        envelope_revision: grant.request.envelope_revision,
        controller_uid: grant.controller_uid,
        bead_scope: grant.beads_mutations.clone(),
        provider_requests: grant.provider_requests.clone(),
        commands: grant.commands.clone(),
        skill_requests: grant.skill_requests.clone(),
        verification_plan_digest,
        max_sessions: 2,
        expires_at_ms: now_ms + 120_000,
    }
}

fn write_json(path: &Path, value: &impl serde::Serialize) {
    fs::write(path, serde_json::to_vec(value).unwrap()).unwrap();
}

fn registry_record(path: &Path, entries: &serde_json::Value) {
    write_json(
        path,
        &serde_json::json!({"schema":crate::registry::REGISTRY_SCHEMA,"entries":entries}),
    );
}

fn install_fixture(root: &Path) -> (LauncherPaths, LauncherConfig, PathBuf) {
    install_fixture_with_slots(root, 1)
}

fn install_fixture_with_slots(root: &Path, slots: u32) -> (LauncherPaths, LauncherConfig, PathBuf) {
    install_fixture_at(root, slots, paths(root))
}

#[expect(
    clippy::too_many_lines,
    reason = "One fixture installs measured binaries, root authority and a dedicated broker without modifying host or system installation."
)]
fn install_fixture_at(
    root: &Path,
    slots: u32,
    fixture_paths: LauncherPaths,
) -> (LauncherPaths, LauncherConfig, PathBuf) {
    fs::set_permissions(root, fs::Permissions::from_mode(0o711)).unwrap();
    let binaries = std::env::current_exe()
        .unwrap()
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf();
    let runtime = root.join("runtime");
    fs::create_dir(&runtime).unwrap();
    let agent = runtime.join("agent");
    fs::copy(binaries.join("louiselm-tool-test-agent"), &agent).unwrap();
    fs::set_permissions(&agent, fs::Permissions::from_mode(0o555)).unwrap();
    let mut manifest = super::tool_integration_tests::manifest(&agent);
    manifest.policy.digest = crate::policy::Policy::embedded().digest().to_string();
    for name in [
        "louiselm-skills",
        "louiselm-launch",
        "louiselm-tool-test-helper",
        "louiselm-control",
    ] {
        let executable = binaries.join(name);
        manifest.components.push(Component {
            name: name.into(),
            path: format!("bin/{name}"),
            sha256: Digest::of(&fs::read(&executable).unwrap()).hex().into(),
            size: fs::metadata(executable).unwrap().len(),
            executable: true,
        });
    }
    manifest.release_id = manifest.digest().to_string();
    let release = fixture_paths
        .release_prefix
        .join("releases")
        .join(&manifest.release_id);
    fs::create_dir_all(release.join("bin")).unwrap();
    for component in &manifest.components {
        fs::copy(
            binaries.join(&component.name),
            release.join(&component.path),
        )
        .unwrap();
        fs::set_permissions(
            release.join(&component.path),
            fs::Permissions::from_mode(0o555),
        )
        .unwrap();
    }
    write_json(&release.join("manifest.json"), &manifest);
    symlink(
        Path::new("releases").join(&manifest.release_id),
        fixture_paths.release_prefix.join("current"),
    )
    .unwrap();
    write_json(
        &fixture_paths.release_prefix.join("state.json"),
        &InstalledState {
            schema: STATE_SCHEMA.into(),
            release_id: manifest.release_id.clone(),
            built_at_ms: 1,
            installed_at_ms: 2,
            source_commit: "fixture".into(),
            policy_version: "fixture".into(),
        },
    );
    for file in [&fixture_paths.subuid, &fixture_paths.subgid] {
        fs::write(file, b"").unwrap();
    }
    let operator = if fs::read_to_string("/etc/passwd")
        .unwrap()
        .lines()
        .any(|line| line.starts_with("vm:"))
    {
        "vm"
    } else {
        "runner"
    };
    let installed = crate::launcher_install::install(
        &fixture_paths,
        &SystemCommandRunner,
        &InstallRequest {
            operator: operator.into(),
            broker_uid: BROKER_UID,
            broker_gid: BROKER_UID,
            pool: IdentityPool {
                uid_start: AGENT_UID,
                gid_start: std::env::var("LOUISELM_TEST_AGENT_GID_START")
                    .map_or(AGENT_UID, |value| value.parse().unwrap()),
                slots,
            },
        },
        3,
    )
    .unwrap();
    assert!(installed.failures.is_empty(), "{:?}", installed.failures);
    let config = crate::launcher_install::runtime_config(&fixture_paths).unwrap();
    for directory in [
        root.join("state"),
        fixture_paths.broker_socket.parent().unwrap().to_owned(),
    ] {
        fs::create_dir_all(&directory).unwrap();
        chown(&directory, Some(BROKER_UID), Some(BROKER_UID)).unwrap();
        fs::set_permissions(&directory, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let registry = root.join("registry");
    fs::create_dir(&registry).unwrap();
    registry_record(
        &registry.join("agents.json"),
        &serde_json::json!([{
            "id":"agent","provider":"fixture","runtime_id":"runtime","arguments":[],"environment":{},
            "tool_integration":super::super::tool_integration::CONTRACT
        }]),
    );
    registry_record(
        &registry.join("runtimes.json"),
        &serde_json::json!([{
            "id":"runtime","root":runtime,"executable":"agent","executable_sha256":manifest.components[0].sha256,
            "adapters":[],"version":"fixture","origin":"fixture"
        }]),
    );
    registry_record(
        &registry.join("envelopes.json"),
        &serde_json::json!([{
            "id":"envelope","network":"denied","description":"exact fixture command"
        }]),
    );
    workspace::stage_fixture(&config);
    (fixture_paths, config, registry)
}

#[expect(
    clippy::too_many_lines,
    reason = "One installed broker worker preserves the ordered launch and lifecycle protocol across fixture variants."
)]
#[test]
fn installed_broker_worker() {
    let Some(root) = std::env::var_os("LOUISELM_BROKER_FIXTURE") else {
        return;
    };
    let root = PathBuf::from(root);
    let broker = Arc::new(InstalledBroker::bind(&paths(&root), &root.join("state")).unwrap());
    if root.join("review-operation").exists() {
        let operator = crate::launcher_install::public_runtime_config(&paths(&root))
            .unwrap()
            .operator_uid;
        let id = fs::read_to_string(root.join("review-operation")).unwrap();
        assert_eq!(
            broker.inspect("session").unwrap().unwrap().state,
            crate::launch_receipt::SessionState::Terminal
        );
        assert!(matches!(
            broker.skill_profile(AGENT_UID, &id),
            Err(crate::broker::BrokerError::ControllerMismatch)
        ));
        let crate::skill_request::PendingProfile { status, profile } =
            broker.skill_profile(operator, &id).unwrap();
        assert_eq!(status.session_id, "session");
        assert_eq!(status.run_id, "run");
        assert_eq!(
            status.outcome,
            crate::skill_request::SkillRequestOutcome::Pending
        );
        assert_eq!(profile, fixture_profile());
        broker
            .skill_request_control(
                operator,
                &id,
                Some(crate::skill_request::SkillRequestOutcome::Rejected),
            )
            .unwrap();
        assert!(
            !root
                .join("state/authorizations/skill-requests/profiles")
                .join(&id)
                .exists()
        );
        println!("PROFILE_REVIEWED_AFTER_RESTART");
        return;
    }
    if root.join("saved-delivery").exists() {
        failed_launch_delivery::broker_worker(&root, &broker);
        return;
    }
    if root.join("credential-custody").exists() {
        let handle = broker.provider_credential("acme").unwrap();
        assert_eq!(handle.provider(), "acme");
        println!(
            "PROVIDER_HANDLE {}",
            serde_json::to_string(&handle).unwrap()
        );
    }
    assert!(fs::read(paths(&root).state_root.join("config.json")).is_err());
    assert!(fs::read_dir(paths(&root).state_root.join("private")).is_err());
    let now = u64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis(),
    )
    .unwrap();
    let config = crate::launcher_install::public_runtime_config(&paths(&root)).unwrap();
    let grant = GrantRequest {
        role: crate::launch_protocol::LaunchRole::Agent,
        conformance: crate::launch_protocol::ConformanceAuthorization::default(),
        dependencies: None,
        skill_requests: (!root.join("skills-off").exists()).then(|| {
            crate::skill_request::ApprovedSkillRequests {
                agents: vec!["agent".into()],
                allow_run: false,
                allow_supply: true,
                expires_at_ms: fixture_expiry(&root, now),
            }
        }),
        beads_mutations: root.join("native-beads.json").is_file().then(|| {
            let mut permission: crate::beads_mutation::ApprovedBeadsMutations =
                serde_json::from_slice(&fs::read(root.join("native-beads.json")).unwrap()).unwrap();
            permission.expires_at_ms = fixture_expiry(&root, now);
            permission
        }),
        provider_requests: root.join("brokered").exists().then(|| {
            let mut approval = guard::approval(now);
            if root.join("stock-codex").exists() {
                approval.models = vec!["gpt-5.6-luna".into(), "gpt-6-astra".into()];
                approval.max_effort = crate::provider_request::ReasoningEffort::High;
            }
            if let Ok(port) = fs::read_to_string(root.join("guard-provider-port")) {
                approval.upstream = format!("https://api.openai.com:{}/v1/responses", port.trim());
                approval.addresses = vec!["127.0.0.1".parse().unwrap()];
                approval.max_run_requests = 2;
            }
            if let Ok(address) = fs::read_to_string(root.join("guard-provider-live-ip")) {
                approval.addresses = vec![address.trim().parse().unwrap()];
                approval.max_run_requests = 2;
            }
            approval
        }),
        require_cold_recovery: true,
        request: if root.join("skills-off").exists() {
            skill_masks::request(&root)
        } else {
            request_for(
                codex_chain::runtime_directory(&root).as_deref(),
                Registry::open(&root.join("registry"))
                    .unwrap()
                    .envelope("envelope")
                    .unwrap()
                    .network,
            )
        },
        controller_uid: config.operator_uid,
        expires_at_ms: fixture_expiry(&root, now),
        broker_loss_grace_ms: 500,
        commands: Some(ApprovedCommands {
            command_digest: Digest::of(skill_masks::command(&root).as_bytes()).to_string(),
            timeout_ms: 5000,
            uses: if root.join("uncapped-commands").exists() {
                None
            } else {
                Some(3)
            },
            allow_delegation: true,
            expires_at_ms: now + 60_000,
        }),
    };
    let run = fixture_run_envelope(&grant, Digest::of(b"fixture-plan").to_string(), now);
    let approval = broker.authorize_run(&run).unwrap();
    for field in ["agents", "allow_run", "expires_at_ms"] {
        let mut widened = grant.clone();
        let mut permission = crate::skill_request::ApprovedSkillRequests {
            agents: vec!["agent".into()],
            allow_run: false,
            allow_supply: true,
            expires_at_ms: grant.expires_at_ms,
        };
        match field {
            "agents" => permission.agents = vec!["other".into()],
            "allow_run" => permission.allow_run = true,
            _ => permission.expires_at_ms += 1,
        }
        widened.skill_requests = Some(permission);
        assert!(matches!(
            broker.authorize_child(&widened, &approval.envelope_digest),
            Err(crate::broker::BrokerError::InvalidGrant)
        ));
    }
    if root.join("skills-off").exists() {
        assert!(run.skill_requests.is_none());
    }
    if root.join("skills-off").exists() && !root.join("brokered").exists() {
        assert!(run.bead_scope.is_none());
        assert!(run.provider_requests.is_none());
        let mut widened = grant.clone();
        widened.provider_requests = Some(guard::approval(now));
        assert!(matches!(
            broker.authorize_child(&widened, &approval.envelope_digest),
            Err(crate::broker::BrokerError::InvalidGrant)
        ));
        widened = grant.clone();
        widened.beads_mutations = Some(crate::beads_mutation::ApprovedBeadsMutations {
            project_digest: Digest::of(b"denied project").to_string(),
            role: crate::beads_mutation::BeadsRole::Worker,
            issue_ids: vec!["denied-issue".into()],
            effects: vec![crate::beads_mutation::BeadsEffect::CommentAdd],
            max_mutations: 1,
            expires_at_ms: grant.expires_at_ms,
        });
        assert!(matches!(
            broker.authorize_child(&widened, &approval.envelope_digest),
            Err(crate::broker::BrokerError::InvalidGrant)
        ));
        println!("UNUSED_RUN_FAMILIES_DENIED");
    }
    broker.authorize(&grant).unwrap();
    println!("BROKER_READY");
    let launched = broker.serve_launch();
    if std::env::var_os("LOUISELM_BROKER_FAULT").is_some() {
        assert!(
            launched.is_err(),
            "fault must not return a launched Session"
        );
        let inspection = broker.inspect("session").unwrap().unwrap();
        let terminal_refusal = std::env::var("LOUISELM_BROKER_FAULT").unwrap() == "refuse";
        assert_eq!(
            inspection.state,
            if terminal_refusal {
                crate::launch_receipt::SessionState::Terminal
            } else {
                crate::launch_receipt::SessionState::Starting
            }
        );
        assert!(inspection.start_evidence.is_none());
        if terminal_refusal {
            assert!(matches!(
                launched,
                Err(crate::broker::BrokerError::LaunchFailed)
            ));
            assert_eq!(
                inspection.last_failure.unwrap().code,
                crate::launch_protocol::ErrorCode::LaunchFailed
            );
        }
        println!("BROKER_REJECTED");
        return;
    }
    let mut session = launched.unwrap();
    if root.join("brokered").exists() {
        assert!(!broker.step(&mut session).unwrap());
        println!("BROKER_GUARD_ACKED");
    }
    let inspection = broker.inspect_active(&session).unwrap();
    assert_eq!(inspection.broker_head.unwrap().sequence, 1);
    assert!(inspection.launch_evidence.is_some());
    if root.join("skills-off").exists() {
        let evidence = inspection.launch_evidence.as_ref().unwrap();
        assert_eq!(evidence.skills, skill_masks::request(&root).skills);
        assert!(evidence.skills.generation_digest().is_none());
        println!("SKILLS_OFF_SIGNED");
    }
    assert_eq!(
        inspection.launch,
        crate::broker::LaunchObservation::Acknowledged { channel_open: true }
    );
    let proof = inspection.start_evidence.unwrap();
    assert_eq!(proof.assigned_uid, AGENT_UID);
    println!("BROKER_RUNNING {}", proof.agent_pid);
    let live_provider = root.join("guard-provider-live-ip").exists();
    if root.join("guard-provider-port").exists() || live_provider {
        if !live_provider {
            let root_certificate = ureq::tls::Certificate::from_pem(
                &fs::read(root.join("guard-provider-root.pem")).unwrap(),
            )
            .unwrap();
            session.set_provider_test_root(root_certificate);
        }
        println!(
            "BROKER_PROVIDER_ADDR {}",
            session.provider_address_for_test().unwrap()
        );
        let mut deadline = live_provider.then(|| Instant::now() + Duration::from_secs(90));
        let mut parked = false;
        while !root.join("guard-provider-done").exists() {
            // ACP setup is bounded by its controller. Start the offline request
            // budget only when that controller is ready to send its first prompt.
            if deadline.is_none() && root.join("guard-provider-ready").exists() {
                deadline = Some(Instant::now() + Duration::from_secs(20));
            }
            if let Some(deadline) = deadline {
                assert!(Instant::now() < deadline, "Provider fixture timed out");
            }
            broker.drive_provider(&mut session).unwrap();
            if session.provider_handoff_pending_for_test() {
                assert!(!broker.step(&mut session).unwrap());
            } else {
                thread::sleep(Duration::from_millis(10));
            }
            if root.join("guard-warm-request").exists() && !parked {
                guard::warm_resume(&broker, &mut session, config.operator_uid);
                parked = true;
            }
            if live_provider && broker.settle_provider_hold(&mut session).unwrap().is_some() {
                parked = true;
                println!("BROKER_PARKED");
            }
        }
        // Live refusal-only runs never exhaust the Run, so the operator parks.
        if root.join("guard-warm-resume").exists() {
            guard::finish_warm_resume(&broker, &mut session, config.operator_uid);
        } else {
            guard::park_and_dispose(&broker, &mut session, config.operator_uid, parked);
        }
        return;
    }
    if root.join("guard-close-no-ack").exists() {
        println!("BROKER_GUARD_HELD");
        thread::sleep(Duration::from_secs(8));
        assert_eq!(
            broker.inspect("session").unwrap().unwrap().state,
            crate::launch_receipt::SessionState::Running
        );
        println!("BROKER_NO_TERMINAL");
        return;
    }
    if root.join("guard-park").exists() {
        guard::park_and_dispose(&broker, &mut session, config.operator_uid, false);
        return;
    }
    if root.join("key-revocation").exists() {
        while broker.step(&mut session).is_ok() {}
        assert!(broker.key_revocation("session").unwrap().is_some());
        assert!(
            matches!(broker.inspect("session"), Err(crate::broker::BrokerError::Policy(error)) if error.code == crate::launch_protocol::ErrorCode::SigningKeyRevoked)
        );
        println!("BROKER_REVOKED");
        return;
    }
    if !root.join("brokered").exists() {
        recovery::controller_registers(&broker, &mut session, config.operator_uid, &grant.request);
    }
    while !broker.step(&mut session).unwrap() {}
    assert_eq!(
        broker.inspect("session").unwrap().unwrap().state,
        crate::launch_receipt::SessionState::Terminal
    );
    println!("BROKER_TERMINAL");
    if root.join("cold-resume").exists() {
        cold_resume::broker_reconstruct(&broker, config.operator_uid, &root);
    }
}

fn broker_process(root: &Path, fault: Option<&str>) -> (BrokerChild, mpsc::Receiver<String>) {
    let mut command = Command::new("/usr/bin/setpriv");
    command
        .args([
            "--reuid",
            &BROKER_UID.to_string(),
            "--regid",
            &BROKER_UID.to_string(),
            "--clear-groups",
        ])
        .arg(std::env::current_exe().unwrap())
        // Keep libtest's human label out of the line-framed worker protocol.
        .args([
            WORKER,
            "--exact",
            "--nocapture",
            "--test-threads=1",
            "--format=terse",
        ])
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("LOUISELM_BROKER_FIXTURE", root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit());
    if let Some(fault) = fault {
        command.env("LOUISELM_BROKER_FAULT", fault);
    }
    let mut child = command.spawn().unwrap();
    let output = child.stdout.take().unwrap();
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        for line in BufReader::new(output).lines() {
            if tx.send(line.unwrap()).is_err() {
                break;
            }
        }
    });
    (BrokerChild(child), rx)
}

fn marker(lines: &mpsc::Receiver<String>, prefix: &str) -> String {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        let line = lines
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .unwrap_or_else(|error| panic!("waiting for {prefix:?}: {error}"));
        if line.starts_with(prefix) {
            return line;
        }
        assert!(!line.contains(prefix), "unframed marker: {line}");
    }
}

#[test]
fn privileged_installed_broker_launch_and_effects() {
    installed_broker_effects(false, None, None, false);
    installed_broker_effects(false, Some(false), None, false);
    installed_broker_effects(false, Some(true), None, false);
}

#[test]
fn privileged_installed_controller_loss_settlement() {
    installed_broker_effects(true, None, None, false);
}

#[test]
fn privileged_installed_cold_resume_finite() {
    installed_broker_effects(true, None, Some(cold_resume::ColdCase::Loaded), false);
}

#[test]
fn privileged_installed_cold_resume_uncapped() {
    installed_broker_effects(true, Some(true), Some(cold_resume::ColdCase::Loaded), false);
}

#[test]
fn privileged_installed_cold_resume_failed_load() {
    installed_broker_effects(true, None, Some(cold_resume::ColdCase::FailedLoad), false);
}

#[test]
fn privileged_installed_cold_resume_unavailable_balance() {
    installed_broker_effects(
        true,
        None,
        Some(cold_resume::ColdCase::UnavailableBalance),
        false,
    );
}

fn installed_broker_effects(
    controller_loss: bool,
    count_test: Option<bool>,
    cold: Option<cold_resume::ColdCase>,
    credential_custody: bool,
) {
    installed_effects(controller_loss, count_test, cold, credential_custody, false);
}

#[expect(
    clippy::too_many_lines,
    reason = "Installed composition checks the complete launch, effects and terminal cleanup."
)]
fn installed_effects(
    controller_loss: bool,
    count_test: Option<bool>,
    cold: Option<cold_resume::ColdCase>,
    credential_custody: bool,
    skills_off: bool,
) {
    if std::env::var_os("LOUISELM_REQUIRE_BROKER_LAUNCH").is_none() {
        eprintln!("skipping: installed broker composition requires the disposable launcher VM");
        return;
    }
    assert!(rustix::process::geteuid().is_root());
    assert!(
        fs::read_to_string("/proc/self/uid_map")
            .unwrap()
            .split_whitespace()
            .eq(["0", "0", "4294967295"])
    );
    let _account = BrokerAccount::create();
    let root = tempfile::Builder::new()
        .prefix("louiselm-broker-")
        .tempdir_in("/var/lib")
        .unwrap();
    let (paths, config, registry_root) =
        install_fixture_with_slots(root.path(), if cold.is_some() { 2 } else { 1 });
    if skills_off {
        skill_masks::prepare(root.path(), &config, &registry_root);
    }
    if cold.is_some() {
        fs::write(root.path().join("cold-resume"), b"").unwrap();
    }
    if cold == Some(cold_resume::ColdCase::UnavailableBalance) {
        fs::write(root.path().join("missing-balance"), b"").unwrap();
    }
    if count_test == Some(true) {
        fs::write(root.path().join("uncapped-commands"), b"").unwrap();
    }
    assert!(matches!(
        InstalledBroker::bind(&paths, &root.path().join("state")),
        Err(crate::broker::BrokerError::Installation)
    ));
    if credential_custody {
        provider_credentials::prepare(root.path());
    }
    let (mut broker_process, lines) = broker_process(root.path(), None);
    if credential_custody {
        assert_eq!(
            marker(&lines, "PROVIDER_HANDLE "),
            "PROVIDER_HANDLE {\"provider\":\"acme\"}"
        );
    }
    marker(&lines, "BROKER_READY");
    let mut platform =
        SystemLaunchPlatform::new(paths.clone(), config.clone(), Duration::from_secs(5)).unwrap();
    platform.registry_root = registry_root.clone();
    let sessions = root.path().join("sessions");
    fs::create_dir(&sessions).unwrap();
    fs::set_permissions(&sessions, fs::Permissions::from_mode(0o711)).unwrap();
    let supervisor = LaunchSupervisor::new(
        connect_control_broker(&config, Duration::from_secs(5)).unwrap(),
        Arc::new(InstalledLaunchSigner::open(&paths, Duration::from_secs(5)).unwrap()),
        Arc::new(platform),
        Arc::new(Registry::open_trusted(&registry_root).unwrap()),
        sessions.clone(),
        Duration::from_secs(5),
    );
    let (tx, rx) = mpsc::channel();
    let now = u64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis(),
    )
    .unwrap();
    supervisor
        .launch(
            if skills_off {
                skill_masks::request(root.path())
            } else {
                request()
            },
            config.operator_uid,
            now,
            Box::new(move |result| {
                tx.send(result).unwrap();
            }),
        )
        .unwrap();
    let session = rx.recv_timeout(Duration::from_secs(20)).unwrap().unwrap();
    let agent_pid: u32 = marker(&lines, "BROKER_RUNNING ")
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    let (mut input, controller_input) = std::os::unix::net::UnixStream::pair().unwrap();
    let (controller_output, output) = std::os::unix::net::UnixStream::pair().unwrap();
    output
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let (relay_tx, relay_rx) = mpsc::channel();
    thread::spawn(move || {
        relay_tx
            .send(
                session.relay_stdio(
                    RelayStdio::new(
                        BufReader::new(fs::File::from(OwnedFd::from(controller_input))),
                        fs::File::from(OwnedFd::from(controller_output)),
                    )
                    .unwrap(),
                ),
            )
            .unwrap();
    });
    let mut output = BufReader::new(output);
    input.write_all(b"positive-control\n").unwrap();
    let mut echo = String::new();
    output.read_line(&mut echo).unwrap();
    assert_eq!(echo, "positive-control\n");
    if skills_off {
        input.write_all(&[0x1a]).unwrap();
        let mut probe = String::new();
        output.read_line(&mut probe).unwrap();
        assert_eq!(probe, "\x1aSKILL_MASKS_OK\n");
    }
    if credential_custody {
        provider_credentials::assert_session_surfaces(
            root.path(),
            "acme",
            agent_pid,
            broker_process.0.id(),
            false,
        );
    }
    let command = ToolExecutionRequest {
        schema: TOOL_EXECUTION_SCHEMA.into(),
        protocol_version: PROTOCOL_VERSION,
        request_id: "effect".into(),
        session_id: "session".into(),
        run_id: "run".into(),
        envelope_revision: 1,
        sequence: 1,
        command: skill_masks::command(root.path()).into(),
        timeout_ms: 5000,
    };
    recovery::initialize_checkpoint(
        &mut input,
        &mut output,
        &command,
        &mut broker_process.0,
        &lines,
    );
    let review = if !controller_loss && count_test.is_none() && !credential_custody {
        submit_profile(&mut input, &mut output, skills_off)
    } else {
        None
    };
    input.write_all(&[0x1e]).unwrap();
    input.write_all(&command.canonical_bytes()).unwrap();
    input.write_all(b"\n").unwrap();
    let mut reply = Vec::new();
    output.read_until(b'\n', &mut reply).unwrap();
    assert_eq!(reply.remove(0), 0x1e);
    let response: CommandMessage = serde_json::from_slice(&reply).unwrap();
    let CommandOperation::Result {
        outcome: CommandOutcome::Completed { output: result },
    } = response.operation
    else {
        panic!("command must complete");
    };
    assert_eq!(result.exit_code, 0, "{result:?}");
    assert_eq!(result.stdout, "done");
    assert_eq!(result.stderr, "");
    assert_eq!(
        fs::read(sessions.join("session/workspace/effect")).unwrap(),
        b"authorized"
    );
    if let Some(uncapped) = count_test {
        assert_command_count(&mut input, &mut output, &command, uncapped);
    } else {
        assert_denial_and_helper(
            &mut input,
            &mut output,
            &sessions.join("session/workspace"),
            &command,
        );
    }
    if controller_loss {
        drop(input);
    } else {
        rustix::process::kill_process(
            rustix::process::Pid::from_raw(i32::try_from(agent_pid).unwrap()).unwrap(),
            rustix::process::Signal::TERM,
        )
        .unwrap();
    }
    marker(&lines, "BROKER_TERMINAL");
    if controller_loss {
        recovery::assert_loss_settled(root.path());
    }
    let exit = relay_rx
        .recv_timeout(Duration::from_secs(10))
        .unwrap()
        .unwrap();
    if controller_loss {
        let terminal = fs::read_dir(root.path().join("state/receipts/sessions/session"))
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .filter(|path| path.to_string_lossy().ends_with(".receipt.json"))
            .max()
            .unwrap();
        assert_eq!(exit.code, 0);
        assert_eq!(
            exit.disposal,
            Some(crate::Digest::of(&fs::read(terminal).unwrap()))
        );
    }
    if let Some(case) = cold {
        cold_resume::controller_reconstruct(
            &paths,
            &config,
            &registry_root,
            &sessions,
            &mut broker_process.0,
            &lines,
            case,
            count_test == Some(true),
        );
    }
    assert!(broker_process.0.wait().unwrap().success());
    if let Some(operation) = review {
        assert!(config.broker_socket_path.starts_with(root.path()));
        fs::remove_file(&config.broker_socket_path).unwrap();
        fs::write(root.path().join("review-operation"), operation).unwrap();
        let (mut restarted, lines) = self::broker_process(root.path(), None);
        marker(&lines, "PROFILE_REVIEWED_AFTER_RESTART");
        assert!(restarted.0.wait().unwrap().success());
        eprintln!(
            "Contained profile retained after terminal receipt, reviewed after restart and cleared"
        );
    }
    if skills_off {
        assert!(!sessions.join("session/instruction-mask/current").exists());
        // Only fresh mask directories need group access. Keep the existing
        // workspace parent private to its assigned owner.
        for (path, uid, mode) in [
            ("instruction-mask", 0, 0o710),
            ("instruction-mask/views", 0, 0o710),
            ("home/.agents", 0, 0o750),
            ("workspace/.agents", AGENT_UID, 0o700),
        ] {
            let meta = fs::symlink_metadata(sessions.join("session").join(path)).unwrap();
            assert!(meta.is_dir());
            assert_eq!(
                (meta.uid(), meta.gid(), meta.mode() & 0o7777),
                (uid, config.pool.gid_start, mode),
                "{path}"
            );
        }
        assert_eq!(
            crate::instruction_view::empty_digest().to_string(),
            skill_masks::request(root.path()).skills.view_digest()
        );
    }
    if credential_custody {
        provider_credentials::assert_records(root.path(), "acme");
    }
    crate::launcher_install::acquire_identity(&paths, 0)
        .unwrap()
        .release()
        .unwrap();
}

fn fixture_profile() -> crate::skill_request::ProfileCandidate {
    crate::skill_request::ProfileCandidate(
        "---\ntype: louiselm/operator-profile\n---\nPrivate fixture.\n".into(),
    )
}

fn submit_profile(
    input: &mut impl Write,
    output: &mut impl BufRead,
    skills_off: bool,
) -> Option<String> {
    use crate::skill_request::{SkillRequest, SkillSubject};
    let mut submit = |agent: &str| {
        let profile = fixture_profile();
        let query = CommandMessage {
            schema: crate::launch_protocol::COMMAND_SCHEMA.into(),
            protocol_version: PROTOCOL_VERSION,
            request_id: "proposal".into(),
            session_id: "session".into(),
            run_id: "run".into(),
            envelope_revision: 1,
            operation: CommandOperation::SkillRequest {
                request: SkillRequest {
                    request_id: "candidate".into(),
                    subject: SkillSubject::Supply,
                    packages: vec![profile.package().unwrap().to_string()],
                    agents: vec![agent.into()],
                },
                profile: Some(profile),
            },
        };
        exchange(input, output, &query.canonical_bytes()).operation
    };
    let refused = CommandOperation::SkillRequestRefused {
        error: crate::launch_protocol::ErrorCode::InvalidRequest,
    };
    assert_eq!(submit("foreign"), refused);
    if skills_off {
        assert_eq!(submit("agent"), refused);
        return None;
    }
    let accepted = submit("agent");
    assert_eq!(submit("agent"), accepted);
    let CommandOperation::SkillRequestResult { status } = accepted else {
        panic!("authorized profile must be acknowledged")
    };
    Some(status.operation_id)
}

fn assert_command_count(
    input: &mut impl Write,
    output: &mut impl BufRead,
    command: &ToolExecutionRequest,
    uncapped: bool,
) {
    // One completed Agent command already spent a use. Each next request follows
    // its actual result; no independently running helper competes for dispatch.
    for sequence in 2..=4 {
        let mut next = command.clone();
        next.request_id = format!("count-{sequence}");
        next.sequence = sequence;
        let reply = exchange(input, output, &next.canonical_bytes());
        assert_eq!(
            matches!(
                reply.operation,
                CommandOperation::Result {
                    outcome: CommandOutcome::Completed { .. }
                }
            ),
            uncapped || sequence <= 3,
            "{reply:?}"
        );
    }
}

fn exchange(input: &mut impl Write, output: &mut impl BufRead, bytes: &[u8]) -> CommandMessage {
    input.write_all(&[0x1e]).unwrap();
    input.write_all(bytes).unwrap();
    input.write_all(b"\n").unwrap();
    input.flush().unwrap();
    let mut reply = Vec::new();
    output.read_until(b'\n', &mut reply).unwrap();
    assert_eq!(reply.remove(0), 0x1e);
    serde_json::from_slice(&reply).unwrap()
}

fn assert_denial_and_helper(
    input: &mut impl Write,
    output: &mut impl BufRead,
    workspace: &Path,
    command: &ToolExecutionRequest,
) {
    let mut denied = command.clone();
    denied.sequence = 2;
    denied.request_id = "denied".into();
    denied.command = "printf escaped > escaped".into();
    let reply = exchange(input, output, &denied.canonical_bytes());
    assert!(matches!(
        reply.operation,
        CommandOperation::Result {
            outcome: CommandOutcome::NotStarted { .. }
        }
    ));
    assert!(!workspace.join("escaped").exists());
    fs::remove_file(workspace.join("effect")).unwrap();
    let mut initial = command.clone();
    initial.request_id = "helper-work".into();
    let delegate = CommandMessage {
        schema: crate::launch_protocol::COMMAND_SCHEMA.into(),
        protocol_version: PROTOCOL_VERSION,
        request_id: "delegate".into(),
        session_id: command.session_id.clone(),
        run_id: command.run_id.clone(),
        envelope_revision: command.envelope_revision,
        operation: CommandOperation::Delegate {
            grant: crate::launch_protocol::GrantRequest {
                sequence: 1,
                command_digest: Digest::of(command.command.as_bytes()).to_string(),
                timeout_ms: 5000,
                uses: Some(1),
                valid_for_ms: 5000,
            },
            command: initial,
        },
    };
    let reply = exchange(input, output, &delegate.canonical_bytes());
    assert!(
        matches!(reply.operation, CommandOperation::Granted { grant: 1, .. }),
        "{reply:?}"
    );
    // Granted is not completion; the helper receives its result on its own channel.
    // Observe the whole effect, not the empty file created by shell redirection.
    let deadline = Instant::now() + Duration::from_secs(10);
    while !helper_effect_is_complete(&workspace.join("effect")) && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(fs::read(workspace.join("effect")).unwrap(), b"authorized");
}

fn helper_effect_is_complete(path: &Path) -> bool {
    match fs::read(path) {
        Ok(bytes) => bytes == b"authorized",
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
        Err(error) => panic!("reading delegated effect: {error}"),
    }
}

#[test]
fn helper_effect_waits_for_complete_contents_after_creation() {
    let root = tempfile::tempdir().unwrap();
    let effect = root.path().join("effect");
    assert!(!helper_effect_is_complete(&effect));
    // Shell redirection creates the file before printf writes its bytes.
    let mut writer = fs::File::create(&effect).unwrap();
    assert!(!helper_effect_is_complete(&effect));
    writer.write_all(b"auth").unwrap();
    assert!(!helper_effect_is_complete(&effect));
    writer.write_all(b"orized").unwrap();
    assert!(helper_effect_is_complete(&effect));
    fs::write(&effect, b"wrong bytes").unwrap();
    assert!(!helper_effect_is_complete(&effect));
}

#[test]
#[should_panic(expected = "reading delegated effect:")]
fn helper_effect_read_errors_are_not_treated_as_pending() {
    let root = tempfile::tempdir().unwrap();
    helper_effect_is_complete(root.path());
}
