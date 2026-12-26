//! Actual Android setting selection through the personal receiver and Neovim.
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

use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::tests::approve_scoped_grant;
use crate::{
    PairingRegistry,
    phone_control::{Service, authority::Scope},
};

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
async fn personal_android_changes_advertised_session_setting() {
    android_session_write(false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "requires built capture, headless Neovim and the isolated Android fixture"]
async fn personal_android_closes_quiet_and_working_sessions() {
    android_session_write(true).await;
}

#[expect(
    clippy::too_many_lines,
    reason = "one personal grant joins the Android view, receiver and Session owner"
)]
async fn android_session_write(close: bool) {
    let project = std::fs::canonicalize(concat!(env!("CARGO_MANIFEST_DIR"), "/..")).unwrap();
    let android = std::env::var_os("LOUISELM_TEST_ANDROID_ROOT")
        .map_or_else(|| project.join("android"), PathBuf::from);
    let root = tempfile::tempdir().unwrap();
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
            agents: vec!["codex".into(), "missing".into(), "queue".into()],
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
            .env("LOUISELM_TEST_CLOSE", if close { "1" } else { "0" })
            .env("LOUISELM_CAPTURE_STATE_DIR", root.path())
            .env("LOUISELM_TEST_PROJECT", &project)
            .env("LOUISELM_TEST_USAGE", root.path().join("usage"))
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
    let coordinator = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let coordination_port = coordinator.local_addr().unwrap().port();
    let control = tokio::spawn(async move {
        if close {
            return input;
        }
        let (mut socket, _) = tokio::time::timeout(Duration::from_secs(180), coordinator.accept())
            .await
            .unwrap()
            .unwrap();
        let mut request = [0; 14];
        socket.read_exact(&mut request).await.unwrap();
        assert_eq!(&request, b"observe_model\n");
        let (input, response) = tokio::task::spawn_blocking(move || {
            input.write_all(b"observe_model\n").unwrap();
            let mut output = output;
            let mut response = String::new();
            output.read_line(&mut response).unwrap();
            (input, response)
        })
        .await
        .unwrap();
        assert_eq!(response, "model confirmed\n");
        socket.write_all(response.as_bytes()).await.unwrap();
        input
    });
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
    let status = tokio::task::spawn_blocking(move || {
        let test = if close {
            "PhoneCloseEndToEndTest"
        } else {
            "PhoneSettingWriteEndToEndTest"
        };
        let status = Command::new(android.join("gradlew"))
            .current_dir(&android)
            .args([
                "--no-daemon",
                "--max-workers=1",
                "--rerun-tasks",
                "-PlouiselmFirebase=false",
                "testDebugUnitTest",
                "--tests",
                &format!("dev.louiselm.capture.{test}"),
            ])
            .env(
                "LOUISELM_E2E_URL",
                format!("https://localhost:{}", address.port()),
            )
            .env("LOUISELM_E2E_RECEIVER", receiver)
            .env("LOUISELM_E2E_CREDENTIAL", phone.credential)
            .env("LOUISELM_E2E_DEVICE", phone.device_id)
            .env("LOUISELM_E2E_GRANT", grant.grant_id)
            .env(
                "LOUISELM_E2E_CONTROLLER",
                target["controller_id"].as_str().unwrap(),
            )
            .env(
                "LOUISELM_E2E_SUBJECT",
                target["subject_id"].as_str().unwrap(),
            )
            .env(
                "LOUISELM_E2E_BUSY",
                target["queue_subject_id"].as_str().unwrap(),
            )
            .env("LOUISELM_E2E_SETTING_PORT", coordination_port.to_string())
            .status()
            .unwrap();
        let report = std::fs::read_to_string(android.join(format!(
            "app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.{test}.xml"
        )))
        .unwrap();
        assert!(
            report.contains("tests=\"1\"")
                && report.contains("skipped=\"0\"")
                && report.contains("failures=\"0\"")
                && report.contains("errors=\"0\"")
        );
        status
    })
    .await
    .unwrap();
    assert!(status.success(), "Android Session write integration failed");
    control.await.unwrap().write_all(b"stop\n").unwrap();
    assert!(
        tokio::task::spawn_blocking(move || owner.0.wait().unwrap())
            .await
            .unwrap()
            .success()
    );
    https.abort();
    controller_task.abort();
}
