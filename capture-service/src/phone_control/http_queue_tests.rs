//! Actual Android queue changes through the personal receiver and Neovim.
#![allow(
    clippy::expect_used,
    clippy::panic,
    clippy::unwrap_used,
    reason = "isolated integration fixture and assertions"
)]

use std::{
    io::{BufRead, BufReader, Write},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::Arc,
    time::Duration,
};

use super::cleanup_tests::admin;
use super::tests::approve_scoped_grant;
use crate::{
    PairingRegistry,
    phone_control::{Service, authority::Scope},
};
use serde_json::Value;

struct Owner(Child);
impl Drop for Owner {
    fn drop(&mut self) {
        // Only this disposable fixture and its mock Agents belong to this test.
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires built capture, headless Neovim and the isolated Android fixture"]
#[expect(
    clippy::too_many_lines,
    reason = "one personal grant joins Android queue controls, receiver and Session owner"
)]
async fn personal_android_changes_the_session_queue() {
    let project = std::fs::canonicalize(concat!(env!("CARGO_MANIFEST_DIR"), "/..")).unwrap();
    let android = std::env::var_os("LOUISELM_TEST_ANDROID_ROOT")
        .map_or_else(|| project.join("android"), PathBuf::from);
    let root = crate::socket_fixture::root().unwrap();
    let sync_dir = root.path().join("queue-cleanup-sync");
    std::fs::create_dir(&sync_dir).unwrap();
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
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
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
            &workflow.join("phone-control-admin.sock"),
            &workflow.join("phone-control.sock"),
            &workflow.join("operator-capability"),
        )
        .await
        .unwrap();
    let controller_task = tokio::spawn(sockets.serve());
    let app = crate::Receiver::new(
        crate::Store::new(root.path().join("captures")).unwrap(),
        pairing.clone(),
        root.path().join("uploads"),
        &receiver,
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
            agents: vec![
                "codex".into(),
                "missing".into(),
                "permission".into(),
                "question".into(),
                "queue".into(),
                "stop".into(),
            ],
            groups: vec!["read".into(), "operate_sessions".into()],
        },
    );
    service
        .authority
        .register_project(project.to_str().unwrap(), &grant.project_root_ids)
        .unwrap();
    let mut owner = Owner(
        Command::new(std::env::var_os("LOUISELM_TEST_NVIM").unwrap())
            .args(["--headless", "--noplugin", "-u", "NONE", "-l"])
            .arg(project.join("tests/fixtures/phone_settings_headless.lua"))
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", root.path())
            .env("LANG", "C.UTF-8")
            .env("LOUISELM_CAPTURE_STATE_DIR", root.path())
            .env("LOUISELM_TEST_PROJECT", &project)
            .env("LOUISELM_TEST_USAGE", root.path().join("usage"))
            .env("LOUISELM_TEST_CLEANUP_OWNERS", "1")
            .env("LOUISELM_TEST_CLEANUP_SYNC", &sync_dir)
            .env(
                "LOUISELM_TEST_CAPTURE",
                std::env::var_os("LOUISELM_TEST_CAPTURE").unwrap(),
            )
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap(),
    );
    let mut output = BufReader::new(owner.0.stdout.take().unwrap());
    let (target, output): (Value, _) = tokio::time::timeout(
        Duration::from_secs(30),
        tokio::task::spawn_blocking(move || {
            let mut line = String::new();
            output.read_line(&mut line).unwrap();
            (serde_json::from_str(&line).unwrap(), output)
        }),
    )
    .await
    .unwrap()
    .unwrap();
    let mut input = owner.0.stdin.take().unwrap();
    let (returned_input, output) = tokio::time::timeout(
        Duration::from_secs(30),
        tokio::task::spawn_blocking(move || {
            input.write_all(b"change\n").unwrap();
            let mut output = output;
            let mut response = String::new();
            output.read_line(&mut response).unwrap();
            assert_eq!(response, "acknowledged\n");
            (input, output)
        }),
    )
    .await
    .unwrap()
    .unwrap();
    let mut input = returned_input;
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
    let verify_dir = sync_dir.clone();
    let reopened_receiver = receiver.clone();
    let expected_grant = grant.grant_id.clone();
    let expected_device = phone.device_id.clone();
    let expected_scope = serde_json::to_value(
        service
            .authority
            .inspect_grant(&pairing, &expected_device)
            .unwrap(),
    )
    .unwrap();
    let worker_dir = sync_dir.clone();
    let admin_path = workflow.join("phone-control-admin.sock");
    let capability = std::fs::read_to_string(workflow.join("operator-capability")).unwrap();
    let cleanup_worker = tokio::spawn(async move {
        for sequence in 0_u32..32 {
            let request = worker_dir.join(format!("request-{sequence}"));
            while !request.exists() {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            let operation = std::fs::read_to_string(&request).unwrap();
            let response = admin(&admin_path, capability.trim(), operation.trim()).await;
            // Android reads as soon as the name exists, so publish the finished file.
            let partial = worker_dir.join(format!("response-{sequence}.tmp"));
            std::fs::write(&partial, response.to_string()).unwrap();
            std::fs::rename(partial, worker_dir.join(format!("response-{sequence}"))).unwrap();
        }
    });
    let status = tokio::task::spawn_blocking(move || {
        let status = Command::new(android.join("gradlew")).current_dir(&android)
            .args(["--no-daemon", "--max-workers=1", "--rerun-tasks", "-PlouiselmFirebase=false",
                "testDebugUnitTest", "--tests", "dev.louiselm.capture.PhoneQueueEndToEndTest"])
            .env("LOUISELM_E2E_URL", format!("https://localhost:{}", address.port()))
            .env("LOUISELM_E2E_RECEIVER", receiver)
            .env("LOUISELM_E2E_CREDENTIAL", phone.credential)
            .env("LOUISELM_E2E_DEVICE", phone.device_id)
            .env("LOUISELM_E2E_GRANT", grant.grant_id)
            .env("LOUISELM_E2E_CONTROLLER", target["controller_id"].as_str().unwrap())
            .env("LOUISELM_E2E_SUBJECT", target["queue_subject_id"].as_str().unwrap())
            .env("LOUISELM_E2E_PERMISSION_SUBJECT", target["permission_subject_id"].as_str().unwrap())
            .env("LOUISELM_E2E_QUESTION_SUBJECT", target["question_subject_id"].as_str().unwrap())
            .env("LOUISELM_E2E_STOP_SUBJECT", target["stop_subject_id"].as_str().unwrap())
            .env("LOUISELM_E2E_DESKTOP_PERMISSION_SUBJECT", target["desktop_permission_subject_id"].as_str().unwrap())
            .env("LOUISELM_E2E_DESKTOP_QUESTION_SUBJECT", target["desktop_question_subject_id"].as_str().unwrap())
            .env("LOUISELM_E2E_QUEUE_SYNC", sync_dir)
            .status().unwrap();
        let report = std::fs::read_to_string(android.join("app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.PhoneQueueEndToEndTest.xml")).unwrap();
        assert!(report.contains("tests=\"1\"") && report.contains("skipped=\"0\"")
            && report.contains("failures=\"0\"") && report.contains("errors=\"0\""));
        status
    }).await.unwrap();
    cleanup_worker.abort();
    let _ = cleanup_worker.await;
    assert!(status.success(), "Android queue integration failed");
    input.write_all(b"stop\n").unwrap();
    drop(output);
    assert!(
        tokio::task::spawn_blocking(move || owner.0.wait().unwrap())
            .await
            .unwrap()
            .success()
    );
    https.abort();
    controller_task.abort();
    let _ = https.await;
    let _ = controller_task.await;
    drop(service);
    let reopened = Service::open(
        &capture_state.join("phone-control/grants.json"),
        &reopened_receiver,
        pairing.clone(),
    )
    .unwrap();
    assert_eq!(
        serde_json::to_value(
            reopened
                .authority
                .inspect_grant(&pairing, &expected_device)
                .unwrap()
        )
        .unwrap(),
        expected_scope
    );
    let archive = reopened.evidence.as_ref().as_ref().unwrap();
    let mut cleaned = Vec::new();
    for sequence in 0_u32..32 {
        let response = verify_dir.join(format!("response-{sequence}"));
        if !response.exists() {
            break;
        }
        let value: Value = serde_json::from_slice(&std::fs::read(response).unwrap()).unwrap();
        if value["type"] == "action_details_removed" {
            cleaned.push(
                std::fs::read_to_string(verify_dir.join(format!("request-{sequence}"))).unwrap(),
            );
        }
    }
    cleaned.sort();
    cleaned.dedup();
    assert!(
        cleaned.len() >= 5,
        "the real phone actions were not cleaned"
    );
    for operation in cleaned {
        let record = archive.lookup(operation.trim()).unwrap();
        assert_eq!(
            record.outcome,
            crate::phone_control::ActionOutcome::DetailsRemoved
        );
        assert_eq!(
            archive.reserve(archive.bound_generation().unwrap(), &record.identity),
            Ok(crate::phone_control::ActionReservation::Existing)
        );
    }
    let retained: Vec<Value> =
        serde_json::from_slice(&std::fs::read(verify_dir.join("retained.json")).unwrap()).unwrap();
    assert_eq!(retained.len(), 8);
    let owner = crate::phone_control::ActionEvidenceStore::open_existing(
        &workflow.join("phone-action-owner"),
    )
    .unwrap();
    for expected in retained {
        let operation = expected["operation_id"].as_str().unwrap();
        let record = archive.lookup(operation).unwrap();
        let actual = super::history_record(&record);
        for field in [
            "operation_id",
            "period_id",
            "action",
            "state",
            "evidence",
            "accepted_evidence",
            "dispatched_evidence",
            "completed_evidence",
            "replacement",
        ] {
            assert_eq!(
                actual.get(field),
                expected.get(field),
                "changed {field} for phone action"
            );
        }
        assert_eq!(record.identity.grant_id, expected_grant);
        let reservation = if let Some(link) = &record.replacement {
            archive.reserve_replacement_prompt(
                archive.bound_generation().unwrap(),
                &record.identity,
                &[],
                link,
            )
        } else {
            archive.reserve(archive.bound_generation().unwrap(), &record.identity)
        };
        assert_eq!(
            reservation,
            Ok(crate::phone_control::ActionReservation::Existing)
        );
        let mut changed = record.identity.clone();
        changed.payload_hash = "ff".repeat(32);
        let conflict = if let Some(link) = &record.replacement {
            archive.reserve_replacement_prompt(
                archive.bound_generation().unwrap(),
                &changed,
                &[],
                link,
            )
        } else {
            archive.reserve(archive.bound_generation().unwrap(), &changed)
        };
        assert!(
            conflict.is_err(),
            "changed phone request became executable after restart"
        );
        let native = owner.lookup(operation).unwrap();
        assert_eq!(native.outcome, record.outcome);
        assert_eq!(native.phases, record.phases);
    }
}
