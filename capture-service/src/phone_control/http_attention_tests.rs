//! Private notifications and refusal of retired inbox requests.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "test fixtures"
)]

use std::sync::Arc;

use aws_lc_rs::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::super::{Service, authority::StoredGrant, fixed, prefix};
use super::tests::{post, read_grant, unhex};
use crate::{
    AttentionDraft, AttentionKind, AttentionStore, AttentionSubjectKind, PairingRegistry,
    hex::lower_hex,
};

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

pub(super) fn enable_notifications(pairing: &PairingRegistry, credential: &str) {
    use crate::NotificationHealth;
    pairing
        .register_notification_installation(credential, "cphonetoken00000000000")
        .unwrap();
    pairing
        .configure_notifications(NotificationHealth::Ready)
        .unwrap();
}

fn notification_service(
    root: &std::path::Path,
) -> (Service, crate::DeviceCredential, AttentionStore) {
    let pairing = Arc::new(PairingRegistry::open(root.join("pairing")).unwrap());
    let receiver = "01".repeat(32);
    let offer = pairing
        .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
    enable_notifications(&pairing, &phone.credential);
    let store = AttentionStore::new(root.join("attention")).unwrap();
    let service = Service::open(&root.join("phone/grants"), &receiver, pairing)
        .unwrap()
        .with_attention(Some(store.clone()));
    (service, phone, store)
}

#[tokio::test]
async fn retired_inbox_actions_are_unsupported_without_changing_attention() {
    let root = tempfile::tempdir().unwrap();
    let (service, phone, store) = notification_service(root.path());
    let pairing = &service.pairing;
    let app = service.router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let (grant, period) = read_grant(&service, &app, &phone, &fixture, root.path()).await;
    let (key, _, generation, _) = bind_notification(&store, pairing, &phone.device_id);
    let waiting = store.snapshot().unwrap();
    let delivery = pairing.notification_status().unwrap();
    let single = [
        &[1_u8][..],
        uuid::Uuid::parse_str(&key.source_operation_id)
            .unwrap()
            .as_bytes(),
    ]
    .concat();
    let receipt = [&[1_u8, 1][..], &[5; 80]].concat();
    let mut batch = vec![1_u8, 50];
    for index in 1_u128..=50 {
        batch.extend(index.to_be_bytes());
        batch.extend([5; 64]);
    }
    for (operation, action, payload) in [
        (1, 86, single.as_slice()),
        (2, 86, &[2]),
        (3, 87, &[1]),
        (4, 88, receipt.as_slice()),
        (5, 88, batch.as_slice()),
    ] {
        let request = signed_action(
            &fixture, &grant, &period, generation, operation, action, payload,
        );
        let (status, reply) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &request.to_string(),
        )
        .await;
        assert_eq!(
            reply,
            json!({"v":1, "type":"error", "code":"unsupported"}),
            "action {action}"
        );
        assert_eq!(status, axum::http::StatusCode::BAD_REQUEST);
        assert_eq!(store.snapshot().unwrap(), waiting);
        assert_eq!(pairing.notification_status().unwrap(), delivery);
    }
}

#[tokio::test]
async fn notification_resolution_requires_fresh_signed_read_and_exact_generation() {
    let root = tempfile::tempdir().unwrap();
    let (service, phone, store) = notification_service(root.path());
    let pairing = &service.pairing;
    let app = service.router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let (grant, period) = read_grant(&service, &app, &phone, &fixture, root.path()).await;
    let (key, permission, generation, reference) =
        bind_notification(&store, pairing, &phone.device_id);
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
