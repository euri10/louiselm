//! Android creation and replay across real receiver and Neovim owners.
#![allow(
    clippy::expect_used,
    clippy::panic,
    clippy::unwrap_used,
    reason = "isolated integration fixture and assertions"
)]

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, ChildStdin, ChildStdout, Command, Stdio},
    sync::Arc,
    time::Duration,
};

use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt};

use super::tests::approve_scoped_grant;
use crate::{
    PairingRegistry,
    phone_control::{
        ActionEvidenceError, ActionEvidenceKind, ActionEvidenceStore, ActionReservation, Service,
        authority::Scope, socket::ControllerRegistry,
    },
};

struct Owner {
    child: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
}

impl Owner {
    fn start(nvim: &Path, capture: &Path, source: &Path, root: &Path, replacement: bool) -> Self {
        let mut child = Command::new(nvim)
            .args(["--headless", "--noplugin", "-u", "NONE", "-l"])
            .arg(source.join("tests/fixtures/phone_create_headless.lua"))
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", root)
            .env("LANG", "C.UTF-8")
            .env("LOUISELM_CAPTURE_STATE_DIR", root)
            .env("LOUISELM_TEST_PROJECT", source)
            .env("LOUISELM_TEST_CWD", root.join("project"))
            .env("LOUISELM_TEST_USAGE", root.join("replacement-usage"))
            .env("LOUISELM_TEST_CAPTURE", capture)
            .env("LOUISELM_TEST_AGENT_WRAPPER", root.join("mock-acp"))
            .env("LOUISELM_TEST_AGENT_MARKER", root.join("agent-starts"))
            .env(
                "LOUISELM_TEST_REPLACEMENT",
                if replacement { "1" } else { "0" },
            )
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        Self {
            input: child.stdin.take().unwrap(),
            output: BufReader::new(child.stdout.take().unwrap()),
            child,
        }
    }

    fn inspect(&mut self) -> Value {
        self.input.write_all(b"inspect\n").unwrap();
        let mut line = String::new();
        self.output.read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap()
    }

    fn stop(&mut self) {
        self.input.write_all(b"stop\n").unwrap();
        assert!(self.child.wait().unwrap().success());
    }
}

impl Drop for Owner {
    fn drop(&mut self) {
        // Panic cleanup only kills the disposable fixture process.
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

async fn wait_owner(controllers: &ControllerRegistry, excluded: &str) -> String {
    tokio::time::timeout(Duration::from_secs(15), async {
        loop {
            let ids = controllers.list_after("", 50).unwrap();
            if ids.len() == 1 && ids[0] != excluded && controllers.write_capable(&ids[0]) {
                return ids[0].clone();
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires built capture, headless Neovim and the Android private integration gate"]
#[expect(
    clippy::too_many_lines,
    reason = "one isolated lifecycle joins the Android view, receiver and both owners"
)]
async fn android_creation_and_replay_survive_controller_replacement() {
    let source = std::fs::canonicalize(concat!(env!("CARGO_MANIFEST_DIR"), "/..")).unwrap();
    let nvim = PathBuf::from(std::env::var_os("LOUISELM_TEST_NVIM").unwrap());
    let capture = PathBuf::from(std::env::var_os("LOUISELM_TEST_CAPTURE").unwrap());
    let root = tempfile::tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let wrapper = root.path().join("mock-acp");
    std::fs::write(
        &wrapper,
        "#!/bin/sh\nprintf 'start\\n' >> \"$LOUISELM_TEST_AGENT_MARKER\"\nexec \"$@\"\n",
    )
    .unwrap();
    std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o700)).unwrap();
    let capture_state = root.path().join("louiselm/capture");
    let pairing = Arc::new(PairingRegistry::open(capture_state.join("pairing")).unwrap());
    let receiver = pairing
        .with_personal_receiver::<_, crate::PairingError>(|unbound| {
            assert!(unbound);
            let tls = crate::TlsIdentity::load_or_create(capture_state.join("tls")).unwrap();
            let receiver = tls.public_key_sha256().to_owned();
            Ok((receiver.clone(), Some(receiver)))
        })
        .unwrap();
    let tls = crate::TlsIdentity::load_or_create(capture_state.join("tls")).unwrap();
    let offer = pairing
        .issue(
            "https://127.0.0.1:7391",
            tls.public_key_sha256(),
            1_000,
            10_000,
        )
        .unwrap();
    let phone = pairing
        .consume(&offer.token, "fixture phone", 1_001)
        .unwrap();
    crate::phone_control::personal_startup::prepare(&capture_state, &receiver, &pairing).unwrap();
    let service = Service::open(
        &capture_state.join("phone-control/grants.json"),
        &receiver,
        pairing.clone(),
    )
    .unwrap();
    let workflow = root.path().join("louiselm/workflow");
    let sockets = service
        .bind(
            &workflow.join("admin.sock"),
            &workflow.join("phone-control.sock"),
            &workflow.join("operator-capability"),
        )
        .await
        .unwrap();
    let controller_task = tokio::spawn(sockets.serve());
    let app = crate::Receiver::new(
        crate::Store::new(root.path().join("captures")).unwrap(),
        pairing,
        root.path().join("uploads"),
        tls.public_key_sha256(),
    )
    .unwrap()
    .with_phone_control(service.router())
    .router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let grant = approve_scoped_grant(
        &service,
        &phone,
        &fixture,
        Scope {
            projects: vec![project.to_str().unwrap().into()],
            agents: vec!["codex".into()],
            groups: vec!["read".into(), "operate_sessions".into()],
        },
    );
    service
        .authority
        .register_project(project.to_str().unwrap(), &grant.project_root_ids)
        .unwrap();
    let mut owner = Owner::start(&nvim, &capture, &source, root.path(), false);
    let original = wait_owner(&service.controllers, "").await;
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let config = axum_server::tls_rustls::RustlsConfig::from_pem_file(
        tls.certificate_path(),
        tls.private_key_path(),
    )
    .await
    .unwrap();
    let https = tokio::spawn(
        axum_server::from_tcp_rustls(listener, config)
            .unwrap()
            .serve(app.into_make_service()),
    );
    let coordinator = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = coordinator.local_addr().unwrap().port();
    let (done, mut finished) = tokio::sync::oneshot::channel();
    let controllers = service.controllers.clone();
    let evidence = service.evidence.clone();
    let root_path = root.path().to_path_buf();
    let owner_source = source.clone();
    let control = tokio::spawn(async move {
        let mut current_controller = original;
        let mut replayed = None;
        loop {
            tokio::select! {
                _ = &mut finished => break,
                accepted = coordinator.accept() => {
                    let (mut socket, _) = accepted.unwrap();
                    let mut command = String::new();
                    tokio::io::BufReader::new(&mut socket).read_line(&mut command).await.unwrap();
                    let replay = command.strip_prefix("replace ").map(str::trim);
                    if replay.is_some() {
                        let (nvim, capture, source, root) = (nvim.clone(), capture.clone(), owner_source.clone(), root_path.clone());
                        owner = tokio::task::spawn_blocking(move || {
                            owner.stop();
                            Owner::start(&nvim, &capture, &source, &root, true)
                        }).await.unwrap();
                        wait_owner(&controllers, &current_controller).await;
                    } else {
                        assert_eq!(command, "inspect\n");
                    }
                    let (returned_owner, snapshot) = tokio::task::spawn_blocking(move || {
                        let snapshot = owner.inspect();
                        (owner, snapshot)
                    }).await.unwrap();
                    owner = returned_owner;
                    if let Some(operation) = replay {
                        let evidence = evidence.clone();
                        let operation = operation.to_owned();
                        let previous_controller = current_controller.clone();
                        let next_controller = snapshot["identity"]["controller_id"].as_str().unwrap().to_owned();
                        let next_subject = snapshot["identity"]["subject_id"].as_str().unwrap().to_owned();
                        replayed = Some(tokio::task::spawn_blocking(move || {
                            let archive = evidence.as_ref().as_ref().unwrap();
                            let generation = archive.bound_generation().unwrap();
                            let prior = archive.lookup(&operation).unwrap();
                            assert_eq!(prior.identity.controller_id, previous_controller);
                            assert_eq!(archive.reserve_session_creation(generation, &prior.identity), Ok(ActionReservation::Existing));
                            let mut retargeted = prior.identity.clone();
                            retargeted.controller_id = next_controller;
                            assert_eq!(archive.reserve_session_creation(generation, &retargeted), Err(ActionEvidenceError::Conflict));
                            retargeted.subject_id = next_subject;
                            assert_eq!(archive.reserve_session_creation(generation, &retargeted), Err(ActionEvidenceError::Conflict));
                            assert_eq!(archive.lookup(&operation).unwrap().identity, prior.identity);
                            (prior.identity, retargeted)
                        }).await.unwrap());
                    }
                    current_controller = snapshot["identity"]["controller_id"].as_str().unwrap().to_owned();
                    socket.write_all(format!("{snapshot}\n").as_bytes()).await.unwrap();
                }
            }
        }
        tokio::task::spawn_blocking(move || owner.stop())
            .await
            .unwrap();
        replayed.unwrap()
    });
    let android = source.join("android");
    let status = tokio::task::spawn_blocking(move || {
        let status = Command::new(android.join("gradlew")).current_dir(&android)
            .args(["--no-daemon", "--max-workers=1", "--rerun-tasks", "-PlouiselmFirebase=false",
                "testDebugUnitTest", "--tests", "dev.louiselm.capture.PhoneCreateEndToEndTest"])
            .env("LOUISELM_E2E_URL", format!("https://localhost:{}", address.port()))
            .env("LOUISELM_E2E_RECEIVER", tls.public_key_sha256())
            .env("LOUISELM_E2E_CREDENTIAL", phone.credential).env("LOUISELM_E2E_DEVICE", phone.device_id)
            .env("LOUISELM_E2E_GRANT", grant.grant_id).env("LOUISELM_E2E_CREATE_PORT", port.to_string())
            .env("LOUISELM_E2E_CREATE_PROJECT", project).status().unwrap();
        let report = std::fs::read_to_string(android.join("app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.PhoneCreateEndToEndTest.xml")).unwrap();
        assert!(report.contains("tests=\"1\"") && report.contains("skipped=\"0\"")
            && report.contains("failures=\"0\"") && report.contains("errors=\"0\""));
        status
    }).await.unwrap();
    assert!(status.success());
    done.send(()).unwrap();
    let (original_identity, retargeted) = control.await.unwrap();
    assert_eq!(
        std::fs::read_to_string(root.path().join("agent-starts"))
            .unwrap()
            .lines()
            .count(),
        2
    );
    https.abort();
    let _ = https.await;
    controller_task.abort();
    let _ = controller_task.await;
    drop(service);
    tokio::task::spawn_blocking(move || {
        let archive = ActionEvidenceStore::open_bound(
            capture_state.join("phone-control/action-evidence"),
            capture_state.join("tls/phone-action-evidence.json"),
            &receiver,
            ActionEvidenceKind::Archive,
        )
        .unwrap();
        let generation = archive.bound_generation().unwrap();
        assert_eq!(
            archive.reserve_session_creation(generation, &original_identity),
            Ok(ActionReservation::Existing)
        );
        assert_eq!(
            archive.reserve_session_creation(generation, &retargeted),
            Err(ActionEvidenceError::Conflict)
        );
        assert_eq!(
            archive
                .lookup(&original_identity.operation_id)
                .unwrap()
                .identity,
            original_identity
        );
    })
    .await
    .unwrap();
}
