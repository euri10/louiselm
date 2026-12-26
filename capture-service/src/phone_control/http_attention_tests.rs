//! Signed, scoped Attention dismissal across the receiver boundary.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "test fixtures"
)]

use std::{fs, os::unix::fs::PermissionsExt, sync::Arc};

use aws_lc_rs::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::super::{Service, authority::StoredGrant, fixed, prefix};
use super::tests::{history_grant, post, read_grant, unhex};
use crate::{
    AttentionDraft, AttentionKind, AttentionStore, AttentionSubjectKind, PairingRegistry,
    hex::lower_hex,
};

#[test]
fn fifty_seen_receipts_fit_the_bounded_signed_payload() {
    let mut payload = vec![1_u8, 50];
    for index in 1_u128..=50 {
        payload.extend(uuid::Uuid::from_u128(index).as_bytes());
        payload.extend([2_u8; 16]);
        payload.extend([3_u8; 16]);
        payload.extend([4_u8; 32]);
    }
    let request = super::super::Request {
        grant_id: "01".repeat(16),
        grant_revision: 1,
        period_id: "02".repeat(16),
        receiver_identity: "03".repeat(32),
        controller_id: "00".repeat(16),
        subject_id: "00".repeat(16),
        action: 88,
        payload: lower_hex(&payload),
        payload_hash: "04".repeat(32),
        operation_id: "05".repeat(16),
        expected_revision: 1,
        interaction: 1,
        signature: "3006020101020101".into(),
    };
    assert_eq!(
        super::super::attention_seen_query(&request).unwrap().len(),
        50
    );
}

fn signed_dismiss(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    generation: u64,
    operation: u128,
    target: Option<&str>,
) -> Value {
    let payload = match target {
        None => vec![2_u8],
        Some(id) => [&[1_u8][..], uuid::Uuid::parse_str(id).unwrap().as_bytes()].concat(),
    };
    signed_action(fixture, grant, period, generation, operation, 86, &payload)
}

fn signed_action(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    generation: u64,
    operation: u128,
    action: u8,
    payload: &[u8],
) -> Value {
    let digest = lower_hex(&Sha256::digest(payload));
    let zero = "00".repeat(16);
    let operation = format!("{operation:032x}");
    let mut bytes = prefix(2);
    bytes.extend(fixed::<16>(&grant.grant_id).unwrap());
    bytes.extend(grant.grant_revision.to_be_bytes());
    bytes.extend(fixed::<16>(period).unwrap());
    bytes.extend(fixed::<32>(&grant.receiver_identity).unwrap());
    bytes.extend([0_u8; 16]);
    bytes.extend([0_u8; 16]);
    bytes.push(action);
    bytes.extend(fixed::<32>(&digest).unwrap());
    bytes.extend(fixed::<16>(&operation).unwrap());
    bytes.extend(generation.to_be_bytes());
    let interaction = u8::from(action != 90 || payload.first() != Some(&2));
    bytes.push(interaction);
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    let signature = key.sign(&SystemRandom::new(), &bytes).unwrap();
    json!({"v":1,"type":"request","request":{
        "grant_id":grant.grant_id,"grant_revision":grant.grant_revision,"period_id":period,
        "receiver_identity":grant.receiver_identity,"controller_id":zero,"subject_id":zero,
        "action":action,"payload":lower_hex(payload),"payload_hash":digest,"operation_id":operation,
        "expected_revision":generation,"interaction":interaction,"signature":lower_hex(signature.as_ref())
    }})
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "Exercise the complete signed read and receipt flow"
)]
async fn recorded_answers_require_scope_and_are_cleared_only_after_an_unchanged_seen_receipt() {
    const ID: &str = "11111111-2222-4333-8444-555555555555";
    const OP: &str = "8ffc0e0c-2d0b-41c2-acc5-3adb34f2efce";
    let root = tempfile::tempdir().unwrap();
    let project_root = root.path().join("approved");
    let project = project_root.join("project");
    let history = root.path().join("history");
    let sessions = history.join("sessions").join(ID);
    let connections = history.join("connections");
    fs::create_dir_all(&project).unwrap();
    fs::create_dir_all(&sessions).unwrap();
    fs::create_dir_all(&connections).unwrap();
    let encode = |values: Vec<Value>| {
        format!(
            "{}\n",
            values
                .iter()
                .map(Value::to_string)
                .collect::<Vec<_>>()
                .join("\n")
        )
    };
    let frame = |timestamp: &str, direction: &str, payload: Value| {
        json!({"timestamp":timestamp,"direction":direction,
        "kind":"frame","session_id":ID,"payload":payload})
    };
    let log = encode(vec![
        frame(
            "2026-12-05T06:53:20.000Z",
            "client_to_agent",
            json!({"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":ID,"prompt":"private prompt"}}),
        ),
        frame(
            "2026-12-05T06:53:20.900Z",
            "agent_to_client",
            json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":ID,"update":{"sessionUpdate":"agent_message_chunk","messageId":"final","content":{"type":"text","text":"Final answer."}}}}),
        ),
        frame(
            "2026-12-05T06:53:21.500Z",
            "agent_to_client",
            json!({"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}),
        ),
    ]);
    let connection = encode(vec![
        json!({"timestamp":"2026-12-05T06:40:00.000Z","direction":"client_to_agent","kind":"frame","payload":{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":project.to_str().unwrap()}}}),
        json!({"timestamp":"2026-12-05T06:40:01.000Z","direction":"internal","kind":"session-bound","session_id":ID,"payload":{}}),
    ]);
    let log_path = sessions.join("log.jsonl");
    fs::write(&log_path, &log).unwrap();
    fs::write(
        connections.join("aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jsonl"),
        connection,
    )
    .unwrap();
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let receiver = "01".repeat(32);
    let offer = pairing
        .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
    let store = AttentionStore::new(root.path().join("attention")).unwrap();
    let snapshot = store
        .upsert(AttentionDraft {
            subject_kind: AttentionSubjectKind::Session,
            subject_id: ID.into(),
            session_name: None,
            phone_control: None,
            kind: AttentionKind::TurnReady,
            source_operation_id: OP.into(),
            created_at_ms: 1_796_453_601_000,
        })
        .unwrap();
    let service = Service::open(&root.path().join("phone/grants"), &receiver, pairing)
        .unwrap()
        .with_attention(Some(store.clone()))
        .with_attention_history_root(Some(history));
    let app = service.router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let (grant, period) = history_grant(
        &service,
        &app,
        &phone,
        &fixture,
        &project_root,
        vec!["read".into()],
    )
    .await;
    let request = signed_action(
        &fixture,
        &grant,
        &period,
        snapshot.generation,
        201,
        87,
        &[1],
    );
    let (_, unregistered) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    assert_eq!(unregistered["type"], "attention_recorded_results");
    assert_eq!(unregistered["items"].as_array().unwrap().len(), 0);
    assert_eq!(store.snapshot().unwrap().items.len(), 1);
    service
        .authority
        .register_project(project.to_str().unwrap(), &grant.project_root_ids)
        .unwrap();
    let request = signed_action(
        &fixture,
        &grant,
        &period,
        snapshot.generation,
        202,
        87,
        &[1],
    );
    let (_, displayed) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    assert_eq!(displayed["type"], "attention_recorded_results");
    assert!(!displayed.to_string().contains("private prompt"));
    let result = &displayed["items"][0];
    assert_eq!(result["text"], "Final answer.");
    assert_eq!(store.snapshot().unwrap().items.len(), 1);
    let mut payload = vec![1_u8, 1_u8];
    for field in ["subject_id", "source_operation_id", "connection_id"] {
        payload.extend(
            uuid::Uuid::parse_str(result[field].as_str().unwrap())
                .unwrap()
                .as_bytes(),
        );
    }
    payload.extend(unhex(result["evidence_digest"].as_str().unwrap()));
    fs::write(&log_path, "changed\n").unwrap();
    let ack = signed_action(
        &fixture,
        &grant,
        &period,
        snapshot.generation,
        203,
        88,
        &payload,
    );
    let (_, refused) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &ack.to_string(),
    )
    .await;
    assert_ne!(refused["type"], "attention_seen");
    assert_eq!(store.snapshot().unwrap().items.len(), 1);
    fs::write(&log_path, log).unwrap();
    let ack = signed_action(
        &fixture,
        &grant,
        &period,
        snapshot.generation,
        204,
        88,
        &payload,
    );
    let (_, cleared) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &ack.to_string(),
    )
    .await;
    assert_eq!(cleared["type"], "attention_seen");
    assert_eq!(cleared["cleared"], 1);
    assert_eq!(store.snapshot().unwrap().items, Vec::new());
    let (_, replay) = post(
        app,
        "/v1/phone-control/request",
        &phone.credential,
        &ack.to_string(),
    )
    .await;
    assert_ne!(replay["type"], "attention_seen");
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "Exercise the complete signed scoped dismissal flow"
)]
async fn dismissal_requires_signed_current_project_and_agent_scope() {
    let root = tempfile::tempdir().unwrap();
    let approved_root = root.path().join("approved");
    let project = approved_root.join("project");
    let foreign = root.path().join("foreign");
    fs::create_dir_all(&project).unwrap();
    fs::create_dir(&foreign).unwrap();
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let receiver = "01".repeat(32);
    let offer = pairing
        .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
    let attention_root = root.path().join("attention");
    let store = AttentionStore::new(&attention_root).unwrap();
    let service = Service::open(&root.path().join("phone/grants"), &receiver, pairing)
        .unwrap()
        .with_attention(Some(store.clone()));
    let app = service.router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let (grant, period) = read_grant(&service, &app, &phone, &fixture, &approved_root).await;
    service
        .authority
        .register_project(project.to_str().unwrap(), &grant.project_root_ids)
        .unwrap();
    let nested = project.join("unregistered");
    fs::create_dir(&nested).unwrap();
    let draft = |subject: &str, op: &str, kind| AttentionDraft {
        subject_kind: AttentionSubjectKind::Session,
        subject_id: subject.into(),
        session_name: None,
        phone_control: None,
        kind,
        source_operation_id: op.into(),
        created_at_ms: 100,
    };
    let allowed = draft(
        "allowed",
        "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        AttentionKind::TurnReady,
    );
    let allowed_two = draft(
        "allowed-two",
        "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",
        AttentionKind::TurnReady,
    );
    let other = draft(
        "foreign",
        "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
        AttentionKind::TurnReady,
    );
    let unknown = draft(
        "unknown",
        "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
        AttentionKind::TurnReady,
    );
    let permission = draft(
        "allowed",
        "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
        AttentionKind::PermissionRequired,
    );
    let records = attention_root.join("stopped");
    fs::create_dir(&records).unwrap();
    fs::set_permissions(&records, fs::Permissions::from_mode(0o700)).unwrap();
    let mut four = Vec::new();
    for index in 1..=4 {
        let id = uuid::Uuid::from_u128(index).to_string();
        let item = draft("selection", &id, AttentionKind::TurnReady);
        store.upsert(item.clone()).unwrap();
        let path = records.join(format!("{id}.json"));
        let proof = json!({"version":1,"key":{"subject_kind":"session","subject_id":"selection",
            "kind":"turn_ready","source_operation_id":id},"agent":"codex","working_dir":if index <= 2 { &nested } else { &project }})
        .to_string();
        fs::write(&path, &proof).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        four.push((item, path, proof));
    }
    let selected = store.snapshot().unwrap();
    assert_eq!(store.stopped_records(&selected).unwrap().len(), 4);
    fs::write(&four[3].1, b"{}").unwrap();
    // Loss between the generation read and scope selection must not shrink the signed bulk request.
    assert!(store.stopped_records(&selected).is_none());
    let request = signed_dismiss(&fixture, &grant, &period, selected.generation, 96, None);
    let (_, refusal) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    assert_eq!(refusal["code"], "stale_subject");
    let refreshed = store.snapshot().unwrap();
    assert_eq!(refreshed.items.len(), 4);
    assert_eq!(
        refreshed.items.iter().filter(|item| item.stopped).count(),
        3
    );
    let request = signed_dismiss(
        &fixture,
        &grant,
        &period,
        refreshed.generation,
        97,
        Some(&four[3].0.source_operation_id),
    );
    let (_, refusal) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    assert_eq!(refusal["code"], "out_of_scope");
    assert_eq!(store.snapshot().unwrap(), refreshed);
    fs::write(&four[3].1, &four[3].2).unwrap();
    let restored = store.snapshot().unwrap();
    assert_eq!(restored.items, selected.items);
    let request = signed_dismiss(&fixture, &grant, &period, restored.generation, 98, None);
    let (_, result) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    assert_eq!(result["dismissed"], 4);
    let reopened = AttentionStore::new(&attention_root).unwrap();
    let empty = reopened.snapshot().unwrap();
    assert_eq!(empty.items, [] as [crate::AttentionItem; 0]);
    for (turn, _, _) in four {
        assert_eq!(reopened.upsert(turn).unwrap(), empty);
    }

    for item in [&allowed, &allowed_two, &other, &unknown, &permission] {
        store.upsert(item.clone()).unwrap();
    }
    for (item, cwd) in [
        (&allowed, &nested),
        (&allowed_two, &nested),
        (&other, &foreign),
    ] {
        let path = records.join(format!("{}.json", item.source_operation_id));
        fs::write(
            &path,
            json!({"version":1,"key":{"subject_kind":"session", "subject_id":item.subject_id,
            "kind":"turn_ready","source_operation_id":item.source_operation_id}, "agent":"codex",
            "working_dir":cwd.to_str().unwrap()})
            .to_string(),
        )
        .unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    }
    let initial = store.snapshot().unwrap();
    let stale = signed_dismiss(&fixture, &grant, &period, initial.generation - 1, 100, None);
    let (_, refusal) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &stale.to_string(),
    )
    .await;
    assert_eq!(refusal["code"], "stale_subject");
    assert_eq!(store.snapshot().unwrap().items.len(), 5);
    let out_of_scope = signed_dismiss(
        &fixture,
        &grant,
        &period,
        initial.generation,
        101,
        Some(&other.source_operation_id),
    );
    let (_, refusal) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &out_of_scope.to_string(),
    )
    .await;
    assert_eq!(refusal["code"], "out_of_scope");
    assert_eq!(store.snapshot().unwrap().items.len(), 5);

    let second_offer = service
        .pairing
        .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let operate_only_phone = service
        .pairing
        .consume(&second_offer.token, "operate-only", 1_001)
        .unwrap();
    let (operate_only_grant, operate_only_period) = history_grant(
        &service,
        &app,
        &operate_only_phone,
        &fixture,
        &approved_root,
        vec!["operate_sessions".into()],
    )
    .await;
    let denied = signed_dismiss(
        &fixture,
        &operate_only_grant,
        &operate_only_period,
        initial.generation,
        102,
        None,
    );
    let (_, refusal) = post(
        app.clone(),
        "/v1/phone-control/request",
        &operate_only_phone.credential,
        &denied.to_string(),
    )
    .await;
    assert_eq!(refusal["code"], "out_of_scope");
    assert_eq!(store.snapshot().unwrap().items.len(), 5);

    let single = signed_dismiss(
        &fixture,
        &grant,
        &period,
        initial.generation,
        103,
        Some(&allowed.source_operation_id),
    );
    let (_, first) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &single.to_string(),
    )
    .await;
    assert_eq!(first["type"], "attention_dismissed");
    assert_eq!(first["dismissed"], 1);
    let after_one = store.snapshot().unwrap();
    assert_eq!(after_one.items.len(), 4);
    let request = signed_dismiss(&fixture, &grant, &period, after_one.generation, 104, None);
    let (_, result) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    assert_eq!(result["type"], "attention_dismissed");
    assert_eq!(result["dismissed"], 1);
    let remaining = store.snapshot().unwrap();
    assert_eq!(remaining.items.len(), 3);
    assert!(
        remaining
            .items
            .iter()
            .any(|item| item.subject_id == "foreign")
    );
    assert!(
        remaining
            .items
            .iter()
            .any(|item| item.subject_id == "unknown")
    );
    assert!(
        remaining
            .items
            .iter()
            .any(|item| item.kind == AttentionKind::PermissionRequired)
    );
    // No exit proof. The two ordinary turns were created on this host's previous boot.
    let machine = fs::read_to_string("/etc/machine-id").unwrap();
    let host = lower_hex(&Sha256::digest(format!(
        "louiselm-attention:{}",
        machine.trim()
    )));
    for index in 11..=13 {
        let id = uuid::Uuid::from_u128(index).to_string();
        store
            .upsert(draft("crashed", &id, AttentionKind::TurnReady))
            .unwrap();
        let path = attention_root.join(format!("{id}.origin"));
        fs::write(
            &path,
            json!({"host":host,"boot":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            "turn":{"version":1,"key":{"subject_kind":"session","subject_id":"crashed",
            "kind":"turn_ready","source_operation_id":id},"agent":"codex","working_dir":nested}})
            .to_string(),
        )
        .unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    }
    let one = uuid::Uuid::from_u128(11).to_string();
    for (operation, target, count) in [(108, Some(one.as_str()), 1), (109, None, 2)] {
        let generation = store.snapshot().unwrap().generation;
        let selection = signed_dismiss(&fixture, &grant, &period, generation, operation, target);
        let (_, reply) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &selection.to_string(),
        )
        .await;
        assert_eq!(reply["dismissed"], count, "{reply}");
    }
    assert_eq!(store.snapshot().unwrap().items, remaining.items);
    let escape = approved_root.join("escape");
    std::os::unix::fs::symlink(&foreign, &escape).unwrap();
    for (index, agent, cwd) in [
        (105, "other", &nested),
        (106, "codex", &escape),
        (107, "codex", &nested),
    ] {
        if index == 107 {
            fs::rename(&approved_root, root.path().join("old")).unwrap();
            fs::create_dir_all(&nested).unwrap();
        }
        let id = uuid::Uuid::from_u128(index).to_string();
        store
            .upsert(draft("denied", &id, AttentionKind::TurnReady))
            .unwrap();
        let path = records.join(format!("{id}.json"));
        fs::write(
            &path,
            json!({"version":1,"key":{"subject_kind":"session","subject_id":"denied",
            "kind":"turn_ready","source_operation_id":id},"agent":agent,"working_dir":cwd})
            .to_string(),
        )
        .unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
        let snapshot = store.snapshot().unwrap();
        let bulk = signed_dismiss(&fixture, &grant, &period, snapshot.generation, index, None);
        let (_, result) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &bulk.to_string(),
        )
        .await;
        assert_eq!(result["dismissed"], 0, "{result}");
        assert_eq!(store.snapshot().unwrap(), snapshot);
    }
    let (_, replay) = post(
        app,
        "/v1/phone-control/request",
        &phone.credential,
        &request.to_string(),
    )
    .await;
    assert_ne!(replay["type"], "attention_dismissed");
}

fn bind_notification(
    store: &AttentionStore,
    pairing: &PairingRegistry,
    device: &str,
) -> (crate::AttentionKey, crate::AttentionKey, u64, String) {
    use crate::{AttentionKey, AttentionPhoneControl};
    let key = AttentionKey {
        subject_kind: AttentionSubjectKind::Session,
        subject_id: "private".into(),
        kind: AttentionKind::TurnReady,
        source_operation_id: uuid::Uuid::new_v4().to_string(),
    };
    let draft = AttentionDraft {
        subject_kind: key.subject_kind,
        subject_id: key.subject_id.clone(),
        session_name: None,
        kind: key.kind,
        phone_control: Some(Box::new(AttentionPhoneControl {
            controller_id: "ab".repeat(16),
            subject_id: "cd".repeat(16),
        })),
        source_operation_id: key.source_operation_id.clone(),
        created_at_ms: 123,
    };
    store.upsert(draft.clone()).unwrap();
    store.set_eligible(&key, true).unwrap();
    // Two operations at one target collapse to a single alert at delivery.
    let permission = AttentionKey {
        kind: AttentionKind::PermissionRequired,
        source_operation_id: uuid::Uuid::new_v4().to_string(),
        ..key.clone()
    };
    store
        .upsert(AttentionDraft {
            kind: permission.kind,
            source_operation_id: permission.source_operation_id.clone(),
            ..draft
        })
        .unwrap();
    let generation = store.set_eligible(&permission, true).unwrap().generation;
    let now = crate::time::now_ms();
    pairing
        .deliver_notifications(|| Ok(Some(store.snapshot()?)), now, |_, _| Ok(()))
        .unwrap();
    let references = pairing.wake_references(device, generation, now).unwrap();

    for (age, known) in [(86_399_999, 1), (86_400_000, 0)] {
        let rows = pairing.wake_references(device, generation, now + age);
        assert_eq!(rows.unwrap().len(), known);
    }

    let reference = references[0].reference.clone();
    for (owner, revision, time) in [
        (device, generation, now),
        (device, generation + 1, now + 86_400_000),
        ("unknown", generation + 1, now),
    ] {
        let empty = crate::AttentionSnapshot {
            generation: revision,
            items: Vec::new(),
        };
        let cleared = pairing
            .cleared_notifications(owner, &reference, &empty, time)
            .unwrap();
        assert_eq!(cleared, Vec::<Value>::new());
    }
    (key, permission, generation, reference)
}

fn enable_notifications(pairing: &PairingRegistry, credential: &str) {
    use crate::NotificationHealth;
    pairing
        .register_notification_installation(credential, "cphonetoken00000000000")
        .unwrap();
    pairing
        .configure_notifications(NotificationHealth::Ready)
        .unwrap();
}

#[tokio::test]
async fn notification_resolution_requires_fresh_signed_read_and_exact_generation() {
    let root = tempfile::tempdir().unwrap();
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let receiver = "01".repeat(32);
    let offer = pairing
        .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
    enable_notifications(&pairing, &phone.credential);
    let store = AttentionStore::new(root.path().join("attention")).unwrap();
    let service = Service::open(
        &root.path().join("phone/grants"),
        &receiver,
        pairing.clone(),
    )
    .unwrap()
    .with_attention(Some(store.clone()));
    let app = service.router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let (grant, period) = read_grant(&service, &app, &phone, &fixture, root.path()).await;
    let (key, permission, generation, reference) =
        bind_notification(&store, &pairing, &phone.device_id);
    let payload = [&[1_u8][..], &unhex(&reference)].concat();
    let resolve = async |period: &str, revision, operation, payload: &[u8]| {
        let request = signed_action(&fixture, &grant, period, revision, operation, 90, payload);
        post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &request.to_string(),
        )
        .await
        .1
    };
    assert_eq!(
        resolve(&period, generation, 10, &[1; 16]).await["code"],
        "malformed"
    );
    assert_eq!(
        resolve(&period, generation + 1, 11, &payload).await["code"],
        "stale_subject"
    );
    let check = [&[2_u8][..], &unhex(&reference)].concat();
    let delivery = pairing.notification_status().unwrap();
    let waiting = store.snapshot().unwrap();
    assert_eq!(resolve(&period, 0, 20, &check).await["cleared"], json!([]));
    assert_eq!(store.snapshot().unwrap(), waiting);
    store.set_eligible(&key, false).unwrap();
    assert_eq!(resolve(&period, 0, 21, &check).await["cleared"], json!([]));
    store.clear(&key).unwrap();
    store.set_eligible(&permission, false).unwrap();
    assert_eq!(resolve(&period, 0, 26, &check).await["cleared"], json!([]));
    store.clear(&permission).unwrap();
    let empty = store.snapshot().unwrap();
    let cleared = resolve(&period, 0, 22, &check).await;
    assert_eq!(store.snapshot().unwrap(), empty);
    assert_eq!(pairing.notification_status().unwrap(), delivery);
    assert_eq!(
        cleared,
        json!({"v":1,"type":"notification_check","request_id":format!("{:032x}",22),
        "cleared":[{"generation":generation,"reference":reference,
        "controller_id":"ab".repeat(16),"subject_id":"cd".repeat(16)}]})
    );
    assert_eq!(
        resolve(&period, 0, 22, &check).await["code"],
        "unauthenticated"
    );
    assert_eq!(
        resolve(&period, generation, 23, &check).await["code"],
        "malformed"
    );
    assert_eq!(resolve(&period, 0, 24, &[2]).await["code"], "malformed");
    assert_eq!(
        resolve(&period, 0, 25, &[2; 17]).await["cleared"],
        json!([])
    );
    let reply = resolve(&period, generation, 12, &payload).await;
    assert_eq!(
        reply,
        json!({"v":1,"type":"notification_target","request_id":format!("{:032x}",12),
        "controller_id":"ab".repeat(16),"subject_id":"cd".repeat(16)})
    );
    assert_eq!(
        resolve(&period, generation, 12, &payload).await["code"],
        "unauthenticated"
    );
    assert_eq!(store.snapshot().unwrap().items.len(), 0);
    let acting_period = super::tests::history_period(&app, &phone, &fixture, &grant).await;
    assert_eq!(
        resolve(&acting_period, 0, 27, &check).await["code"],
        "out_of_scope"
    );
    let refused = resolve(&acting_period, generation, 13, &payload).await;
    assert_eq!(refused["code"], "out_of_scope");
}
