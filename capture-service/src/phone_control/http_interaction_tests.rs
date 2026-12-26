//! Pinned Android reads of a real desktop-held Session interaction.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "isolated fixtures and assertions"
)]

use std::{
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    sync::Arc,
};

use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use super::tests::{approve_scoped_grant, scoped_grant};
use crate::{
    PairingRegistry,
    phone_control::{Service, authority::Scope},
};

struct ChildGuard(Child);
impl Drop for ChildGuard {
    fn drop(&mut self) {
        // This process and both mock Agents belong only to this fixture.
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[tokio::test]
#[ignore = "requires the pinned capture binary, headless Neovim and isolated Android fixture"]
#[expect(
    clippy::too_many_lines,
    reason = "one grant and Activity must observe the ordered desktop response"
)]
async fn pinned_android_reads_current_interaction_until_desktop_resolution() {
    let project = std::fs::canonicalize(concat!(env!("CARGO_MANIFEST_DIR"), "/..")).unwrap();
    let root = tempfile::tempdir().unwrap();
    let tls = crate::TlsIdentity::load_or_create(root.path().join("louiselm/capture/tls")).unwrap();
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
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
    let service = Service::open(
        &root.path().join("grants/state"),
        tls.public_key_sha256(),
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
    let (grant, _) = scoped_grant(
        &service,
        &app,
        &phone,
        &fixture,
        Scope {
            projects: vec![project.to_str().unwrap().into()],
            agents: vec!["codex".into()],
            groups: vec!["read".into()],
        },
    )
    .await;
    let mut child = ChildGuard(
        Command::new(std::env::var_os("LOUISELM_TEST_NVIM").unwrap())
            .args(["--headless", "--noplugin", "-u", "NONE", "-l"])
            .arg(project.join("tests/fixtures/phone_interaction_headless.lua"))
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", root.path())
            .env("LANG", "C.UTF-8")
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
    let mut output = BufReader::new(child.0.stdout.take().unwrap());
    let (target, output) = tokio::time::timeout(
        std::time::Duration::from_secs(20),
        tokio::task::spawn_blocking(move || {
            let mut line = String::new();
            output.read_line(&mut line).unwrap();
            (serde_json::from_str::<Value>(&line).unwrap(), output)
        }),
    )
    .await
    .unwrap()
    .unwrap();
    let mut input = child.0.stdin.take().unwrap();
    let coordinator = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = coordinator.local_addr().unwrap().port();
    let control = tokio::spawn(async move {
        let (mut socket, _) =
            tokio::time::timeout(std::time::Duration::from_secs(180), coordinator.accept())
                .await
                .unwrap()
                .unwrap();
        let mut request = [0; 8];
        socket.read_exact(&mut request).await.unwrap();
        assert_eq!(&request, b"resolve\n");
        let (input, line) = tokio::task::spawn_blocking(move || {
            input.write_all(b"resolve\n").unwrap();
            input.flush().unwrap();
            let mut line = String::new();
            let mut output = output;
            output.read_line(&mut line).unwrap();
            (input, line)
        })
        .await
        .unwrap();
        assert_eq!(line, "resolved\n");
        socket.write_all(b"resolved\n").await.unwrap();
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
    let android = project.join("android");
    let status = tokio::task::spawn_blocking(move || {
        let result = Command::new(android.join("gradlew")).current_dir(&android)
            .args(["--no-daemon", "--max-workers=1", "-PlouiselmFirebase=false",
                "testDebugUnitTest", "--rerun", "--tests", "dev.louiselm.capture.PhoneInteractionEndToEndTest"])
            .env("LOUISELM_E2E_URL", format!("https://localhost:{}", address.port()))
            .env("LOUISELM_E2E_RECEIVER", tls.public_key_sha256())
            .env("LOUISELM_E2E_CREDENTIAL", phone.credential).env("LOUISELM_E2E_DEVICE", phone.device_id)
            .env("LOUISELM_E2E_GRANT", grant.grant_id).env("LOUISELM_E2E_INTERACTION_PORT", port.to_string())
            .env("LOUISELM_E2E_SUBJECT", target["subject_id"].as_str().unwrap())
            .status().unwrap();
        let report = std::fs::read_to_string(android.join("app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.PhoneInteractionEndToEndTest.xml")).unwrap();
        assert!(report.contains("tests=\"1\"") && report.contains("skipped=\"0\"")
            && report.contains("failures=\"0\"") && report.contains("errors=\"0\""));
        result
    }).await.unwrap();
    assert!(status.success(), "Android interaction integration failed");
    let mut input = control.await.unwrap();
    input.write_all(b"stop\n").unwrap();
    assert!(
        tokio::task::spawn_blocking(move || child.0.wait().unwrap())
            .await
            .unwrap()
            .success()
    );
    https.abort();
    controller_task.abort();
}

#[tokio::test]
#[ignore = "requires the pinned capture binary, headless Neovim and isolated Android fixture"]
async fn pinned_android_and_desktop_answer_the_same_question_once() {
    answer_cases(&[
        "phoneFirstAnswerWins",
        "desktopFirstAnswerWins",
        "cancelledCardCannotAnswerReusedRequestId",
        "readOnlyQuestionCannotBeAnswered",
        "missingReadCannotRevealQuestion",
        "revokedGrantCannotAnswer",
        "cutoffRacingAnswerCannotReachAgent",
        "expiredPeriodCannotAnswer",
    ])
    .await;
}

#[tokio::test]
#[ignore = "requires the pinned capture binary, headless Neovim and isolated Android fixture"]
async fn pinned_android_reconciles_answers_and_rejects_permissions() {
    answer_cases(&[
        "staleTargetAfterEditorRestartCannotAnswer",
        "interruptedReplyReconcilesAfterReopen",
        "missingOwnerProofRemainsUnknownAfterRestart",
        "rejectPermissionLast",
        "rejectPermissionFirst",
    ])
    .await;
}

#[tokio::test]
#[ignore = "requires the pinned capture binary, headless Neovim and isolated Android fixture"]
async fn pinned_android_and_desktop_answer_plans_and_question_sets() {
    answer_cases(&[
        "phonePlanFeedbackWins",
        "desktopPlanWins",
        "phoneQuestionSetWins",
        "desktopQuestionSetWins",
        "phonePartialQuestionWins",
        "phoneCancelQuestionWins",
    ])
    .await;
}

async fn answer_cases(cases: &[&'static str]) {
    let selected = std::env::var("LOUISELM_TEST_ANSWER_CASE").ok();
    assert!(
        selected.as_deref().is_none_or(|name| cases.contains(&name)),
        "unknown Answer case"
    );
    for &case in cases {
        if selected.as_deref().is_none_or(|name| name == case) {
            eprintln!("Answer case: {case}");
            answer_case(case).await;
        }
    }
}

fn answer_editor(
    project: &std::path::Path,
    root: &std::path::Path,
    fault: &str,
    port: u16,
    restart: bool,
    interaction: &str,
) -> ChildGuard {
    ChildGuard(
        Command::new(std::env::var_os("LOUISELM_TEST_NVIM").unwrap())
            .args(["--headless", "--noplugin", "-u", "NONE", "-l"])
            .arg(project.join("tests/fixtures/phone_answer_headless.lua"))
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", root)
            .env("LANG", "C.UTF-8")
            .env("LOUISELM_CAPTURE_STATE_DIR", root)
            .env("LOUISELM_TEST_PROJECT", project)
            .env("LOUISELM_TEST_USAGE", root.join("usage"))
            .env("LOUISELM_TEST_ACP_TRACE", root.join("acp.jsonl"))
            .env("LOUISELM_TEST_ANSWER_FAULT", fault)
            .env("LOUISELM_TEST_FAULT_MARKER", root.join("owner-report.log"))
            .env("LOUISELM_TEST_ANSWER_PORT", port.to_string())
            .env("LOUISELM_TEST_INTERACTION", interaction)
            .env(
                "LOUISELM_TEST_RESTART_ONLY",
                if restart { "1" } else { "0" },
            )
            .env(
                "LOUISELM_TEST_CAPTURE",
                std::env::var_os("LOUISELM_TEST_CAPTURE").unwrap(),
            )
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap(),
    )
}

#[expect(
    clippy::too_many_lines,
    reason = "one isolated receiver and editor per winner order"
)]
async fn answer_case(case: &'static str) {
    use tokio::io::AsyncBufReadExt;

    let project = std::fs::canonicalize(concat!(env!("CARGO_MANIFEST_DIR"), "/..")).unwrap();
    assert_eq!(
        project,
        std::fs::canonicalize(std::env::var_os("LOUISELM_TEST_SOURCE").unwrap()).unwrap(),
        "Cargo test executable was built from a different source tree"
    );
    eprintln!("Answer fixture source: {}", project.display());
    let root = tempfile::tempdir().unwrap();
    let trace = root.path().join("acp.jsonl");
    let capture = root.path().join("louiselm/capture");
    let pairing = Arc::new(PairingRegistry::open(capture.join("pairing")).unwrap());
    let receiver = pairing
        .with_personal_receiver::<_, crate::PairingError>(|unbound| {
            assert!(unbound);
            let identity = crate::TlsIdentity::load_or_create(capture.join("tls")).unwrap();
            let receiver = identity.public_key_sha256().to_owned();
            Ok((receiver.clone(), Some(receiver)))
        })
        .unwrap();
    let tls = crate::TlsIdentity::load_or_create(capture.join("tls")).unwrap();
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
    crate::phone_control::personal_startup::prepare(&capture, &receiver, &pairing).unwrap();
    let service = Service::open(
        &capture.join("phone-control/grants.json"),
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
            groups: match case {
                "readOnlyQuestionCannotBeAnswered" => vec!["read".into()],
                "missingReadCannotRevealQuestion" => vec!["operate_sessions".into()],
                _ => vec!["read".into(), "operate_sessions".into()],
            },
        },
    );
    let fault = match case {
        "missingOwnerProofRemainsUnknownAfterRestart" => "unknown",
        "cutoffRacingAnswerCannotReachAgent" => "cutoff",
        _ => "",
    };
    let coordinator = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = coordinator.local_addr().unwrap().port();
    let interaction = match case {
        "phonePlanFeedbackWins" | "desktopPlanWins" => "plan",
        "phoneQuestionSetWins" | "desktopQuestionSetWins" | "phoneCancelQuestionWins" => {
            "questions"
        }
        "phonePartialQuestionWins" => "interview",
        "rejectPermissionLast" => "permission_last",
        "rejectPermissionFirst" => "permission_first",
        _ => "single",
    };
    let mut child = answer_editor(&project, root.path(), fault, port, false, interaction);
    let output = BufReader::new(child.0.stdout.take().unwrap());
    let (target, mut output) = tokio::time::timeout(
        std::time::Duration::from_secs(20),
        tokio::task::spawn_blocking(move || {
            let mut output = output;
            let mut line = String::new();
            output.read_line(&mut line).unwrap();
            (serde_json::from_str::<Value>(&line).unwrap(), output)
        }),
    )
    .await
    .unwrap()
    .unwrap();
    let initial_controller = target["controller_id"].as_str().unwrap().to_owned();
    let mut input = child.0.stdin.take().unwrap();
    let authority = service.authority.clone();
    let controllers = service.controllers.clone();
    let device = phone.device_id.clone();
    let restart_project = project.clone();
    let restart_root = root.path().to_path_buf();
    let control = tokio::spawn(async move {
        let mut restarted = None;
        loop {
            let (socket, _) =
                tokio::time::timeout(std::time::Duration::from_secs(180), coordinator.accept())
                    .await
                    .unwrap()
                    .unwrap();
            let mut socket = tokio::io::BufReader::new(socket);
            let mut command = String::new();
            socket.read_line(&mut command).await.unwrap();
            assert!(matches!(
                command.as_str(),
                "desktop\n"
                    | "verify\n"
                    | "replace\n"
                    | "pending\n"
                    | "revoke\n"
                    | "cutoff\n"
                    | "restart\n"
                    | "stop\n"
            ));
            if command == "revoke\n" || command == "cutoff\n" {
                controllers
                    .cutoff(
                        crate::phone_control::barrier_log::CutoffKind::Disable,
                        &device,
                        || authority.disable(&device),
                    )
                    .unwrap();
                socket.get_mut().write_all(b"revoked\n").await.unwrap();
                continue;
            }
            let restarting = command == "restart\n";
            if restarting {
                command = "stop\n".into();
            }
            let stopping = command == "stop\n" && !restarting;
            let (next_input, next_output, line) = tokio::task::spawn_blocking(move || {
                input.write_all(command.as_bytes()).unwrap();
                input.flush().unwrap();
                let mut line = String::new();
                if !stopping {
                    output.read_line(&mut line).unwrap();
                }
                (input, output, line)
            })
            .await
            .unwrap();
            input = next_input;
            output = next_output;
            if stopping {
                break;
            }
            if restarting {
                assert!(restarted.is_none());
                assert_eq!(line, "stopped\n");
                let mut next = answer_editor(
                    &restart_project,
                    &restart_root,
                    fault,
                    port,
                    true,
                    interaction,
                );
                input = next.0.stdin.take().unwrap();
                let mut next_output = BufReader::new(next.0.stdout.take().unwrap());
                let (ready, next_output) = tokio::time::timeout(
                    std::time::Duration::from_secs(20),
                    tokio::task::spawn_blocking(move || {
                        let mut ready = String::new();
                        next_output.read_line(&mut ready).unwrap();
                        (ready, next_output)
                    }),
                )
                .await
                .unwrap()
                .unwrap();
                assert_eq!(ready, "restarted\n");
                output = next_output;
                restarted = Some(next);
                socket.get_mut().write_all(b"restarted\n").await.unwrap();
                continue;
            }
            socket.get_mut().write_all(line.as_bytes()).await.unwrap();
        }
        restarted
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
    let android = project.join("android");
    let class = if interaction.starts_with("permission_") {
        "PhonePermissionEndToEndTest"
    } else {
        "PhoneAnswerEndToEndTest"
    };
    let (status, report_ok) = tokio::task::spawn_blocking(move || {
        let result = Command::new(android.join("gradlew"))
            .current_dir(&android)
            .args([
                "--no-daemon",
                "--max-workers=1",
                "-PlouiselmFirebase=false",
                "testDebugUnitTest",
                "--rerun",
                "--tests",
                &format!("dev.louiselm.capture.{class}.{case}"),
            ])
            .env(
                "LOUISELM_E2E_URL",
                format!("https://localhost:{}", address.port()),
            )
            .env("LOUISELM_E2E_RECEIVER", tls.public_key_sha256())
            .env("LOUISELM_E2E_CREDENTIAL", phone.credential)
            .env("LOUISELM_E2E_DEVICE", phone.device_id)
            .env("LOUISELM_E2E_GRANT", grant.grant_id)
            .env("LOUISELM_E2E_ANSWER_PORT", port.to_string())
            .env(
                "LOUISELM_E2E_SUBJECT",
                target["subject_id"].as_str().unwrap(),
            )
            .status()
            .unwrap();
        let report_file = android.join(format!(
            "app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.{class}.xml"
        ));
        let report = std::fs::read_to_string(&report_file).unwrap();
        let reports = android.join("app/build/test-results/answer-acceptance");
        std::fs::create_dir_all(&reports).unwrap();
        std::fs::copy(report_file, reports.join(format!("{case}.xml"))).unwrap();
        let valid = report.contains("tests=\"1\"")
            && report.contains("skipped=\"0\"")
            && report.contains("failures=\"0\"")
            && report.contains("errors=\"0\"")
            && report.contains(case);
        (result, valid)
    })
    .await
    .unwrap();
    let active_controllers = service.controllers.list_after("", 50).unwrap();
    eprintln!(
        "Answer fixture controllers: active={}, initial_still_connected={}",
        active_controllers.len(),
        active_controllers.contains(&initial_controller)
    );
    std::fs::copy(
        &trace,
        project
            .join("android/app/build/test-results/answer-acceptance")
            .join(format!("{case}.acp.jsonl")),
    )
    .unwrap();
    assert!(
        status.success() && report_ok,
        "Android {case} failed or was skipped; inspect its report and ACP transcript"
    );
    // Snapshot before disposal, which may itself cancel an outstanding question.
    let frames: Vec<Value> = std::fs::read_to_string(&trace)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    let expected_prompts = if case == "cancelledCardCannotAnswerReusedRequestId" {
        2
    } else {
        1
    };
    assert_eq!(
        frames
            .iter()
            .filter(|frame| frame["method"] == "session/prompt")
            .count(),
        expected_prompts,
        "unexpected extra Session prompt"
    );
    let replies: Vec<_> = frames
        .iter()
        .filter(|frame| frame.get("method").is_none())
        .collect();
    let expected = match case {
        "rejectPermissionLast" | "rejectPermissionFirst" => {
            Some(serde_json::json!({"outcome":{"outcome":"selected","optionId":"deny-test"}}))
        }
        "phoneFirstAnswerWins"
        | "interruptedReplyReconcilesAfterReopen"
        | "missingOwnerProofRemainsUnknownAfterRestart" => Some(
            serde_json::json!({"outcome":"accepted","answers":{"Which QA color?":["Blue"]},
            "annotations":{"Which QA color?":{"preview":"QA preview: blue"}}}),
        ),
        "desktopFirstAnswerWins" => {
            Some(serde_json::json!({"outcome":"accepted","answers":{"Which QA color?":["Green"]}}))
        }
        "phonePlanFeedbackWins" => {
            Some(serde_json::json!({"outcome":"cancelled","feedback":"Please revise step two"}))
        }
        "desktopPlanWins" => Some(serde_json::json!({"outcome":"approved"})),
        "phoneQuestionSetWins" => Some(serde_json::json!({"outcome":"accepted",
            "answers":{"Which QA color?":["Blue"],"Which QA shapes?":["Circle","Square"],"Which QA note?":["Other"]},
            "annotations":{"Which QA color?":{"preview":"QA preview: blue"},"Which QA note?":{"notes":"Extra"}}})),
        "desktopQuestionSetWins" => Some(serde_json::json!({"outcome":"accepted",
            "answers":{"Which QA color?":["Green"],"Which QA shapes?":["Circle"]}})),
        "phonePartialQuestionWins" => Some(serde_json::json!({"outcome":"chat_about_this",
            "partial_answers":{"Which QA color?":"Blue","Which QA shapes?":"Circle, Square","Which QA note?":"Other"}})),
        "phoneCancelQuestionWins" => Some(serde_json::json!({"outcome":"cancelled"})),
        "cancelledCardCannotAnswerReusedRequestId"
        | "staleTargetAfterEditorRestartCannotAnswer" => {
            Some(serde_json::json!({"outcome":"cancelled"}))
        }
        "readOnlyQuestionCannotBeAnswered"
        | "missingReadCannotRevealQuestion"
        | "revokedGrantCannotAnswer"
        | "cutoffRacingAnswerCannotReachAgent"
        | "expiredPeriodCannotAnswer" => None,
        _ => panic!("unknown fixture case"),
    };
    let expected_replies: Vec<_> = expected
        .into_iter()
        .map(|result| serde_json::json!({"jsonrpc":"2.0","id":1001,"result":result}))
        .collect();
    assert_eq!(
        replies,
        expected_replies.iter().collect::<Vec<_>>(),
        "unexpected response to the original reverse request"
    );
    let mut stop = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .unwrap();
    stop.write_all(b"stop\n").await.unwrap();
    let restarted = control.await.unwrap();
    if let Some(mut restarted) = restarted {
        assert!(
            tokio::task::spawn_blocking(move || restarted.0.wait().unwrap())
                .await
                .unwrap()
                .success()
        );
    }
    assert!(
        tokio::task::spawn_blocking(move || child.0.wait().unwrap())
            .await
            .unwrap()
            .success()
    );
    https.abort();
    controller_task.abort();
    if !fault.is_empty() {
        let report = std::fs::read_to_string(root.path().join("owner-report.log")).unwrap();
        assert_eq!(
            report
                .lines()
                .filter(|line| *line == "owner identity begun")
                .count(),
            1
        );
        let expected = if fault == "unknown" {
            "accepted report refused"
        } else {
            "cutoff completed"
        };
        assert!(report.lines().any(|line| line == expected));
    }
}
