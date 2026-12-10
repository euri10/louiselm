#![allow(clippy::unwrap_used, reason = "test fixtures and assertions")]

use super::{ControllerEntry, ControllerRegistry, ControllerSocket, Registration};
use std::{io::Write, os::unix::net::UnixStream, sync::Arc};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

async fn attach(
    path: &std::path::Path,
    token: &str,
) -> (tokio::net::UnixStream, serde_json::Value) {
    let mut peer = tokio::net::UnixStream::connect(path).await.unwrap();
    peer.write_all(
        format!(
            "{}\n",
            serde_json::json!({"v":1,"type":"attach","capability":token})
        )
        .as_bytes(),
    )
    .await
    .unwrap();
    let mut response = String::new();
    BufReader::new(&mut peer)
        .read_line(&mut response)
        .await
        .unwrap();
    (peer, serde_json::from_str(&response).unwrap())
}

async fn register_write(
    path: &std::path::Path,
    token: &str,
    generation: &str,
    registry: &Arc<ControllerRegistry>,
) -> (tokio::net::UnixStream, String) {
    let mut peer = tokio::net::UnixStream::connect(path).await.unwrap();
    peer.write_all(
        format!(
            "{}\n",
            serde_json::json!({"v":1,"type":"attach_write","capability":token})
        )
        .as_bytes(),
    )
    .await
    .unwrap();
    let mut line = String::new();
    BufReader::new(&mut peer)
        .read_line(&mut line)
        .await
        .unwrap();
    let offer: serde_json::Value = serde_json::from_str(&line).unwrap();
    assert_eq!(offer["type"], "registration_offer");
    assert_eq!(offer["generation"], generation);
    let id = offer["controller_id"].as_str().unwrap().to_owned();
    let waiting = tokio::spawn({
        let registry = Arc::clone(registry);
        async move {
            registry
                .wait_for_write_capable(std::time::Duration::from_secs(2))
                .await
        }
    });
    assert_eq!(
        registry
            .dispatch(&id, br#"{"type":"send_prompt"}"#.to_vec())
            .await,
        Err(super::super::authority::Refusal::Unavailable)
    );
    let nonce = "12".repeat(16);
    peer.write_all(
        format!(
            "{}\n",
            serde_json::json!({"v":1,"type":"register","controller_id":id,"nonce":nonce})
        )
        .as_bytes(),
    )
    .await
    .unwrap();
    line.clear();
    BufReader::new(&mut peer)
        .read_line(&mut line)
        .await
        .unwrap();
    let registered: serde_json::Value = serde_json::from_str(&line).unwrap();
    assert_eq!(registered["type"], "registered");
    assert_eq!(registered["nonce"], nonce);
    assert!(waiting.await.unwrap());
    assert!(
        registry
            .attached
            .lock()
            .unwrap()
            .get(&id)
            .unwrap()
            .gate_capable
    );
    (peer, id)
}

async fn admin_request(path: std::path::PathBuf, request: serde_json::Value) -> serde_json::Value {
    let mut peer = tokio::net::UnixStream::connect(path).await.unwrap();
    peer.write_all(format!("{request}\n").as_bytes())
        .await
        .unwrap();
    let mut response = String::new();
    BufReader::new(&mut peer)
        .read_line(&mut response)
        .await
        .unwrap();
    serde_json::from_str(&response).unwrap()
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "The test keeps registration, distinct gates, and cutoff on one connection."
)]
async fn write_registration_binds_a_fresh_socket_and_cutoff() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, owner) = super::super::barrier::receiver_fixture(root.path());
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(ControllerRegistry::new(Some((generation.clone(), owner))));
    let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let (mut peer, id) = register_write(&path, &token, &generation, &registry).await;
    let mut line = String::new();
    let operation = "34".repeat(16);
    let gate = "56".repeat(16);
    let commit = serde_json::json!({"v":2,"type":"action_commit","controller_id":id,
        "operation_id":operation,"gate_id":gate,"remaining_ms":5000});
    assert_eq!(
        registry
            .dispatch(&id, serde_json::to_vec(&commit).unwrap())
            .await,
        Err(super::super::authority::Refusal::Unavailable)
    );
    assert_eq!(
        registry.register_gate(&id, &operation, &gate, |_, _| Ok(4500)),
        Ok(4500)
    );
    let delivery = tokio::spawn({
        let registry = Arc::clone(&registry);
        let id = id.clone();
        async move {
            registry
                .dispatch(&id, serde_json::to_vec(&commit).unwrap())
                .await
        }
    });
    line.clear();
    BufReader::new(&mut peer)
        .read_line(&mut line)
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&line).unwrap()["type"],
        "action_commit"
    );
    let witness = serde_json::json!({"v":2,"type":"gate_use","controller_id":id,
        "operation_id":operation,"gate_id":gate});
    peer.write_all(format!("{witness}\n{{\"v\":1,\"type\":\"action_result\"}}\n").as_bytes())
        .await
        .unwrap();
    assert_eq!(
        delivery.await.unwrap().unwrap(),
        br#"{"v":1,"type":"action_result"}"#
    );
    assert_eq!(
        registry.register_gate(&id, &operation, &gate, |_, _| Ok(())),
        Err(super::super::authority::Refusal::Unavailable)
    );
    let queued_entry = "78".repeat(16);
    let queued_gate = "9a".repeat(16);
    let queued = serde_json::json!({"v":2,"type":"queued_commit","controller_id":id,
        "subject_id":"ab".repeat(16),"operation_id":queued_entry,"gate_id":queued_gate,
        "remaining_ms":5000,"grant_id":"cd".repeat(16),"grant_revision":1,
        "receiver_identity":"ef".repeat(32)});
    assert_eq!(
        registry
            .dispatch(&id, serde_json::to_vec(&queued).unwrap())
            .await,
        Err(super::super::authority::Refusal::Unavailable)
    );
    registry
        .register_gate(&id, &queued_entry, &queued_gate, |_, _| Ok(()))
        .unwrap();
    let delivery = tokio::spawn({
        let registry = Arc::clone(&registry);
        let id = id.clone();
        async move {
            registry
                .dispatch(&id, serde_json::to_vec(&queued).unwrap())
                .await
        }
    });
    line.clear();
    BufReader::new(&mut peer)
        .read_line(&mut line)
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&line).unwrap()["type"],
        "queued_commit"
    );
    let witness = serde_json::json!({"v":2,"type":"gate_use","controller_id":id,
        "operation_id":queued_entry,"gate_id":queued_gate});
    peer.write_all(format!("{witness}\n{{\"v\":1,\"type\":\"queued_dispatched\"}}\n").as_bytes())
        .await
        .unwrap();
    assert_eq!(
        delivery.await.unwrap().unwrap(),
        br#"{"v":1,"type":"queued_dispatched"}"#
    );
    registry.replace_period_if(|| Ok(false), || Ok(())).unwrap();
    assert!(registry.write_capable(&id));
    registry.replace_period_if(|| Ok(true), || Ok(())).unwrap();
    assert!(
        !registry
            .wait_for_write_capable(std::time::Duration::from_millis(20))
            .await
    );
    assert_eq!(
        peer.write_all(b"later\n").await.unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    task.abort();
    let _ = task.await;
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "The test follows both authority cutoffs across actual gate registration and delivery."
)]
async fn queued_grant_gate_is_cut_before_disable_and_forget() {
    use super::super::authority::{Authority, Scope};
    use super::super::barrier_log::CutoffKind;
    use crate::PairingRegistry;
    use std::time::Instant;

    for forget in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let (receiver, generation, owner) = super::super::barrier::receiver_fixture(root.path());
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let offer = pairing
            .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
        let authority =
            Arc::new(Authority::open(&root.path().join("phone/grants"), &receiver).unwrap());
        let fixture: serde_json::Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
        let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
        let now = Instant::now();
        let enrollment = authority.start(&phone.device_id, now, 1_000).unwrap();
        authority
            .submit(
                &phone.device_id,
                &enrollment.enrollment_id,
                &enrollment.matching_code,
                key,
                read_key,
                now,
            )
            .unwrap();
        let grant = authority
            .approve(
                &phone.device_id,
                &enrollment.enrollment_id,
                key,
                read_key,
                Scope {
                    projects: vec![root.path().to_str().unwrap().into()],
                    agents: vec!["codex".into()],
                    groups: vec!["operate_sessions".into()],
                },
                &[],
                now,
            )
            .unwrap();
        let path = root.path().join("controller.sock");
        let capability = root.path().join("operator-capability");
        let registry = Arc::new(ControllerRegistry::new(Some((generation.clone(), owner))));
        let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
            .await
            .unwrap();
        let token = std::fs::read_to_string(&capability).unwrap();
        let task = tokio::spawn(server.serve());
        let admin_path = root.path().join("admin.sock");
        let admin = super::AdminSocket::bind(
            &admin_path,
            &capability,
            authority.clone(),
            pairing.clone(),
            registry.clone(),
        )
        .await
        .unwrap();
        let admin_task = tokio::spawn(admin.serve());
        let (mut peer, controller_id) = register_write(&path, &token, &generation, &registry).await;
        let command = |entry: &str| {
            serde_json::json!({"v":1,"type":"dispatch_queued",
            "capability":token,"controller_id":controller_id,"subject_id":"11".repeat(16),
            "entry_id":entry.repeat(16),"grant_id":grant.grant_id,"grant_revision":grant.grant_revision,
            "receiver_identity":receiver,"project":root.path().to_str().unwrap(),"agent":"codex"})
        };
        let mut forged = command("12");
        forged["capability"] = "forged".into();
        assert_eq!(
            admin_request(admin_path.clone(), forged).await["code"],
            "unauthenticated"
        );
        let first = tokio::spawn(admin_request(admin_path.clone(), command("12")));
        let mut line = String::new();
        BufReader::new(&mut peer)
            .read_line(&mut line)
            .await
            .unwrap();
        let commit: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(commit["type"], "queued_commit");
        let parallel = tokio::spawn(admin_request(admin_path.clone(), command("14")));
        let witness = serde_json::json!({"v":2,"type":"gate_use","controller_id":controller_id,
            "operation_id":"12".repeat(16),"gate_id":commit["gate_id"]});
        let result =
            serde_json::json!({"v":1,"type":"queued_dispatched","operation_id":"12".repeat(16)});
        peer.write_all(format!("{witness}\n{result}\n").as_bytes())
            .await
            .unwrap();
        assert_eq!(first.await.unwrap(), result);
        line.clear();
        BufReader::new(&mut peer)
            .read_line(&mut line)
            .await
            .unwrap();
        let parallel_commit: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(parallel_commit["operation_id"], "14".repeat(16));
        let parallel_witness = serde_json::json!({"v":2,"type":"gate_use","controller_id":controller_id,
            "operation_id":"14".repeat(16),"gate_id":parallel_commit["gate_id"]});
        let parallel_result =
            serde_json::json!({"v":1,"type":"queued_dispatched","operation_id":"14".repeat(16)});
        peer.write_all(format!("{parallel_witness}\n{parallel_result}\n").as_bytes())
            .await
            .unwrap();
        assert_eq!(parallel.await.unwrap(), parallel_result);

        let second = tokio::spawn(admin_request(admin_path, command("13")));
        line.clear();
        BufReader::new(&mut peer)
            .read_line(&mut line)
            .await
            .unwrap();
        let commit: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(commit["type"], "queued_commit");
        registry
            .cutoff(
                if forget {
                    CutoffKind::Forget
                } else {
                    CutoffKind::Disable
                },
                &phone.device_id,
                || {
                    if forget {
                        authority.forget(&pairing, &phone.device_id)
                    } else {
                        authority.disable(&phone.device_id)
                    }
                },
            )
            .unwrap();
        assert_eq!(
            peer.write_all(b"late witness\n").await.unwrap_err().kind(),
            std::io::ErrorKind::BrokenPipe
        );
        let outcome = second.await.unwrap();
        assert_eq!(outcome["type"], "error");
        assert!(outcome["code"] == "unavailable" || outcome["code"] == "stale_subject");
        assert_eq!(
            authority.authorize_queued(
                &pairing,
                &grant.grant_id,
                grant.grant_revision,
                &receiver,
                root.path(),
                "codex"
            ),
            Err(super::super::authority::Refusal::Revoked)
        );
        task.abort();
        admin_task.abort();
        let _ = task.await;
        let _ = admin_task.await;
    }
}

#[test]
fn aborting_one_prepared_controller_cuts_only_its_socket() {
    let registry = ControllerRegistry::default();
    let mut owners = Vec::new();
    for name in ["01", "02"] {
        let (owner, receiver) = UnixStream::pair().unwrap();
        let (sender, _responses) = tokio::sync::mpsc::channel(1);
        registry.attached.lock().unwrap().insert(
            name.repeat(16),
            ControllerEntry {
                sender: Some(sender),
                socket: Some(receiver),
                gate_capable: true,
                gate: None,
                used_gates: std::collections::BTreeSet::new(),
                pending_gates: std::collections::BTreeSet::new(),
            },
        );
        owners.push(owner);
    }
    registry.cut_controller(&"01".repeat(16)).unwrap();
    assert_eq!(
        owners[0].write(b"gate").unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    assert_eq!(owners[1].write(b"gate").unwrap(), 4);
}

#[test]
fn gate_registration_is_excluded_from_durable_revocation() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, barrier) = super::super::barrier::receiver_fixture(root.path());
    let registry = Arc::new(ControllerRegistry::new(Some((generation, barrier))));
    let (mut owner, socket) = UnixStream::pair().unwrap();
    let (sender, _requests) = tokio::sync::mpsc::channel(1);
    let id = "01".repeat(16);
    registry.attached.lock().unwrap().insert(
        id.clone(),
        ControllerEntry {
            sender: Some(sender),
            socket: Some(socket),
            gate_capable: true,
            gate: None,
            used_gates: std::collections::BTreeSet::new(),
            pending_gates: std::collections::BTreeSet::new(),
        },
    );
    let (inside, entered) = std::sync::mpsc::channel();
    let (continue_registration, resume) = std::sync::mpsc::channel();
    let registration = std::thread::spawn({
        let registry = Arc::clone(&registry);
        let id = id.clone();
        move || {
            registry.register_gate(&id, &"02".repeat(16), &"03".repeat(16), |_, _| {
                inside.send(()).unwrap();
                resume.recv().unwrap();
                Ok(())
            })
        }
    });
    entered.recv().unwrap();
    let (done, completed) = std::sync::mpsc::channel();
    let cutoff = std::thread::spawn({
        let registry = Arc::clone(&registry);
        move || {
            let result = registry.cutoff(
                super::super::barrier_log::CutoffKind::Disable,
                "11111111-1111-4111-8111-111111111111",
                || Ok(()),
            );
            done.send(result).unwrap();
        }
    });
    assert!(
        completed
            .recv_timeout(std::time::Duration::from_millis(50))
            .is_err()
    );
    continue_registration.send(()).unwrap();
    assert_eq!(registration.join().unwrap(), Ok(()));
    assert_eq!(
        completed
            .recv_timeout(std::time::Duration::from_secs(3))
            .unwrap(),
        Ok(())
    );
    cutoff.join().unwrap();
    assert_eq!(
        owner.write(b"gate").unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    let mut checked = false;
    assert_eq!(
        registry.register_gate(&id, &"04".repeat(16), &"05".repeat(16), |_, _| {
            checked = true;
            Ok(())
        }),
        Err(super::super::authority::Refusal::Unavailable)
    );
    assert!(!checked);
}

#[test]
fn gate_authorization_does_not_hold_the_controller_lock() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, barrier) = super::super::barrier::receiver_fixture(root.path());
    let registry = Arc::new(ControllerRegistry::new(Some((generation, barrier))));
    let (_owner, socket) = UnixStream::pair().unwrap();
    let (sender, _requests) = tokio::sync::mpsc::channel(1);
    let id = "01".repeat(16);
    registry.attached.lock().unwrap().insert(
        id.clone(),
        ControllerEntry {
            sender: Some(sender),
            socket: Some(socket),
            gate_capable: true,
            gate: None,
            used_gates: std::collections::BTreeSet::new(),
            pending_gates: std::collections::BTreeSet::new(),
        },
    );
    let (finished, received) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let result = registry.register_gate(&id, &"02".repeat(16), &"03".repeat(16), |_, _| {
            assert!(registry.contains(&id));
            Ok(())
        });
        finished.send(result).unwrap();
    });
    assert_eq!(
        received
            .recv_timeout(std::time::Duration::from_secs(2))
            .unwrap(),
        Ok(())
    );
}

#[test]
fn gate_authorization_cannot_move_to_a_replacement_connection() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, barrier) = super::super::barrier::receiver_fixture(root.path());
    let registry = ControllerRegistry::new(Some((generation, barrier)));
    let (_first, old) = UnixStream::pair().unwrap();
    let (sender, _requests) = tokio::sync::mpsc::channel(1);
    let id = "01".repeat(16);
    registry.attached.lock().unwrap().insert(
        id.clone(),
        ControllerEntry {
            sender: Some(sender),
            socket: Some(old),
            gate_capable: true,
            gate: None,
            used_gates: std::collections::BTreeSet::new(),
            pending_gates: std::collections::BTreeSet::new(),
        },
    );
    let (_second, replacement) = UnixStream::pair().unwrap();
    let (replacement_sender, _requests) = tokio::sync::mpsc::channel(1);
    let result = registry.register_gate(&id, &"02".repeat(16), &"03".repeat(16), |_, _| {
        registry.attached.lock().unwrap().insert(
            id.clone(),
            ControllerEntry {
                sender: Some(replacement_sender),
                socket: Some(replacement),
                gate_capable: true,
                gate: None,
                used_gates: std::collections::BTreeSet::new(),
                pending_gates: std::collections::BTreeSet::new(),
            },
        );
        Ok(())
    });
    assert_eq!(result, Err(super::super::authority::Refusal::Unavailable));
    assert!(
        registry
            .attached
            .lock()
            .unwrap()
            .get(&id)
            .unwrap()
            .gate
            .is_none()
    );
}

#[tokio::test]
async fn ordinary_service_reads_and_reconnects_after_shutdown() {
    let root = tempfile::tempdir().unwrap();
    let pairing = Arc::new(crate::PairingRegistry::open(root.path().join("pairing")).unwrap());
    // This capture-only fixture has no separately provisioned managed authority.
    let service = super::super::Service::open(
        &root.path().join("phone-control/grants"),
        &"02".repeat(32),
        pairing,
    )
    .unwrap();
    let admin = root.path().join("admin.sock");
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let sockets = service.bind(&admin, &path, &capability).await.unwrap();
    let competing = service
        .bind(&admin, &path, &capability)
        .await
        .err()
        .unwrap();
    assert_eq!(competing.kind(), std::io::ErrorKind::AddrInUse);
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(sockets.serve());
    let (first, second) = tokio::join!(attach(&path, &token), attach(&path, &token));
    let (mut first, first_reply) = first;
    let (mut second, second_reply) = second;
    let first_id = first_reply["controller_id"].as_str().unwrap();
    let second_id = second_reply["controller_id"].as_str().unwrap();
    assert_eq!(first_reply["type"], "attached");
    assert_eq!(second_reply["type"], "attached");
    assert_ne!(first_id, second_id);
    let read = tokio::spawn({
        let registry = Arc::clone(&service.controllers);
        let id = first_id.to_owned();
        async move {
            registry
                .dispatch(&id, br#"{"type":"read_session"}"#.to_vec())
                .await
        }
    });
    let mut frame = String::new();
    BufReader::new(&mut first)
        .read_line(&mut frame)
        .await
        .unwrap();
    assert_eq!(frame, "{\"type\":\"read_session\"}\n");
    first.write_all(b"read response\n").await.unwrap();
    assert_eq!(read.await.unwrap().unwrap(), b"read response");
    for id in [first_id, second_id] {
        assert!(service.controllers.contains(id));
        for kind in ["send_prompt", "answer_question", "action_commit"] {
            let frame = serde_json::to_vec(&serde_json::json!({"type":kind})).unwrap();
            assert_eq!(
                service.controllers.dispatch(id, frame).await,
                Err(super::super::authority::Refusal::Unavailable)
            );
        }
    }
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    for peer in [&mut first, &mut second] {
        let mut byte = [0];
        let count = tokio::time::timeout(std::time::Duration::from_secs(2), peer.read(&mut byte))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(count, 0);
    }
    assert!(!service.controllers.contains(first_id));
    assert!(!service.controllers.contains(second_id));
    let sockets = service.bind(&admin, &path, &capability).await.unwrap();
    let task = tokio::spawn(sockets.serve());
    let (_peer, reply) = attach(&path, &token).await;
    assert_eq!(reply["type"], "attached");
    assert_ne!(reply["controller_id"], first_id);
    assert_ne!(reply["controller_id"], second_id);
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
}

#[tokio::test]
async fn service_without_registrar_retains_reads_and_refuses_send() {
    let root = tempfile::tempdir().unwrap();
    let pairing = Arc::new(crate::PairingRegistry::open(root.path().join("pairing")).unwrap());
    let service = super::super::Service::open_without_registrar(
        &root.path().join("phone-control/grants"),
        &"02".repeat(32),
        pairing,
    )
    .unwrap();
    assert!(service.controllers.barrier.is_none());
    let admin = root.path().join("admin.sock");
    let socket = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let sockets = service.bind(&admin, &socket, &capability).await.unwrap();
    let token = std::fs::read_to_string(capability).unwrap();
    let task = tokio::spawn(sockets.serve());
    let (mut peer, reply) = attach(&socket, &token).await;
    let id = reply["controller_id"].as_str().unwrap().to_owned();
    let read = tokio::spawn({
        let controllers = Arc::clone(&service.controllers);
        let id = id.clone();
        async move {
            controllers
                .dispatch(&id, br#"{"type":"read_session"}"#.to_vec())
                .await
        }
    });
    let mut frame = String::new();
    BufReader::new(&mut peer)
        .read_line(&mut frame)
        .await
        .unwrap();
    assert_eq!(frame, "{\"type\":\"read_session\"}\n");
    peer.write_all(b"read response\n").await.unwrap();
    assert_eq!(read.await.unwrap().unwrap(), b"read response");
    for kind in ["send_prompt", "answer_question", "action_commit"] {
        let frame = serde_json::to_vec(&serde_json::json!({"type":kind})).unwrap();
        assert_eq!(
            service.controllers.dispatch(&id, frame).await,
            Err(super::super::authority::Refusal::Unavailable)
        );
    }
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
}

#[tokio::test]
async fn receiver_barrier_outlives_a_controller_and_the_server_until_last_registry_owner() {
    let root = tempfile::tempdir().unwrap();
    // The fixture supplies a bound barrier; it makes no host or origin claim.
    let (receiver_id, generation, receiver) = super::super::barrier::receiver_fixture(root.path());
    let binding = super::super::barrier::BarrierBinding {
        anchor: crate::phone_lock::FileIdentity::at(
            &root.path().join("phone-admission-barrier.json"),
        )
        .unwrap(),
        lock: crate::phone_lock::FileIdentity::at(
            &root.path().join("phone-admission-barrier.lock"),
        )
        .unwrap(),
        lock_nonce: "ab".repeat(16),
        registrar: crate::phone_lock::FileIdentity::at(
            &root.path().join("phone-admission-registrar.lock"),
        )
        .unwrap(),
        registrar_nonce: "cd".repeat(16),
        cutoff: crate::phone_lock::FileIdentity::at(
            &root.path().join("phone-admission-cutoff.json"),
        )
        .unwrap(),
        cutoff_nonce: "ef".repeat(16),
    };
    let next =
        super::super::barrier::Barrier::existing(root.path(), &receiver_id, binding).unwrap();
    let registry = Arc::new(ControllerRegistry::new(Some((
        generation.clone(),
        receiver,
    ))));
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let (mut peer, reply) = attach(&path, &token).await;
    let id = reply["controller_id"].as_str().unwrap();
    assert_eq!(
        next.clone().receiver(&generation).err().unwrap().kind(),
        std::io::ErrorKind::WouldBlock
    );
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    let mut byte = [0];
    assert_eq!(
        tokio::time::timeout(std::time::Duration::from_secs(2), peer.read(&mut byte))
            .await
            .unwrap()
            .unwrap(),
        0
    );
    assert!(!registry.contains(id));
    assert_eq!(
        next.clone().receiver(&generation).err().unwrap().kind(),
        std::io::ErrorKind::WouldBlock
    );
    drop(registry);
    let replacement_receiver = tokio::time::timeout(std::time::Duration::from_secs(2), async {
        loop {
            match next.clone().receiver(&generation) {
                Ok(receiver) => break Ok(receiver),
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    tokio::task::yield_now().await;
                }
                Err(error) => break Err(error),
            }
        }
    })
    .await
    .unwrap()
    .unwrap();
    drop(replacement_receiver);
}

#[test]
#[allow(clippy::unwrap_used, reason = "test fixtures and assertions")]
fn detach_shuts_the_original_connection_before_discarding_it() {
    let (mut owner, receiver) = UnixStream::pair().unwrap();
    let duplicate = receiver.try_clone().unwrap();
    let registry = Arc::new(ControllerRegistry::default());
    let id = "01".repeat(16);
    let (sender, _responses) = tokio::sync::mpsc::channel(1);
    registry.attached.lock().unwrap().insert(
        id.clone(),
        ControllerEntry {
            sender: Some(sender),
            socket: Some(receiver),
            gate_capable: false,
            gate: None,
            used_gates: std::collections::BTreeSet::new(),
            pending_gates: std::collections::BTreeSet::new(),
        },
    );
    let registration = Registration {
        registry: Arc::clone(&registry),
        id: id.clone(),
    };
    drop(registration);
    assert!(!registry.contains(&id));
    assert_eq!(
        owner.write(b"gate").unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    assert!(duplicate.peer_addr().is_ok());
}

#[test]
#[allow(clippy::unwrap_used, reason = "test fixtures and assertions")]
fn invalidation_cuts_all_active_controller_connections() {
    let registry = ControllerRegistry::default();
    let mut peers = Vec::new();
    for byte in ["01", "02"] {
        let (owner, receiver) = UnixStream::pair().unwrap();
        let (sender, _responses) = tokio::sync::mpsc::channel(1);
        registry.attached.lock().unwrap().insert(
            byte.repeat(16),
            ControllerEntry {
                sender: Some(sender),
                socket: Some(receiver),
                gate_capable: false,
                gate: None,
                used_gates: std::collections::BTreeSet::new(),
                pending_gates: std::collections::BTreeSet::new(),
            },
        );
        peers.push(owner);
    }
    registry.cut_all().unwrap();
    for mut peer in peers {
        assert_eq!(
            peer.write(b"gate").unwrap_err().kind(),
            std::io::ErrorKind::BrokenPipe
        );
    }
}

#[test]
#[allow(clippy::unwrap_used, reason = "test fixtures and assertions")]
fn failed_shutdown_refuses_dispatch_but_retains_the_handle_for_retry() {
    // A non-socket descriptor injects ENOTSOCK without unsafe code.
    let socket = UnixStream::from(std::os::fd::OwnedFd::from(tempfile::tempfile().unwrap()));
    let (sender, _responses) = tokio::sync::mpsc::channel(1);
    let mut entry = ControllerEntry {
        sender: Some(sender),
        socket: Some(socket),
        gate_capable: false,
        gate: None,
        used_gates: std::collections::BTreeSet::new(),
        pending_gates: std::collections::BTreeSet::new(),
    };
    assert!(entry.cut().is_err());
    assert!(entry.sender.is_none());
    assert!(entry.socket.is_some());
}

#[test]
#[allow(
    clippy::panic,
    clippy::unwrap_used,
    reason = "test poisoning and assertions"
)]
fn poisoned_registry_still_cuts_the_original_connection() {
    let (mut owner, receiver) = UnixStream::pair().unwrap();
    let registry = Arc::new(ControllerRegistry::default());
    let id = "01".repeat(16);
    let (sender, _responses) = tokio::sync::mpsc::channel(1);
    registry.attached.lock().unwrap().insert(
        id.clone(),
        ControllerEntry {
            sender: Some(sender),
            socket: Some(receiver),
            gate_capable: false,
            gate: None,
            used_gates: std::collections::BTreeSet::new(),
            pending_gates: std::collections::BTreeSet::new(),
        },
    );
    let registration = Registration {
        registry: Arc::clone(&registry),
        id,
    };
    let poisoning = Arc::clone(&registry);
    assert!(
        std::thread::spawn(move || {
            let _guard = poisoning.attached.lock().unwrap();
            panic!("test registry poison");
        })
        .join()
        .is_err()
    );
    assert!(registry.cut_all().is_err());
    drop(registration);
    assert_eq!(
        owner.write(b"gate").unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
}

#[test]
#[allow(
    clippy::panic,
    clippy::unwrap_used,
    reason = "test poisoning and assertions"
)]
fn detach_still_cuts_a_connection_when_the_registry_is_poisoned() {
    let (mut owner, receiver) = UnixStream::pair().unwrap();
    let registry = Arc::new(ControllerRegistry::default());
    let id = "01".repeat(16);
    let (sender, _responses) = tokio::sync::mpsc::channel(1);
    registry.attached.lock().unwrap().insert(
        id.clone(),
        ControllerEntry {
            sender: Some(sender),
            socket: Some(receiver),
            gate_capable: false,
            gate: None,
            used_gates: std::collections::BTreeSet::new(),
            pending_gates: std::collections::BTreeSet::new(),
        },
    );
    let registration = Registration {
        registry: Arc::clone(&registry),
        id,
    };
    let poisoning = Arc::clone(&registry);
    assert!(
        std::thread::spawn(move || {
            let _guard = poisoning.attached.lock().unwrap();
            panic!("test registry poison");
        })
        .join()
        .is_err()
    );
    drop(registration);
    assert_eq!(
        owner.write(b"gate").unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
}

#[tokio::test]
#[allow(clippy::unwrap_used, reason = "test fixtures and assertions")]
async fn invalidation_shuts_a_real_attached_controller_socket() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(ControllerRegistry::default());
    let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let mut peer = tokio::net::UnixStream::connect(&path).await.unwrap();
    peer.write_all(
        format!(
            "{}\n",
            serde_json::json!({"v":1,"type":"attach","capability":token})
        )
        .as_bytes(),
    )
    .await
    .unwrap();
    let mut response = String::new();
    BufReader::new(&mut peer)
        .read_line(&mut response)
        .await
        .unwrap();
    let attached: serde_json::Value = serde_json::from_str(&response).unwrap();
    let id = attached["controller_id"].as_str().unwrap();
    assert!(registry.contains(id));
    registry.cut_all().unwrap();
    assert!(!registry.contains(id));
    assert_eq!(
        peer.write_all(b"gate\n").await.unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    task.abort();
    let _ = task.await;
}

#[tokio::test]
#[allow(clippy::unwrap_used, reason = "test fixtures and assertions")]
async fn read_registration_and_cutoff_share_the_real_barrier() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, owner) = super::super::barrier::receiver_fixture(root.path());
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(ControllerRegistry::new(Some((generation, owner))));
    let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let (mut first, response) = attach(&path, &token).await;
    let id = response["controller_id"].as_str().unwrap();
    assert!(
        !registry
            .attached
            .lock()
            .unwrap()
            .get(id)
            .unwrap()
            .gate_capable
    );
    registry
        .cutoff(
            super::super::barrier_log::CutoffKind::Disable,
            "11111111-1111-4111-8111-111111111111",
            || {
                std::fs::write(root.path().join("durable-authority"), b"disabled")
                    .map_err(|_| super::super::authority::Refusal::Unavailable)
            },
        )
        .unwrap();
    assert_eq!(
        first.write_all(b"gate\n").await.unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    assert_eq!(
        std::fs::read(root.path().join("durable-authority")).unwrap(),
        b"disabled"
    );
    let (_second, response) = attach(&path, &token).await;
    assert_eq!(response["type"], "attached");
    task.abort();
    let _ = task.await;
}

#[tokio::test]
#[allow(clippy::unwrap_used, reason = "test fixtures and assertions")]
async fn gate_capable_registration_and_authority_invalidation_share_the_real_barrier() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, owner) = super::super::barrier::receiver_fixture(root.path());
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(ControllerRegistry::new(Some((generation, owner))));
    let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let (mut old, response) = attach(&path, &token).await;
    assert_eq!(response["type"], "attached");
    registry
        .invalidate(|| {
            std::fs::write(root.path().join("authority-generation"), b"next")
                .map_err(|_| super::super::authority::Refusal::Unavailable)
        })
        .unwrap();
    assert_eq!(
        old.write_all(b"gate\n").await.unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    assert_eq!(
        std::fs::read(root.path().join("authority-generation")).unwrap(),
        b"next"
    );
    let (_fresh, response) = attach(&path, &token).await;
    assert_eq!(response["type"], "attached");
    task.abort();
    let _ = task.await;
}

#[tokio::test]
async fn period_replacement_preserves_idle_registered_controller_identity() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, owner) = super::super::barrier::receiver_fixture(root.path());
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(ControllerRegistry::new(Some((generation.clone(), owner))));
    let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let (mut peer, id) = register_write(&path, &token, &generation, &registry).await;
    registry.replace_period_if(|| Ok(true), || Ok(())).unwrap();
    assert!(
        registry.write_capable(&id),
        "idle replacement must keep the exact reviewed controller"
    );

    let settled_operation = "56".repeat(16);
    let settled_gate = "78".repeat(16);
    registry
        .register_gate(&id, &settled_operation, &settled_gate, |_, _| Ok(()))
        .unwrap();
    let commit = serde_json::json!({"v":2,"type":"action_commit","controller_id":id,
        "operation_id":settled_operation,"gate_id":settled_gate,"remaining_ms":5000});
    let delivery = tokio::spawn({
        let registry = registry.clone();
        let id = id.clone();
        async move {
            registry
                .dispatch(&id, serde_json::to_vec(&commit).unwrap())
                .await
        }
    });
    let mut line = String::new();
    BufReader::new(&mut peer)
        .read_line(&mut line)
        .await
        .unwrap();
    let witness = serde_json::json!({"v":2,"type":"gate_use","controller_id":id,
        "operation_id":settled_operation,"gate_id":settled_gate});
    let result = serde_json::json!({"v":1,"type":"action_result","operation_id":settled_operation,
        "state":"accepted","code":"","evidence":"12".repeat(32)});
    peer.write_all(format!("{witness}\n{result}\n").as_bytes())
        .await
        .unwrap();
    let bytes = delivery.await.unwrap().unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&bytes).unwrap(),
        result
    );
    registry.settle_gate(&id, &settled_gate).unwrap();
    registry.replace_period_if(|| Ok(true), || Ok(())).unwrap();
    assert!(registry.write_capable(&id));
    assert_eq!(
        registry.register_gate(&id, &settled_operation, &settled_gate, |_, _| Ok(())),
        Err(super::super::authority::Refusal::Unavailable)
    );

    let op = "12".repeat(16);
    let gate = "34".repeat(16);
    registry
        .register_gate(&id, &op, &gate, |_, _| Ok(()))
        .unwrap();
    let commit = serde_json::json!({"v":2,"type":"action_commit","controller_id":id,
        "operation_id":op,"gate_id":gate,"remaining_ms":5000});
    let delivery = tokio::spawn({
        let registry = registry.clone();
        let id = id.clone();
        async move {
            registry
                .dispatch(&id, serde_json::to_vec(&commit).unwrap())
                .await
        }
    });
    let mut line = String::new();
    BufReader::new(&mut peer)
        .read_line(&mut line)
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&line).unwrap()["gate_id"],
        gate
    );
    // The registration slot was consumed, but the native gate has not finished.
    registry.replace_period_if(|| Ok(true), || Ok(())).unwrap();
    assert!(!registry.contains(&id));
    assert!(delivery.await.unwrap().is_err());
    task.abort();
    let _ = task.await;
}

#[tokio::test]
async fn period_replacement_cuts_old_gate_connections_but_keeps_read_attachments() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, owner) = super::super::barrier::receiver_fixture(root.path());
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(ControllerRegistry::new(Some((generation, owner))));
    let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let (_read, read_response) = attach(&path, &token).await;
    let (mut gate, gate_response) = attach(&path, &token).await;
    let read_id = read_response["controller_id"].as_str().unwrap();
    let gate_id = gate_response["controller_id"].as_str().unwrap();
    for kind in ["send_prompt", "answer_question", "action_commit"] {
        let frame = serde_json::to_vec(&serde_json::json!({"type":kind})).unwrap();
        assert_eq!(
            registry.dispatch(read_id, frame).await,
            Err(super::super::authority::Refusal::Unavailable)
        );
    }
    // Model an existing gate-bearing registration; ordinary attach never grants it.
    registry
        .attached
        .lock()
        .unwrap()
        .get_mut(gate_id)
        .unwrap()
        .gate_capable = true;
    registry
        .register_gate(gate_id, &"12".repeat(16), &"34".repeat(16), |_, _| Ok(()))
        .unwrap();
    registry
        .replace_period_if(
            || Ok(true),
            || {
                assert!(!registry.contains(gate_id));
                assert!(registry.contains(read_id));
                Ok(())
            },
        )
        .unwrap();
    assert_eq!(
        gate.write_all(b"gate\n").await.unwrap_err().kind(),
        std::io::ErrorKind::BrokenPipe
    );
    assert!(registry.contains(read_id));
    task.abort();
    let _ = task.await;
}

#[test]
fn period_replacement_refuses_if_an_old_gate_cannot_be_cut() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, owner) = super::super::barrier::receiver_fixture(root.path());
    let registry = ControllerRegistry::new(Some((generation, owner)));
    let socket = UnixStream::from(std::os::fd::OwnedFd::from(tempfile::tempfile().unwrap()));
    let (sender, _responses) = tokio::sync::mpsc::channel(1);
    registry.attached.lock().unwrap().insert(
        "01".repeat(16),
        ControllerEntry {
            sender: Some(sender),
            socket: Some(socket),
            gate_capable: true,
            gate: None,
            used_gates: std::collections::BTreeSet::new(),
            pending_gates: std::collections::BTreeSet::from(["34".repeat(16)]),
        },
    );
    let mut called = false;
    assert_eq!(
        registry.replace_period_if(
            || Ok(true),
            || {
                called = true;
                Ok(())
            }
        ),
        Err(super::super::authority::Refusal::Unavailable)
    );
    assert!(!called);
}

#[test]
fn period_replacement_refuses_a_lost_barrier_before_changing_authority() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, owner) = super::super::barrier::receiver_fixture(root.path());
    let registry = ControllerRegistry::new(Some((generation, owner)));
    std::fs::rename(
        root.path().join("phone-admission-barrier.json"),
        root.path().join("old-anchor"),
    )
    .unwrap();
    let mut called = false;
    assert_eq!(
        registry.replace_period_if(
            || Ok(true),
            || {
                called = true;
                Ok(())
            }
        ),
        Err(super::super::authority::Refusal::Unavailable)
    );
    assert!(!called);
}

#[test]
fn missing_barrier_refuses_authority_invalidation_without_running_it() {
    let registry = ControllerRegistry::new(None);
    let mut called = false;
    assert_eq!(
        registry.invalidate(|| {
            called = true;
            Ok(())
        }),
        Err(super::super::authority::Refusal::Unavailable)
    );
    assert!(!called);
}

#[tokio::test]
#[allow(clippy::unwrap_used, reason = "test fixtures and assertions")]
async fn failed_storage_keeps_new_gate_capable_registrations_closed() {
    let root = tempfile::tempdir().unwrap();
    let (_, generation, owner) = super::super::barrier::receiver_fixture(root.path());
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(ControllerRegistry::new(Some((generation, owner))));
    let server = ControllerSocket::bind(&path, &capability, Arc::clone(&registry))
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    assert_eq!(
        registry.cutoff(
            super::super::barrier_log::CutoffKind::Forget,
            "11111111-1111-4111-8111-111111111111",
            || Err::<(), _>(super::super::authority::Refusal::Unavailable),
        ),
        Err(super::super::authority::Refusal::Unavailable)
    );
    let (_peer, response) = attach(&path, &token).await;
    assert_eq!(response["type"], "error");
    assert_eq!(response["code"], "unavailable");
    assert!(registry.attached.lock().unwrap().is_empty());
    task.abort();
    let _ = task.await;
}
