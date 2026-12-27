//! Receiver authorization of explicitly signed phone prompts.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Fixtures abort on setup failure and assert exact outcomes."
)]

use std::{sync::Arc, time::Instant};

use aws_lc_rs::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::tests::{
    approve_scoped_grant, history_grant, history_period, post, signed_history, signed_history_page,
    signed_unlock, unhex,
};
use crate::{
    PairingRegistry,
    hex::lower_hex,
    phone_control::{
        Request, Service,
        authority::{Refusal, StoredGrant},
        fixed, prefix,
    },
};

#[test]
fn owner_outcome_is_exact_and_does_not_invent_admission() {
    use crate::phone_control::ActionOutcome;

    let operation = "11".repeat(16);
    let evidence = "22".repeat(32);
    let accepted = json!({"v":1,"type":"action_result","operation_id":operation,
        "state":"accepted","code":"","evidence":evidence});
    assert_eq!(
        super::send::owner_outcome(accepted.to_string().as_bytes(), &operation, 3),
        Ok(ActionOutcome::Accepted {
            evidence: evidence.clone()
        })
    );
    let mut fence = accepted.clone();
    fence["state"] = json!("fenced_no_effect");
    fence["code"] = json!("stale_subject");
    assert_eq!(
        super::send::owner_outcome(fence.to_string().as_bytes(), &operation, 3),
        Ok(ActionOutcome::FencedNoEffect {
            evidence: evidence.clone()
        })
    );
    let mut dispatched = accepted.clone();
    dispatched["state"] = json!("dispatched");
    assert_eq!(
        super::send::owner_outcome(dispatched.to_string().as_bytes(), &operation, 11),
        Ok(ActionOutcome::Dispatched {
            evidence: evidence.clone()
        })
    );
    assert_eq!(
        super::send::owner_outcome(dispatched.to_string().as_bytes(), &operation, 3),
        Err(Refusal::Unavailable)
    );
    let mut queued = accepted.clone();
    queued["state"] = json!("queued");
    assert_eq!(
        super::send::owner_outcome(queued.to_string().as_bytes(), &operation, 10),
        Err(Refusal::Unavailable)
    );
    for bad in [
        json!({"v":1,"type":"error","code":"unavailable"}),
        json!({"v":1,"type":"action_result","operation_id":"33".repeat(16),
            "state":"accepted","code":"","evidence":evidence}),
        json!({"v":1,"type":"action_result","operation_id":operation,
            "state":"accepted","code":"busy","evidence":evidence}),
        json!({"v":1,"type":"action_result","operation_id":operation,
            "state":"completed","code":"","evidence":evidence}),
        json!({"v":1,"type":"action_result","operation_id":operation,
            "state":"fenced_no_effect","code":"unknown","evidence":evidence}),
        json!({"v":1,"type":"action_result","operation_id":operation,
            "state":"accepted","code":"","evidence":"invalid"}),
        json!({"v":1,"type":"action_result","operation_id":operation,
            "state":"accepted","code":"","evidence":evidence,"extra":1}),
    ] {
        assert_eq!(
            super::send::owner_outcome(bad.to_string().as_bytes(), &operation, 3),
            Err(Refusal::Unavailable)
        );
    }
}

#[test]
fn queued_grant_outlives_phone_period_but_not_disable_or_forget() {
    use crate::phone_control::authority::Scope;

    for forget in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let receiver = "01".repeat(32);
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let offer = pairing
            .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
        let service = Service::open(
            &root.path().join("phone/grants"),
            &receiver,
            pairing.clone(),
        )
        .unwrap();
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let grant = approve_scoped_grant(
            &service,
            &phone,
            &fixture,
            Scope {
                projects: vec![root.path().to_str().unwrap().into()],
                agents: vec!["codex".into()],
                groups: vec!["operate_sessions".into()],
            },
        );
        let check = |grant_id: &str, revision: u64, project: &std::path::Path, agent: &str| {
            service
                .authority
                .authorize_queued(&pairing, grant_id, revision, &receiver, project, agent)
        };
        // No working period was opened: already admitted queue work does not renew or require one.
        assert_eq!(
            check(&grant.grant_id, grant.grant_revision, root.path(), "codex"),
            Ok(())
        );
        assert_eq!(
            check(&"09".repeat(16), grant.grant_revision, root.path(), "codex"),
            Err(Refusal::Revoked)
        );
        assert_eq!(
            check(
                &grant.grant_id,
                grant.grant_revision + 1,
                root.path(),
                "codex"
            ),
            Err(Refusal::Revoked)
        );
        assert_eq!(
            check(
                &grant.grant_id,
                grant.grant_revision,
                root.path(),
                "foreign"
            ),
            Err(Refusal::OutOfScope)
        );
        let outside = tempfile::tempdir().unwrap();
        assert_eq!(
            check(
                &grant.grant_id,
                grant.grant_revision,
                outside.path(),
                "codex"
            ),
            Err(Refusal::OutOfScope)
        );
        if forget {
            service
                .authority
                .forget(&pairing, &phone.device_id)
                .unwrap();
        } else {
            service.authority.disable(&phone.device_id).unwrap();
        }
        assert_eq!(
            check(&grant.grant_id, grant.grant_revision, root.path(), "codex"),
            Err(Refusal::Revoked)
        );
    }
}

#[test]
fn owner_preparation_is_bound_to_the_exact_connection_session_and_operation() {
    let controller = "11".repeat(16);
    let subject = "22".repeat(16);
    let operation = "33".repeat(16);
    let prepared = json!({"v":1,"type":"action_prepared","controller_id":controller,
        "subject_id":subject,"operation_id":operation});
    let check = |value: &Value| {
        super::send::owner_prepared(
            value.to_string().as_bytes(),
            &controller,
            &subject,
            &operation,
        )
    };
    assert_eq!(check(&prepared), Ok(()));
    for field in ["controller_id", "subject_id", "operation_id"] {
        let mut wrong = prepared.clone();
        wrong[field] = json!("44".repeat(16));
        assert_eq!(check(&wrong), Err(Refusal::Unavailable));
    }
    let mut extra = prepared;
    extra["extra"] = json!(true);
    assert_eq!(check(&extra), Err(Refusal::Unavailable));
}

#[test]
fn archive_keeps_proven_owner_phases_and_rejects_conflicting_evidence() {
    use crate::phone_control::{
        ActionEvidence, ActionEvidenceStore, ActionIdentity, ActionOutcome,
    };

    let root = tempfile::tempdir().unwrap();
    let identity = ActionIdentity {
        operation_id: "01".repeat(16),
        receiver_identity: "02".repeat(32),
        controller_id: "03".repeat(16),
        subject_id: "04".repeat(16),
        action: 3,
        payload_hash: "05".repeat(32),
        grant_id: "06".repeat(16),
        grant_revision: 1,
        period_id: "07".repeat(16),
        expected_revision: 7,
        project: root.path().to_str().unwrap().to_owned(),
        agent: "codex".into(),
        recorded_at_ms: 1,
    };
    let store = ActionEvidenceStore::create_fixture(root.path().join("archive")).unwrap();
    store.reserve_fixture(&identity).unwrap();
    let accepted = ActionOutcome::Accepted {
        evidence: "11".repeat(32),
    };
    let dispatched = ActionOutcome::Dispatched {
        evidence: "22".repeat(32),
    };
    let owner = ActionEvidence {
        identity: identity.clone(),
        replacement: None,
        outcome: ActionOutcome::Unknown,
        phases: vec![accepted.clone(), dispatched.clone()],
        updated_at_ms: 2,
    };
    let initial = store.lookup(&identity.operation_id).unwrap();
    assert_eq!(
        store.unresolved(&identity.receiver_identity).unwrap()[0].identity,
        identity
    );
    super::send::archive_owner_phases(&initial, &owner, |outcome| {
        store
            .report_fixture(&identity, outcome, 3)
            .map_err(|_| Refusal::Unavailable)
    })
    .unwrap();
    let saved = store.lookup(&identity.operation_id).unwrap();
    assert_eq!(saved.phases, vec![accepted, dispatched]);
    assert_eq!(saved.outcome, ActionOutcome::Unknown);
    assert_eq!(
        store.unresolved(&identity.receiver_identity).unwrap()[0].identity,
        identity
    );
    let mut contradiction = owner.clone();
    contradiction.phases.clear();
    contradiction.outcome = ActionOutcome::FencedNoEffect {
        evidence: "33".repeat(32),
    };
    assert_eq!(
        super::send::archive_owner_phases(&saved, &contradiction, |_| Ok(())),
        Err(Refusal::Unavailable)
    );
    contradiction = owner;
    contradiction.identity.payload_hash = "44".repeat(32);
    assert_eq!(
        super::send::archive_owner_phases(&saved, &contradiction, |_| Ok(())),
        Err(Refusal::Unavailable)
    );
    assert_eq!(store.lookup(&identity.operation_id).unwrap(), saved);
}

#[test]
fn independence_reply_must_name_only_proved_original_operations() {
    use crate::phone_control::ActionIdentity;
    let controller = "11".repeat(16);
    let subject = "22".repeat(16);
    let operation = "33".repeat(16);
    let request: Request = serde_json::from_value(json!({
        "grant_id":"44".repeat(16),"grant_revision":1,"period_id":"55".repeat(16),
        "receiver_identity":"66".repeat(32),"controller_id":controller,"subject_id":subject,
        "action":3,"payload":"0161","payload_hash":"77".repeat(32),"operation_id":operation,
        "expected_revision":1,"interaction":1,"signature":"00"}))
    .unwrap();
    let old = ActionIdentity {
        operation_id: "88".repeat(16),
        receiver_identity: "66".repeat(32),
        controller_id: controller.clone(),
        subject_id: "99".repeat(16),
        action: 3,
        payload_hash: "aa".repeat(32),
        grant_id: "44".repeat(16),
        grant_revision: 1,
        period_id: "55".repeat(16),
        expected_revision: 1,
        project: "/tmp".into(),
        agent: "codex".into(),
        recorded_at_ms: 1,
    };
    let reply = json!({"v":1,"type":"action_independence","controller_id":controller,
        "subject_id":subject,"operation_id":operation,"independent":[old.operation_id]});
    let check = |value: &Value, identities: &[ActionIdentity]| {
        super::send::validate_independence(value.to_string().as_bytes(), &request, identities)
    };
    assert_eq!(
        check(&reply, std::slice::from_ref(&old)),
        Ok(vec![old.operation_id.clone()])
    );
    let mut previous_controller = old.clone();
    previous_controller.controller_id = "bb".repeat(16);
    assert_eq!(
        check(&reply, &[previous_controller]),
        Ok(vec![old.operation_id.clone()])
    );
    let mut same_subject = old.clone();
    same_subject.subject_id.clone_from(&request.subject_id);
    assert_eq!(check(&reply, &[same_subject]), Err(Refusal::Unavailable));
    let mut duplicate = reply.clone();
    duplicate["independent"] = json!([old.operation_id, old.operation_id]);
    assert_eq!(
        check(&duplicate, std::slice::from_ref(&old)),
        Err(Refusal::Unavailable)
    );
    let mut wrong = reply;
    wrong["subject_id"] = json!("cc".repeat(16));
    assert_eq!(check(&wrong, &[old]), Err(Refusal::Unavailable));
}

fn signed_send(fixture: &Value, grant: &StoredGrant, period: &str, operation: u128) -> Request {
    signed_send_to(
        fixture,
        grant,
        period,
        operation,
        &"11".repeat(16),
        &"22".repeat(16),
    )
}

pub(super) fn signed_send_to(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    operation: u128,
    controller: &str,
    subject: &str,
) -> Request {
    let payload = b"\x01A reviewed prompt";
    let hash = lower_hex(&Sha256::digest(payload));
    let operation = format!("{operation:032x}");
    let mut bytes = prefix(2);
    bytes.extend(fixed::<16>(&grant.grant_id).unwrap());
    bytes.extend(grant.grant_revision.to_be_bytes());
    bytes.extend(fixed::<16>(period).unwrap());
    bytes.extend(fixed::<32>(&grant.receiver_identity).unwrap());
    bytes.extend(fixed::<16>(controller).unwrap());
    bytes.extend(fixed::<16>(subject).unwrap());
    bytes.push(3);
    bytes.extend(fixed::<32>(&hash).unwrap());
    bytes.extend(fixed::<16>(&operation).unwrap());
    bytes.extend(7_u64.to_be_bytes());
    bytes.push(1);
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    let signature = key.sign(&SystemRandom::new(), &bytes).unwrap();
    serde_json::from_value(json!({
        "grant_id":grant.grant_id,"grant_revision":grant.grant_revision,"period_id":period,
        "receiver_identity":grant.receiver_identity,"controller_id":controller,"subject_id":subject,
        "action":3,"payload":lower_hex(payload),"payload_hash":hash,"operation_id":operation,
        "expected_revision":7,"interaction":1,"signature":lower_hex(signature.as_ref())
    }))
    .unwrap()
}

pub(super) fn signed_writes(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    controller: &str,
    subject: &str,
) -> Vec<Request> {
    let mut requests = vec![
        signed_send_to(fixture, grant, period, 1030, controller, subject),
        signed_answer_to(fixture, grant, period, 1040, controller, subject),
        signed_stop_to(fixture, grant, period, 1090, controller, subject),
        signed_create_to(
            fixture,
            grant,
            period,
            1510,
            controller,
            subject,
            &"44".repeat(16),
        ),
    ];
    for action in [5, 6, 7, 8, 13] {
        requests.push(signed_queue_or_setting_to(
            fixture,
            grant,
            period,
            action,
            1000 + u128::from(action),
            controller,
            subject,
        ));
    }
    for action in [10, 11] {
        requests.push(signed_replacement_to(
            fixture,
            grant,
            period,
            1000 + u128::from(action),
            controller,
            subject,
            action,
        ));
    }
    requests
}

fn signed_answer_to(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    operation: u128,
    controller: &str,
    subject: &str,
) -> Request {
    let mut request = signed_send_to(fixture, grant, period, operation, controller, subject);
    request.action = 4;
    request.payload = "01000000000000000c02".into();
    request.payload_hash = lower_hex(&Sha256::digest(unhex(&request.payload)));
    let mut bytes = prefix(2);
    bytes.extend(fixed::<16>(&request.grant_id).unwrap());
    bytes.extend(request.grant_revision.to_be_bytes());
    bytes.extend(fixed::<16>(&request.period_id).unwrap());
    bytes.extend(fixed::<32>(&request.receiver_identity).unwrap());
    bytes.extend(fixed::<16>(&request.controller_id).unwrap());
    bytes.extend(fixed::<16>(&request.subject_id).unwrap());
    bytes.push(4);
    bytes.extend(fixed::<32>(&request.payload_hash).unwrap());
    bytes.extend(fixed::<16>(&request.operation_id).unwrap());
    bytes.extend(request.expected_revision.to_be_bytes());
    bytes.push(1);
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    request.signature = lower_hex(key.sign(&SystemRandom::new(), &bytes).unwrap().as_ref());
    request
}

fn signed_queue_or_setting_to(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    action: u8,
    operation: u128,
    controller: &str,
    subject: &str,
) -> Request {
    let mut request = signed_send_to(fixture, grant, period, operation, controller, subject);
    request.action = u64::from(action);
    request.payload = match action {
        5 => format!("01{}", "44".repeat(16)),
        6 => format!("01{}0001", "44".repeat(16)),
        7 => format!("01{}{}", "44".repeat(16), lower_hex(b"replacement")),
        8 => "01".into(),
        13 => "010102".into(),
        _ => panic!("invalid fixture action"),
    };
    request.payload_hash = lower_hex(&Sha256::digest(unhex(&request.payload)));
    let mut bytes = prefix(2);
    bytes.extend(fixed::<16>(&request.grant_id).unwrap());
    bytes.extend(request.grant_revision.to_be_bytes());
    bytes.extend(fixed::<16>(&request.period_id).unwrap());
    bytes.extend(fixed::<32>(&request.receiver_identity).unwrap());
    bytes.extend(fixed::<16>(&request.controller_id).unwrap());
    bytes.extend(fixed::<16>(&request.subject_id).unwrap());
    bytes.push(action);
    bytes.extend(fixed::<32>(&request.payload_hash).unwrap());
    bytes.extend(fixed::<16>(&request.operation_id).unwrap());
    bytes.extend(request.expected_revision.to_be_bytes());
    bytes.push(1);
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    request.signature = lower_hex(key.sign(&SystemRandom::new(), &bytes).unwrap().as_ref());
    request
}

#[tokio::test]
async fn signed_queue_actions_reach_the_owner_route() {
    for action in 5..=8 {
        let root = tempfile::tempdir().unwrap();
        let receiver = "01".repeat(32);
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let offer = pairing
            .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
        let service = Service::open(&root.path().join("phone/grants"), &receiver, pairing).unwrap();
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
            root.path(),
            vec!["operate_sessions".into()],
        )
        .await;
        let request = signed_queue_or_setting_to(
            &fixture,
            &grant,
            &period,
            action,
            u128::from(action),
            &"11".repeat(16),
            &"22".repeat(16),
        );
        let mut malformed = request.clone();
        malformed.payload = match action {
            5 => "01".into(),
            6 => format!("01{}0000", "44".repeat(16)),
            7 => format!("01{}00", "44".repeat(16)),
            8 => "0100".into(),
            _ => unreachable!(),
        };
        assert_eq!(
            crate::phone_control::validate_queue_request_shape(&malformed),
            Err(crate::phone_control::PhoneControlError::Malformed),
            "queue action {action} must reject malformed payload before effect"
        );
        let body = json!({"v":1,"type":"request","request":request}).to_string();
        let (_, reply) = post(app, "/v1/phone-control/request", &phone.credential, &body).await;
        assert_eq!(reply["code"], "stale_subject", "queue action {action}");
    }
}

fn signed_stop_to(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    operation: u128,
    controller: &str,
    subject: &str,
) -> Request {
    let mut request = signed_send_to(fixture, grant, period, operation, controller, subject);
    request.action = 9;
    request.payload = format!("01{}", "44".repeat(16));
    request.payload_hash = lower_hex(&Sha256::digest(unhex(&request.payload)));
    let mut bytes = prefix(2);
    bytes.extend(fixed::<16>(&request.grant_id).unwrap());
    bytes.extend(request.grant_revision.to_be_bytes());
    bytes.extend(fixed::<16>(&request.period_id).unwrap());
    bytes.extend(fixed::<32>(&request.receiver_identity).unwrap());
    bytes.extend(fixed::<16>(&request.controller_id).unwrap());
    bytes.extend(fixed::<16>(&request.subject_id).unwrap());
    bytes.push(9);
    bytes.extend(fixed::<32>(&request.payload_hash).unwrap());
    bytes.extend(fixed::<16>(&request.operation_id).unwrap());
    bytes.extend(request.expected_revision.to_be_bytes());
    bytes.push(1);
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    request.signature = lower_hex(key.sign(&SystemRandom::new(), &bytes).unwrap().as_ref());
    request
}

fn signed_replacement_to(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    operation: u128,
    controller: &str,
    subject: &str,
    action: u8,
) -> Request {
    let mut request = signed_send_to(fixture, grant, period, operation, controller, subject);
    request.action = u64::from(action);
    request.interaction = u64::from(action == 10);
    request.payload = if action == 10 {
        format!("01{}{}", "44".repeat(16), lower_hex(b"replacement"))
    } else {
        format!(
            "01{}{}{}",
            "44".repeat(16),
            "55".repeat(16),
            "66".repeat(16)
        )
    };
    request.payload_hash = lower_hex(&Sha256::digest(unhex(&request.payload)));
    let mut bytes = prefix(2);
    bytes.extend(fixed::<16>(&request.grant_id).unwrap());
    bytes.extend(request.grant_revision.to_be_bytes());
    bytes.extend(fixed::<16>(&request.period_id).unwrap());
    bytes.extend(fixed::<32>(&request.receiver_identity).unwrap());
    bytes.extend(fixed::<16>(&request.controller_id).unwrap());
    bytes.extend(fixed::<16>(&request.subject_id).unwrap());
    bytes.push(action);
    bytes.extend(fixed::<32>(&request.payload_hash).unwrap());
    bytes.extend(fixed::<16>(&request.operation_id).unwrap());
    bytes.extend(request.expected_revision.to_be_bytes());
    bytes.push(u8::from(action == 10));
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    request.signature = lower_hex(key.sign(&SystemRandom::new(), &bytes).unwrap().as_ref());
    request
}

fn signed_create_to(
    fixture: &Value,
    grant: &StoredGrant,
    period: &str,
    operation: u128,
    controller: &str,
    subject: &str,
    project: &str,
) -> Request {
    let mut request = signed_send_to(fixture, grant, period, operation, controller, subject);
    request.action = 51;
    request.expected_revision = 0;
    request.payload = lower_hex(&[&[1][..], &fixed::<16>(project).unwrap(), b"codex"].concat());
    request.payload_hash = lower_hex(&Sha256::digest(unhex(&request.payload)));
    let mut bytes = prefix(2);
    bytes.extend(fixed::<16>(&request.grant_id).unwrap());
    bytes.extend(request.grant_revision.to_be_bytes());
    bytes.extend(fixed::<16>(&request.period_id).unwrap());
    bytes.extend(fixed::<32>(&request.receiver_identity).unwrap());
    bytes.extend(fixed::<16>(&request.controller_id).unwrap());
    bytes.extend(fixed::<16>(&request.subject_id).unwrap());
    bytes.push(51);
    bytes.extend(fixed::<32>(&request.payload_hash).unwrap());
    bytes.extend(fixed::<16>(&request.operation_id).unwrap());
    bytes.extend(0_u64.to_be_bytes());
    bytes.push(1);
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    request.signature = lower_hex(key.sign(&SystemRandom::new(), &bytes).unwrap().as_ref());
    request
}

#[tokio::test]
async fn send_authority_requires_signed_prompt_and_operate_group() {
    for (group, action) in [
        ("read", 3),
        ("operate_sessions", 3),
        ("read", 4),
        ("operate_sessions", 4),
        ("read", 5),
        ("operate_sessions", 5),
        ("read", 6),
        ("operate_sessions", 6),
        ("read", 7),
        ("operate_sessions", 7),
        ("read", 8),
        ("operate_sessions", 8),
        ("read", 9),
        ("operate_sessions", 9),
    ] {
        let root = tempfile::tempdir().unwrap();
        let receiver = "01".repeat(32);
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let offer = pairing
            .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
        let service = Service::open(&root.path().join("phone/grants"), &receiver, pairing).unwrap();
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
            root.path(),
            vec![group.into()],
        )
        .await;
        let request = if (5..=8).contains(&action) {
            signed_queue_or_setting_to(
                &fixture,
                &grant,
                &period,
                action,
                1,
                &"11".repeat(16),
                &"22".repeat(16),
            )
        } else if action == 9 {
            signed_stop_to(
                &fixture,
                &grant,
                &period,
                1,
                &"11".repeat(16),
                &"22".repeat(16),
            )
        } else if action == 4 {
            signed_answer_to(
                &fixture,
                &grant,
                &period,
                1,
                &"11".repeat(16),
                &"22".repeat(16),
            )
        } else {
            signed_send(&fixture, &grant, &period, 1)
        };
        let mut tampered = request.clone();
        tampered.expected_revision += 1;
        assert!(matches!(
            service
                .authority
                .begin_read(&phone.device_id, &tampered, Instant::now()),
            Err(Refusal::Unauthenticated)
        ));
        let result = service
            .authority
            .begin_read(&phone.device_id, &request, Instant::now());
        if group == "read" {
            assert!(matches!(result, Err(Refusal::OutOfScope)));
        } else {
            assert!(result.is_ok());
            assert!(matches!(
                service
                    .authority
                    .begin_read(&phone.device_id, &request, Instant::now()),
                Err(Refusal::Unauthenticated)
            ));
        }
    }
}

#[tokio::test]
async fn send_scope_comes_from_owner_and_is_rechecked_with_pairing() {
    let root = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    let receiver = "01".repeat(32);
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
    let service = Service::open(
        &root.path().join("phone/grants"),
        &receiver,
        pairing.clone(),
    )
    .unwrap();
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
        root.path(),
        vec!["operate_sessions".into()],
    )
    .await;
    let request = signed_send(&fixture, &grant, &period, 7);
    let permit = service
        .authority
        .begin_read(&phone.device_id, &request, Instant::now())
        .unwrap();
    let project = std::fs::canonicalize(root.path()).unwrap();
    let (identity, remaining) = service
        .authority
        .authorize_send(&permit, &pairing, &phone.credential, &project, "codex")
        .unwrap();
    assert!((1..=5_000).contains(&remaining));
    assert_eq!(identity.operation_id, request.operation_id);
    assert_eq!(identity.project, project.to_str().unwrap());
    assert_eq!(identity.agent, "codex");
    assert_eq!(identity.payload_hash, request.payload_hash);
    assert_eq!(identity.expected_revision, 7);
    assert!(matches!(
        service.authority.authorize_send(
            &permit,
            &pairing,
            &phone.credential,
            outside.path(),
            "codex",
        ),
        Err(Refusal::OutOfScope)
    ));
    assert!(matches!(
        service.authority.authorize_send(
            &permit,
            &pairing,
            &phone.credential,
            &project,
            "other-agent",
        ),
        Err(Refusal::OutOfScope)
    ));
    pairing.revoke(&phone.device_id).unwrap();
    assert!(matches!(
        service
            .authority
            .authorize_send(&permit, &pairing, &phone.credential, &project, "codex",),
        Err(Refusal::Revoked)
    ));
}

#[tokio::test]
async fn unlock_preflight_checks_proof_before_deciding_to_cut_a_period() {
    use crate::phone_control::{Proof, authority::Scope};

    let root = tempfile::tempdir().unwrap();
    let receiver = "01".repeat(32);
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
    let service = Service::open(&root.path().join("phone/grants"), &receiver, pairing).unwrap();
    let app = service.router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let grant = approve_scoped_grant(
        &service,
        &phone,
        &fixture,
        Scope {
            projects: vec![root.path().to_str().unwrap().into()],
            agents: vec!["codex".into()],
            groups: vec!["operate_sessions".into()],
        },
    );
    let get_proof = |challenge: &Value| -> Proof {
        serde_json::from_value(signed_unlock(&fixture, challenge)["proof"].clone()).unwrap()
    };
    let challenge_request = json!({"v":1,"type":"challenge","grant_id":grant.grant_id,
        "grant_revision":grant.grant_revision})
    .to_string();
    let (_, challenge) = post(
        app.clone(),
        "/v1/phone-control/challenge",
        &phone.credential,
        &challenge_request,
    )
    .await;
    let first = get_proof(&challenge);
    assert_eq!(
        service.authority.validate_unlock(&phone.device_id, &first),
        Ok((super::super::KeyRole::Act, false))
    );
    service
        .authority
        .unlock(
            &phone.device_id,
            &first,
            Instant::now(),
            crate::time::now_ms(),
        )
        .unwrap();
    let (_, challenge) = post(
        app,
        "/v1/phone-control/challenge",
        &phone.credential,
        &challenge_request,
    )
    .await;
    let next = get_proof(&challenge);
    assert_eq!(
        service.authority.validate_unlock(&phone.device_id, &next),
        Ok((super::super::KeyRole::Act, true))
    );
    let mut forged = next;
    forged.challenge = "00".repeat(32);
    assert_eq!(
        service.authority.validate_unlock(&phone.device_id, &forged),
        Err(Refusal::Unauthenticated)
    );
}

#[tokio::test]
async fn fenced_and_replayed_sends_do_not_renew_the_working_period() {
    for admitted in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let receiver = "01".repeat(32);
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let offer = pairing
            .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
        let service = Service::open(
            &root.path().join("phone/grants"),
            &receiver,
            pairing.clone(),
        )
        .unwrap();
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
            root.path(),
            vec!["operate_sessions".into()],
        )
        .await;
        let now = Instant::now();
        let first = signed_send(&fixture, &grant, &period, 200);
        let permit = service
            .authority
            .begin_read(
                &phone.device_id,
                &first,
                now + std::time::Duration::from_secs(60),
            )
            .unwrap();
        service
            .authority
            .finish_send_delivery(&permit, &pairing, &phone.credential, admitted, || true)
            .unwrap();
        let later = signed_send(&fixture, &grant, &period, 201);
        let result = service.authority.begin_read(
            &phone.device_id,
            &later,
            now + std::time::Duration::from_secs(301),
        );
        if admitted {
            assert!(result.is_ok());
        } else {
            assert!(matches!(result, Err(Refusal::Expired)));
        }
    }
}

#[tokio::test]
async fn replacement_dispatch_does_not_renew_phone_idle_time() {
    let root = tempfile::tempdir().unwrap();
    let receiver = "01".repeat(32);
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
    let service = Service::open(
        &root.path().join("phone/grants"),
        &receiver,
        pairing.clone(),
    )
    .unwrap();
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
        root.path(),
        vec!["operate_sessions".into()],
    )
    .await;
    let now = Instant::now();
    let request = signed_replacement_to(
        &fixture,
        &grant,
        &period,
        200,
        &"11".repeat(16),
        &"22".repeat(16),
        11,
    );
    let permit = service
        .authority
        .begin_read(
            &phone.device_id,
            &request,
            now + std::time::Duration::from_secs(60),
        )
        .unwrap();
    service
        .authority
        .finish_send_delivery(&permit, &pairing, &phone.credential, true, || true)
        .unwrap();
    let later = signed_send(&fixture, &grant, &period, 201);
    assert!(matches!(
        service.authority.begin_read(
            &phone.device_id,
            &later,
            now + std::time::Duration::from_secs(301)
        ),
        Err(Refusal::Expired)
    ));
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "One unlock sequence checks registration, replay and automatic replacement."
)]
async fn unlock_advertises_only_a_live_registered_controller_and_reconnects() {
    use crate::phone_control::{authority::Scope, personal_startup, socket::ControllerSocket};
    use tokio::{
        io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
        net::UnixStream,
    };

    async fn attach(path: &std::path::Path, token: &str) -> (UnixStream, String) {
        let mut peer = UnixStream::connect(path).await.unwrap();
        peer.write_all(
            format!(
                "{}\n",
                json!({"v":1,"type":"attach_write","capability":token})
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
        let controller = serde_json::from_str::<Value>(&line).unwrap()["controller_id"]
            .as_str()
            .unwrap()
            .to_owned();
        peer.write_all(
            format!(
                "{}\n",
                json!({"v":1,"type":"register","controller_id":controller,"nonce":"77".repeat(16)})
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
        assert_eq!(
            serde_json::from_str::<Value>(&line).unwrap()["type"],
            "registered"
        );
        (peer, controller)
    }
    let root = tempfile::tempdir().unwrap();
    let capture = root.path().join("louiselm/capture");
    let tls = capture.join("tls");
    let pairing = Arc::new(PairingRegistry::open(capture.join("pairing")).unwrap());
    let receiver = pairing
        .with_personal_receiver::<_, crate::PairingError>(|unbound| {
            assert!(unbound);
            let receiver = crate::TlsIdentity::load_or_create(&tls)
                .unwrap()
                .public_key_sha256()
                .to_owned();
            Ok((receiver.clone(), Some(receiver)))
        })
        .unwrap();
    let offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
    personal_startup::prepare(&capture, &receiver, &pairing).unwrap();
    let service = Service::open(
        &capture.join("phone-control/grants.json"),
        &receiver,
        pairing,
    )
    .unwrap();
    let app = service.router();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let grant = approve_scoped_grant(
        &service,
        &phone,
        &fixture,
        Scope {
            projects: vec![root.path().to_str().unwrap().into()],
            agents: vec!["codex".into()],
            groups: vec!["read".into(), "operate_sessions".into()],
        },
    );
    let socket = root.path().join("controller.sock");
    let capability = root.path().join("capability");
    let server = ControllerSocket::bind(&socket, &capability, service.controllers.clone())
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let server_task = tokio::spawn(server.serve());
    let (mut first, first_id) = attach(&socket, &token).await;
    let challenge_request = json!({"v":1,"type":"challenge","grant_id":grant.grant_id,
        "grant_revision":grant.grant_revision})
    .to_string();
    let (_, challenge) = post(
        app.clone(),
        "/v1/phone-control/challenge",
        &phone.credential,
        &challenge_request,
    )
    .await;
    let unlock = signed_unlock(&fixture, &challenge).to_string();
    let (_, result) = post(
        app.clone(),
        "/v1/phone-control/unlock",
        &phone.credential,
        &unlock,
    )
    .await;
    assert_eq!(result["send_supported"], true);
    assert!(service.controllers.contains(&first_id));
    let read = super::tests::history_period_for_key(&app, &phone, &fixture, &grant, true).await;
    let request =
        super::tests::signed_read(&fixture, &grant, &read, &first_id, &"22".repeat(16), 10);
    let response = tokio::spawn({
        let app = app.clone();
        let credential = phone.credential.clone();
        async move {
            post(
                app,
                "/v1/phone-control/request",
                &credential,
                &request.to_string(),
            )
            .await
        }
    });
    let mut line = String::new();
    BufReader::new(&mut first)
        .read_line(&mut line)
        .await
        .unwrap();
    let frame: Value = serde_json::from_str(&line).unwrap();
    let request = &frame["request"];
    let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":first_id,"subject_id":request["subject_id"],
        "operation_id":request["operation_id"],"revision":1,"status":"ready","entries":[],"next_before":0,"complete":true,
        "source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
    first
        .write_all(format!("{page}\n").as_bytes())
        .await
        .unwrap();
    assert_eq!(response.await.unwrap().1["operate_sessions"], true);
    let (_, replay) = post(
        app.clone(),
        "/v1/phone-control/unlock",
        &phone.credential,
        &unlock,
    )
    .await;
    assert_eq!(replay["code"], "unauthenticated");
    assert!(service.controllers.contains(&first_id));
    // Replacing an Act period before any gate is outstanding leaves the
    // previously reviewed exact controller registered.
    let (_, challenge) = post(
        app.clone(),
        "/v1/phone-control/challenge",
        &phone.credential,
        &challenge_request,
    )
    .await;
    let (_, result) = post(
        app.clone(),
        "/v1/phone-control/unlock",
        &phone.credential,
        &signed_unlock(&fixture, &challenge).to_string(),
    )
    .await;
    assert_eq!(result["send_supported"], true);
    assert!(service.controllers.contains(&first_id));

    // An unsettled registration still needs the same proactive cutoff.
    service
        .controllers
        .register_gate(&first_id, &"31".repeat(16), &"32".repeat(16), |_, _| Ok(()))
        .unwrap();
    let (_, challenge) = post(
        app.clone(),
        "/v1/phone-control/challenge",
        &phone.credential,
        &challenge_request,
    )
    .await;
    let replacement = signed_unlock(&fixture, &challenge).to_string();
    let pending = tokio::spawn({
        let app = app.clone();
        let credential = phone.credential.clone();
        async move { post(app, "/v1/phone-control/unlock", &credential, &replacement).await }
    });
    let mut byte = [0];
    assert_eq!(
        tokio::time::timeout(std::time::Duration::from_secs(2), first.read(&mut byte))
            .await
            .unwrap()
            .unwrap(),
        0
    );
    let (_second, second_id) = attach(&socket, &token).await;
    let (_, result) = pending.await.unwrap();
    assert_eq!(result["send_supported"], true);
    assert_ne!(first_id, second_id);
    let (_, ended) = post(
        app,
        "/v1/phone-control/end",
        &phone.credential,
        &json!({"v":1,"type":"end","grant_id":grant.grant_id,"grant_revision":grant.grant_revision,
            "period_id": result["period_id"]})
        .to_string(),
    )
    .await;
    assert_eq!(ended["type"], "ended");
    assert!(service.controllers.contains(&second_id));
    server_task.abort();
}

#[tokio::test]
async fn history_delivery_rechecks_the_pairing_after_archive_access() {
    let root = tempfile::tempdir().unwrap();
    let receiver = "01".repeat(32);
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
    crate::phone_control::evidence::initialize_receiver_fixture(
        &root.path().join("phone/action-evidence"),
        &root.path().join("tls/phone-action-evidence.json"),
        &receiver,
    );
    let service = Service::open(
        &root.path().join("phone/grants"),
        &receiver,
        pairing.clone(),
    )
    .unwrap();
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
        root.path(),
        vec!["read".into()],
    )
    .await;
    let signed = signed_history_page(&fixture, &grant, &period, None, 10, 100);
    let request: Request = serde_json::from_value(signed["request"].clone()).unwrap();
    let store = service.evidence.as_ref().as_ref().unwrap();
    let history = service
        .authority
        .read_history(store, &phone.device_id, &request, Instant::now())
        .unwrap();
    assert_eq!(
        service.authority.confirm_history(
            &phone.device_id,
            &request,
            &history,
            &pairing,
            &phone.credential
        ),
        Ok(())
    );
    pairing.revoke(&phone.device_id).unwrap();
    assert_eq!(
        service.authority.confirm_history(
            &phone.device_id,
            &request,
            &history,
            &pairing,
            &phone.credential
        ),
        Err(Refusal::Revoked)
    );
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "One journal sequence verifies all retained phases over signed history."
)]
async fn history_imports_durable_native_phases_for_the_original_action() {
    use crate::phone_control::{
        ActionEvidenceKind, ActionEvidenceStore, ActionIdentity, ActionOutcome, barrier::Barrier,
        personal_startup,
    };

    let root = tempfile::tempdir().unwrap();
    let capture = root.path().join("louiselm/capture");
    let tls = capture.join("tls");
    let pairing = Arc::new(PairingRegistry::open(capture.join("pairing")).unwrap());
    let receiver = pairing
        .with_personal_receiver::<_, crate::PairingError>(|unbound| {
            assert!(unbound);
            let receiver = crate::TlsIdentity::load_or_create(&tls)
                .unwrap()
                .public_key_sha256()
                .to_owned();
            Ok((receiver.clone(), Some(receiver)))
        })
        .unwrap();
    let offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
    personal_startup::prepare(&capture, &receiver, &pairing).unwrap();
    let service = Service::open(
        &capture.join("phone-control/grants.json"),
        &receiver,
        pairing,
    )
    .unwrap();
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
        root.path(),
        vec!["read".into()],
    )
    .await;
    let archive = service.evidence.as_ref().as_ref().unwrap();
    let generation = archive.bound_generation().unwrap().to_owned();
    let identity = ActionIdentity {
        operation_id: "10".repeat(16),
        receiver_identity: receiver.clone(),
        controller_id: "11".repeat(16),
        subject_id: "12".repeat(16),
        action: 3,
        payload_hash: "13".repeat(32),
        grant_id: grant.grant_id.clone(),
        grant_revision: grant.grant_revision,
        period_id: period.clone(),
        expected_revision: 9,
        project: std::fs::canonicalize(root.path())
            .unwrap()
            .to_str()
            .unwrap()
            .into(),
        agent: "codex".into(),
        recorded_at_ms: crate::time::now_ms(),
    };
    let owner_path = root.path().join("louiselm/workflow/phone-action-owner");
    for action in (3..=11).chain([13, 14, 51]) {
        let mut orphan = identity.clone();
        orphan.operation_id = format!("{action:02x}").repeat(16);
        orphan.action = action;
        if action == 51 {
            archive
                .reserve_session_creation(&generation, &orphan)
                .unwrap();
        } else {
            archive
                .reserve_session_prompt(&generation, &orphan, &[])
                .unwrap();
        }
        let lookup = signed_history(&fixture, &grant, &period, &orphan, 200 + u128::from(action));
        let (_, history) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &lookup.to_string(),
        )
        .await;
        assert_eq!(
            history["record"]["state"], "fenced_no_effect",
            "action {action}"
        );
    }
    archive
        .reserve_session_prompt(&generation, &identity, &[])
        .unwrap();
    let owner = ActionEvidenceStore::open_bound(
        &owner_path,
        tls.join("phone-action-owner.json"),
        &receiver,
        ActionEvidenceKind::Owner,
    )
    .unwrap();
    let barrier =
        Barrier::existing(&tls, &receiver, owner.bound_barrier().unwrap().clone()).unwrap();
    let accepted = ActionOutcome::Accepted {
        evidence: "14".repeat(32),
    };
    let dispatched = ActionOutcome::Dispatched {
        evidence: "15".repeat(32),
    };
    let completed = ActionOutcome::Completed {
        evidence: "16".repeat(32),
    };
    barrier
        .with_generation(&generation, || {
            owner.reserve_owner(&identity).unwrap();
            for phase in [&accepted, &dispatched, &completed] {
                owner
                    .report_under_barrier(&identity, phase, crate::time::now_ms())
                    .unwrap();
            }
        })
        .unwrap();
    drop(owner);
    let lookup = signed_history(&fixture, &grant, &period, &identity, 100);
    let (status, history) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &lookup.to_string(),
    )
    .await;
    assert_eq!(status, axum::http::StatusCode::OK);
    assert_eq!(history["record"]["operation_id"], identity.operation_id);
    assert_eq!(history["record"]["state"], "completed");
    assert_eq!(history["record"]["accepted_evidence"], "14".repeat(32));
    assert_eq!(history["record"]["dispatched_evidence"], "15".repeat(32));
    assert_eq!(history["record"]["completed_evidence"], "16".repeat(32));
    assert_eq!(
        archive.lookup(&identity.operation_id).unwrap().outcome,
        completed
    );

    let mut unresolved = identity.clone();
    unresolved.operation_id = "17".repeat(16);
    archive
        .reserve_session_prompt(&generation, &unresolved, &[])
        .unwrap();
    let owner = ActionEvidenceStore::open_bound(
        &owner_path,
        tls.join("phone-action-owner.json"),
        &receiver,
        ActionEvidenceKind::Owner,
    )
    .unwrap();
    barrier
        .with_generation(&generation, || {
            owner.reserve_owner(&unresolved).unwrap();
            for phase in [&accepted, &dispatched, &ActionOutcome::Unknown] {
                owner
                    .report_under_barrier(&unresolved, phase, crate::time::now_ms())
                    .unwrap();
            }
        })
        .unwrap();
    drop(owner);
    let lookup = signed_history(&fixture, &grant, &period, &unresolved, 101);
    let (status, history) = post(
        app.clone(),
        "/v1/phone-control/request",
        &phone.credential,
        &lookup.to_string(),
    )
    .await;
    assert_eq!(status, axum::http::StatusCode::OK);
    assert_eq!(history["record"]["state"], "unknown");
    assert_eq!(history["record"]["accepted_evidence"], "14".repeat(32));
    assert_eq!(history["record"]["dispatched_evidence"], "15".repeat(32));
    assert_eq!(history["record"]["completed_evidence"], "");

    drop(app);
    drop(service);
    std::fs::rename(&owner_path, owner_path.with_extension("lost")).unwrap();
    let pairing = Arc::new(PairingRegistry::open(capture.join("pairing")).unwrap());
    let restarted = Service::open(
        &capture.join("phone-control/grants.json"),
        &receiver,
        pairing,
    )
    .unwrap();
    let app = restarted.router();
    let period = history_period(&app, &phone, &fixture, &grant).await;
    for (operation, state, completed_evidence, sequence) in [
        (&identity, "completed", "16".repeat(32), 102),
        (&unresolved, "unknown", String::new(), 103),
    ] {
        let lookup = signed_history(&fixture, &grant, &period, operation, sequence);
        let (status, history) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &lookup.to_string(),
        )
        .await;
        assert_eq!(status, axum::http::StatusCode::OK);
        assert_eq!(history["record"]["operation_id"], operation.operation_id);
        assert_eq!(history["record"]["state"], state);
        assert_eq!(history["record"]["accepted_evidence"], "14".repeat(32));
        assert_eq!(history["record"]["dispatched_evidence"], "15".repeat(32));
        assert_eq!(history["record"]["completed_evidence"], completed_evidence);
        assert!(history["record"].get("payload").is_none());
    }
}

#[tokio::test]
async fn signed_send_reserves_before_dispatch_and_recovers_a_lost_reply() {
    send_scenarios(&[
        "accepted",
        "queued",
        "send_prior_accepted",
        "lost",
        "answer_accepted",
        "answer_lost",
        "answer_prior_accepted",
        "answer_declined",
        "answer_unknown",
        "stop_accepted",
        "stop_lost",
        "stop_prior_accepted",
        "replacement_start",
        "replacement_dispatch",
        "replacement_lost",
        "queue_cancel",
        "queue_move",
        "queue_replace",
        "queue_continue",
        "queue_lost",
        "queue_revoked",
        "queue_cutoff",
        "create_accepted",
        "create_lost",
        "create_revoked",
        "create_changed",
        "create_cutoff",
        "independent",
        "prior_completed",
        "damaged",
        "revoked",
    ])
    .await;
}

#[tokio::test]
async fn refused_before_reservation_can_be_excluded_by_signed_lookup() {
    send_scenarios(&["dependent"]).await;
}

#[tokio::test]
async fn lost_prior_editor_recovers_before_independence() {
    send_scenarios(&["orphan", "old_begun"]).await;
}

#[tokio::test(start_paused = true)]
async fn lost_prepare_timeout_excludes_late_begin() {
    send_scenarios(&["prepare_timeout"]).await;
}

#[tokio::test(start_paused = true)]
async fn lost_prepare_gate_failure_excludes_late_begin() {
    send_scenarios(&["gate_failure", "prepare_timeout_after_end"]).await;
}

/// Read the controller's next frame. A receiver that refuses early sends none.
async fn next_frame<R: tokio::io::AsyncBufRead + Unpin>(
    reader: &mut R,
    line: &mut String,
    scenario: &str,
    expected: &str,
) -> usize {
    use tokio::io::AsyncBufReadExt;

    line.clear();
    // Longer than the service's own deadlines, so those settle first.
    tokio::time::timeout(std::time::Duration::from_secs(15), reader.read_line(line))
        .await
        .unwrap_or_else(|_| panic!("{scenario}: no {expected} within 15 seconds"))
        .unwrap()
}

#[expect(
    clippy::too_many_lines,
    reason = "One disposable receiver sequence covers admission, lost reply, and replay."
)]
async fn send_scenarios(scenarios: &[&str]) {
    use crate::phone_control::owner_journal::{self, Begin};
    use crate::phone_control::{
        ActionEvidenceError, ActionEvidenceKind, ActionEvidenceStore, ActionIdentity,
        ActionOutcome, barrier::Barrier, personal_startup, socket::ControllerSocket,
    };
    use tokio::{
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
        net::UnixStream,
    };

    'scenario: for &scenario in scenarios {
        let lose_reply = matches!(
            scenario,
            "lost"
                | "answer_lost"
                | "answer_unknown"
                | "stop_lost"
                | "replacement_lost"
                | "queue_lost"
                | "create_lost"
        );
        let is_answer = scenario.starts_with("answer_");
        let is_stop = scenario.starts_with("stop_");
        let queue_action = match scenario {
            "queue_cancel" | "queue_lost" | "queue_revoked" => Some(5),
            "queue_move" => Some(6),
            "queue_replace" => Some(7),
            "queue_continue" | "queue_cutoff" => Some(8),
            _ => None,
        };
        let replacement_action = match scenario {
            "replacement_start" => Some(10),
            "replacement_dispatch" | "replacement_lost" => Some(11),
            _ => None,
        };
        let is_create = scenario.starts_with("create_");
        let declined = scenario == "answer_declined";
        let root = tempfile::tempdir().unwrap();
        let capture = root.path().join("louiselm/capture");
        let tls = capture.join("tls");
        let pairing = Arc::new(PairingRegistry::open(capture.join("pairing")).unwrap());
        let receiver = pairing
            .with_personal_receiver::<_, crate::PairingError>(|unbound| {
                assert!(unbound);
                let receiver = crate::TlsIdentity::load_or_create(&tls)
                    .unwrap()
                    .public_key_sha256()
                    .to_owned();
                Ok((receiver.clone(), Some(receiver)))
            })
            .unwrap();
        let offer = pairing
            .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "fixture", 1_001).unwrap();
        personal_startup::prepare(&capture, &receiver, &pairing).unwrap();
        let service = Service::open(
            &capture.join("phone-control/grants.json"),
            &receiver,
            pairing,
        )
        .unwrap();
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
            root.path(),
            vec!["read".into(), "operate_sessions".into()],
        )
        .await;
        let socket = root.path().join("controller.sock");
        let capability = root.path().join("capability");
        let server = ControllerSocket::bind(&socket, &capability, service.controllers.clone())
            .await
            .unwrap();
        let token = std::fs::read_to_string(&capability).unwrap();
        let server_task = tokio::spawn(server.serve());
        let mut peer = UnixStream::connect(&socket).await.unwrap();
        peer.write_all(
            format!(
                "{}\n",
                json!({"v":1,"type":"attach_write","capability":token})
            )
            .as_bytes(),
        )
        .await
        .unwrap();
        let mut line = String::new();
        next_frame(
            &mut BufReader::new(&mut peer),
            &mut line,
            scenario,
            "registration offer",
        )
        .await;
        let offer: Value = serde_json::from_str(&line).unwrap();
        let controller = offer["controller_id"].as_str().unwrap().to_owned();
        let generation = offer["generation"].as_str().unwrap().to_owned();
        peer.write_all(
            format!(
                "{}\n",
                json!({"v":1,"type":"register","controller_id":controller,"nonce":"77".repeat(16)})
            )
            .as_bytes(),
        )
        .await
        .unwrap();
        next_frame(
            &mut BufReader::new(&mut peer),
            &mut line,
            scenario,
            "registration",
        )
        .await;
        assert_eq!(
            serde_json::from_str::<Value>(&line).unwrap()["type"],
            "registered"
        );
        let subject = "22".repeat(16);
        let project_path = if is_create {
            let project = root.path().join("project");
            std::fs::create_dir(&project).unwrap();
            project
        } else {
            root.path().to_path_buf()
        };
        let project_id = service
            .authority
            .register_project(project_path.to_str().unwrap(), &grant.project_root_ids)
            .unwrap();
        let request = if is_create {
            signed_create_to(
                &fixture,
                &grant,
                &period,
                123,
                &controller,
                &subject,
                &project_id,
            )
        } else if let Some(action) = queue_action {
            signed_queue_or_setting_to(
                &fixture,
                &grant,
                &period,
                action,
                123,
                &controller,
                &subject,
            )
        } else if let Some(action) = replacement_action {
            signed_replacement_to(
                &fixture,
                &grant,
                &period,
                123,
                &controller,
                &subject,
                action,
            )
        } else if is_stop {
            signed_stop_to(&fixture, &grant, &period, 123, &controller, &subject)
        } else if is_answer {
            signed_answer_to(&fixture, &grant, &period, 123, &controller, &subject)
        } else {
            signed_send_to(&fixture, &grant, &period, 123, &controller, &subject)
        };
        let archive = service.evidence.as_ref().as_ref().unwrap();
        let old_operation = "09".repeat(16);
        if matches!(
            scenario,
            "orphan"
                | "old_begun"
                | "independent"
                | "dependent"
                | "prior_completed"
                | "send_prior_accepted"
                | "answer_prior_accepted"
                | "stop_prior_accepted"
        ) {
            let old = ActionIdentity {
                operation_id: old_operation.clone(),
                receiver_identity: receiver.clone(),
                controller_id: if matches!(scenario, "orphan" | "old_begun") {
                    "ab".repeat(16)
                } else {
                    controller.clone()
                },
                subject_id: if matches!(
                    scenario,
                    "dependent"
                        | "prior_completed"
                        | "send_prior_accepted"
                        | "answer_prior_accepted"
                        | "stop_prior_accepted"
                ) {
                    subject.clone()
                } else {
                    "08".repeat(16)
                },
                action: 3,
                payload_hash: "07".repeat(32),
                grant_id: grant.grant_id.clone(),
                grant_revision: grant.grant_revision,
                period_id: period.clone(),
                expected_revision: 1,
                project: std::fs::canonicalize(root.path())
                    .unwrap()
                    .to_str()
                    .unwrap()
                    .into(),
                agent: "codex".into(),
                recorded_at_ms: crate::time::now_ms(),
            };
            archive
                .reserve_session_prompt(&generation, &old, &[])
                .unwrap();
            if matches!(scenario, "independent" | "dependent" | "old_begun") {
                let owner = ActionEvidenceStore::open_bound(
                    root.path().join("louiselm/workflow/phone-action-owner"),
                    tls.join("phone-action-owner.json"),
                    &receiver,
                    ActionEvidenceKind::Owner,
                )
                .unwrap();
                Barrier::existing(&tls, &receiver, owner.bound_barrier().unwrap().clone())
                    .unwrap()
                    .with_generation(&generation, || owner.reserve_owner(&old))
                    .unwrap()
                    .unwrap();
            }
            if scenario == "old_begun" {
                let mut independent = vec![old.operation_id.clone()];
                for index in 100..150 {
                    let mut another = old.clone();
                    another.operation_id = format!("{index:02x}").repeat(16);
                    another.subject_id.clone_from(&another.operation_id);
                    archive
                        .reserve_session_prompt(&generation, &another, &independent)
                        .unwrap();
                    owner_journal::with_generation(
                        &root.path().join("louiselm/workflow/phone-action-owner"),
                        Some(&generation),
                        |journal| journal.begin(&another),
                    )
                    .unwrap();
                    independent.push(another.operation_id);
                }
            }
            if matches!(
                scenario,
                "prior_completed"
                    | "send_prior_accepted"
                    | "answer_prior_accepted"
                    | "stop_prior_accepted"
            ) {
                let accepted = ActionOutcome::Accepted {
                    evidence: "a1".repeat(32),
                };
                archive
                    .report(&old, &accepted, crate::time::now_ms())
                    .unwrap();
                let owner_path = root.path().join("louiselm/workflow/phone-action-owner");
                let owner = ActionEvidenceStore::open_bound(
                    &owner_path,
                    tls.join("phone-action-owner.json"),
                    &receiver,
                    ActionEvidenceKind::Owner,
                )
                .unwrap();
                let barrier =
                    Barrier::existing(&tls, &receiver, owner.bound_barrier().unwrap().clone())
                        .unwrap();
                barrier
                    .with_generation(&generation, || {
                        owner.reserve_owner(&old).unwrap();
                        owner
                            .report_under_barrier(&old, &accepted, crate::time::now_ms())
                            .unwrap();
                        if scenario == "prior_completed" {
                            owner
                                .report_under_barrier(
                                    &old,
                                    &ActionOutcome::Completed {
                                        evidence: "a2".repeat(32),
                                    },
                                    crate::time::now_ms(),
                                )
                                .unwrap();
                        }
                    })
                    .unwrap();
            }
        }
        let body = json!({"v":1,"type":"request","request":request}).to_string();
        if matches!(scenario, "revoked" | "create_revoked" | "queue_revoked") {
            service
                .controllers
                .cutoff(
                    crate::phone_control::barrier_log::CutoffKind::Disable,
                    &phone.device_id,
                    || service.authority.disable(&phone.device_id),
                )
                .unwrap();
            let (_, denied) =
                post(app, "/v1/phone-control/request", &phone.credential, &body).await;
            assert_eq!(denied["code"], "revoked");
            assert!(!archive.is_reserved(&request.operation_id).unwrap());
            server_task.abort();
            continue;
        }
        if scenario == "damaged" {
            std::fs::write(tls.join("phone-action-owner.json"), b"damaged").unwrap();
            let (_, denied) =
                post(app, "/v1/phone-control/request", &phone.credential, &body).await;
            assert_eq!(denied["code"], "unavailable");
            assert!(!archive.is_reserved(&request.operation_id).unwrap());
            server_task.abort();
            continue;
        }
        let pending = tokio::spawn({
            let app = app.clone();
            let credential = phone.credential.clone();
            let body = body.clone();
            async move { post(app, "/v1/phone-control/request", &credential, &body).await }
        });
        let mut reader = BufReader::new(peer);
        next_frame(&mut reader, &mut line, scenario, "first frame").await;
        let project = std::fs::canonicalize(&project_path)
            .unwrap()
            .to_str()
            .unwrap()
            .to_owned();
        if !is_create {
            let scope: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(scope["type"], "action_scope");
            let answer = json!({"v":1,"type":"action_scope","controller_id":controller,"subject_id":subject,
                "operation_id":request.operation_id,"project":project,"agent":"codex"});
            reader
                .get_mut()
                .write_all(format!("{answer}\n").as_bytes())
                .await
                .unwrap();
        }
        let probes = match scenario {
            "independent" | "dependent" => 1,
            "old_begun" => 2,
            _ => 0,
        };
        for page in 0..probes {
            next_frame(&mut reader, &mut line, scenario, "independence probe").await;
            let probe: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(probe["type"], "action_independence");
            let records = probe["unknowns"].as_array().unwrap();
            if page == 0 {
                assert_eq!(records[0]["operation_id"], old_operation);
            }
            assert_eq!(
                records.len(),
                if scenario == "old_begun" && page == 0 {
                    50
                } else {
                    1
                }
            );
            let independent: Vec<_> = records
                .iter()
                .filter(|_| scenario != "dependent")
                .map(|item| &item["operation_id"])
                .collect();
            let proof = json!({"v":1,"type":"action_independence","controller_id":controller,
                "subject_id":subject,"operation_id":request.operation_id,"independent":independent});
            reader
                .get_mut()
                .write_all(format!("{proof}\n").as_bytes())
                .await
                .unwrap();
            if scenario == "dependent" {
                let (_, denied) = pending.await.unwrap();
                assert_eq!(denied["code"], "unavailable");
                assert!(!archive.is_reserved(&request.operation_id).unwrap());
                let mut late = archive.lookup(&old_operation).unwrap().identity;
                late.operation_id.clone_from(&request.operation_id);
                late.payload_hash.clone_from(&request.payload_hash);
                late.expected_revision = 7;
                for sequence in [124, 125] {
                    let lookup = signed_history(&fixture, &grant, &period, &late, sequence);
                    let (_, result) = post(
                        app.clone(),
                        "/v1/phone-control/request",
                        &phone.credential,
                        &lookup.to_string(),
                    )
                    .await;
                    assert_eq!(result["type"], "action_excluded");
                    assert_eq!(result["operation_id"], late.operation_id);
                    assert_eq!(result["evidence"].as_str().unwrap().len(), 64);
                }
                assert!(archive.is_reserved(&late.operation_id).unwrap());
                assert_eq!(
                    archive.reserve_session_prompt(
                        &generation,
                        &late,
                        std::slice::from_ref(&old_operation)
                    ),
                    Err(ActionEvidenceError::Conflict)
                );
                let owner_path = root.path().join("louiselm/workflow/phone-action-owner");
                assert!(
                    owner_journal::with_generation(&owner_path, Some(&generation), |journal| {
                        journal.begin(&late)
                    })
                    .is_err()
                );
                server_task.abort();
                continue 'scenario;
            }
        }
        if !is_create {
            next_frame(&mut reader, &mut line, scenario, "action frame").await;
        }
        let frame: Value = serde_json::from_str(&line).unwrap();
        if scenario == "orphan" {
            assert!(
                matches!(
                    archive.lookup(&old_operation).unwrap().outcome,
                    ActionOutcome::FencedNoEffect { .. }
                ),
                "prior editor still blocks dispatch"
            );
        } else if scenario == "old_begun" {
            assert_eq!(
                archive.lookup(&old_operation).unwrap().outcome,
                ActionOutcome::Unknown
            );
        }
        assert_eq!(
            frame["type"],
            if is_create {
                "create_session"
            } else if let Some(action) = queue_action {
                match action {
                    5 => "queue_cancel",
                    6 => "queue_move",
                    7 => "queue_replace",
                    8 => "queue_continue",
                    _ => unreachable!(),
                }
            } else if replacement_action == Some(10) {
                "stop_and_send"
            } else if replacement_action == Some(11) {
                "dispatch_replacement"
            } else if is_stop {
                "stop_turn"
            } else if is_answer {
                "answer_question"
            } else {
                "send_prompt"
            }
        );
        if scenario == "prior_completed" {
            assert!(matches!(
                archive.lookup(&old_operation).unwrap().outcome,
                ActionOutcome::Completed { .. }
            ));
        }
        assert_eq!(frame["request"]["payload"], request.payload);
        if is_create {
            assert_eq!(
                frame["create_project"],
                json!({"id":project_id,"path":project,"agent":"codex"})
            );
        }
        crate::phone_control::verify_phone_control_frame(line.trim_end().as_bytes(), &receiver)
            .unwrap();
        let reserved = archive.lookup(&request.operation_id).unwrap();
        assert_eq!(reserved.outcome, ActionOutcome::Unknown);
        assert_eq!(reserved.identity.project, project);
        assert_eq!(reserved.identity.agent, "codex");
        let owner_path = root.path().join("louiselm/workflow/phone-action-owner");
        let prepared = json!({"v":1,"type":"action_prepared","controller_id":controller,
            "subject_id":subject,"operation_id":request.operation_id});
        if matches!(
            scenario,
            "prepare_timeout" | "gate_failure" | "prepare_timeout_after_end"
        ) {
            let lookup = signed_history(&fixture, &grant, &period, &reserved.identity, 124);
            let (_, history) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &lookup.to_string(),
            )
            .await;
            assert_eq!(history["record"]["state"], "unknown");
            if scenario != "prepare_timeout" {
                service
                    .authority
                    .end_act_period(
                        &phone.device_id,
                        &grant.grant_id,
                        grant.grant_revision,
                        &period,
                    )
                    .unwrap();
            }
            if scenario == "gate_failure" {
                reader
                    .get_mut()
                    .write_all(format!("{prepared}\n").as_bytes())
                    .await
                    .unwrap();
            }
            // Paused Tokio time advances through the service deadlines on idle.
            // Keep an independent bound in case the controller never times out.
            let (_, denied) = tokio::time::timeout(std::time::Duration::from_secs(11), pending)
                .await
                .expect("prepare did not settle within the dispatch bound")
                .unwrap();
            assert_eq!(denied["type"], "error");
            assert_eq!(
                denied["code"],
                if scenario == "gate_failure" {
                    "revoked"
                } else {
                    "unavailable"
                }
            );
            let read = next_frame(&mut reader, &mut line, scenario, "closed connection").await;
            assert_eq!(read, 0, "no commit");
            assert!(
                matches!(
                    archive.lookup(&request.operation_id).unwrap().outcome,
                    ActionOutcome::FencedNoEffect { .. }
                ),
                "{scenario}: archive stayed unknown"
            );
            if scenario != "gate_failure" {
                assert!(
                    reader
                        .get_mut()
                        .write_all(format!("{prepared}\n").as_bytes())
                        .await
                        .is_err()
                );
            }

            // Fresh journal opens model reattach and restart. A second
            // editor cannot reuse the operation against another subject.
            for controller_id in [&controller, &"fe".repeat(16)] {
                let mut late = reserved.identity.clone();
                late.recorded_at_ms += 1;
                late.controller_id.clone_from(controller_id);
                let result =
                    owner_journal::with_generation(&owner_path, Some(&generation), |journal| {
                        journal.begin(&late)
                    });
                if controller_id == &controller {
                    assert_eq!(
                        result,
                        Ok(Begin::Existing(
                            archive.lookup(&request.operation_id).unwrap().outcome
                        ))
                    );
                } else {
                    assert_eq!(result, Err(ActionEvidenceError::Conflict));
                }
            }
            server_task.abort();
            continue;
        }
        let owner = ActionEvidenceStore::open_bound(
            &owner_path,
            tls.join("phone-action-owner.json"),
            &receiver,
            ActionEvidenceKind::Owner,
        )
        .unwrap();
        let barrier =
            Barrier::existing(&tls, &receiver, owner.bound_barrier().unwrap().clone()).unwrap();
        barrier
            .with_generation(&generation, || owner.reserve_owner(&reserved.identity))
            .unwrap()
            .unwrap();
        drop(owner);
        if scenario == "create_changed" {
            std::fs::rename(&project_path, root.path().join("old-project")).unwrap();
            std::fs::create_dir(&project_path).unwrap();
        }
        reader
            .get_mut()
            .write_all(format!("{prepared}\n").as_bytes())
            .await
            .unwrap();
        if scenario == "create_changed" {
            let (_, denied) = pending.await.unwrap();
            assert_ne!(denied["type"], "action_history");
            assert_eq!(
                archive.lookup(&request.operation_id).unwrap().outcome,
                ActionOutcome::Unknown
            );
            line.clear();
            let next = tokio::time::timeout(
                std::time::Duration::from_secs(1),
                reader.read_line(&mut line),
            )
            .await;
            assert!(
                matches!(next, Ok(Ok(0))),
                "{scenario}: a replaced project must never receive a gate: {line}"
            );
            server_task.abort();
            continue;
        }
        next_frame(&mut reader, &mut line, scenario, "commit").await;
        let commit: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(commit["type"], "action_commit");
        assert_eq!(commit["v"], 2);
        assert_eq!(commit["operation_id"], request.operation_id);
        assert!((1..=5_000).contains(&commit["remaining_ms"].as_u64().unwrap()));
        if matches!(scenario, "create_cutoff" | "queue_cutoff") {
            service
                .controllers
                .cutoff(
                    crate::phone_control::barrier_log::CutoffKind::Disable,
                    &phone.device_id,
                    || service.authority.disable(&phone.device_id),
                )
                .unwrap();
            let (_, denied) = pending.await.unwrap();
            assert_ne!(denied["type"], "action_history");
            assert_eq!(
                archive.lookup(&request.operation_id).unwrap().outcome,
                ActionOutcome::Unknown
            );
            line.clear();
            let next = tokio::time::timeout(
                std::time::Duration::from_secs(1),
                reader.read_line(&mut line),
            )
            .await;
            assert!(
                matches!(next, Ok(Ok(0))),
                "{scenario}: revocation must close the pending gate: {line}"
            );
            server_task.abort();
            continue;
        }
        if !declined {
            let witness = json!({"v":2,"type":"gate_use","controller_id":controller,
                "operation_id":request.operation_id,"gate_id":commit["gate_id"]});
            reader
                .get_mut()
                .write_all(format!("{witness}\n").as_bytes())
                .await
                .unwrap();
        }
        let outcome = if declined {
            ActionOutcome::FencedNoEffect {
                evidence: "88".repeat(32),
            }
        } else if queue_action.is_some() {
            ActionOutcome::Completed {
                evidence: "88".repeat(32),
            }
        } else if scenario == "queued" {
            ActionOutcome::Queued {
                evidence: "88".repeat(32),
            }
        } else if scenario == "replacement_dispatch" || scenario == "replacement_lost" {
            ActionOutcome::Dispatched {
                evidence: "88".repeat(32),
            }
        } else {
            ActionOutcome::Accepted {
                evidence: "88".repeat(32),
            }
        };
        let owner = ActionEvidenceStore::open_bound(
            &owner_path,
            tls.join("phone-action-owner.json"),
            &receiver,
            ActionEvidenceKind::Owner,
        )
        .unwrap();
        if scenario != "answer_unknown" {
            barrier
                .with_generation(&generation, || {
                    owner.report_under_barrier(&reserved.identity, &outcome, crate::time::now_ms())
                })
                .unwrap()
                .unwrap();
        }
        drop(owner);
        if lose_reply {
            drop(reader);
        } else {
            let result = json!({"v":1,"type":"action_result","operation_id":request.operation_id,
                "state":if declined {"fenced_no_effect"} else if queue_action.is_some() {"completed"} else if scenario == "queued" {"queued"} else if scenario == "replacement_dispatch" || scenario == "replacement_lost" {"dispatched"} else {"accepted"},
                "code":if declined {"stale_subject"} else {""},"evidence":"88".repeat(32)});
            reader
                .get_mut()
                .write_all(format!("{result}\n").as_bytes())
                .await
                .unwrap();
        }
        let (_, response) = pending.await.unwrap();
        if lose_reply {
            assert_eq!(response["code"], "unavailable");
            assert_eq!(
                archive.lookup(&request.operation_id).unwrap().outcome,
                ActionOutcome::Unknown
            );
        } else {
            assert_eq!(response["type"], "action_history");
            assert_eq!(response["request_id"], request.operation_id);
            assert_eq!(
                response["record"]["state"],
                if declined {
                    "fenced_no_effect"
                } else if queue_action.is_some() {
                    "completed"
                } else if scenario == "queued" {
                    "queued"
                } else if scenario == "replacement_dispatch" || scenario == "replacement_lost" {
                    "dispatched"
                } else {
                    "accepted"
                }
            );
            assert_eq!(
                archive.lookup(&request.operation_id).unwrap().outcome,
                outcome
            );
        }
        let (_, replay) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &body,
        )
        .await;
        assert_ne!(
            replay["record"]["state"], "accepted",
            "a replay must not dispatch again"
        );
        let lookup = signed_history(&fixture, &grant, &period, &reserved.identity, 124);
        let (_, history) = post(
            app,
            "/v1/phone-control/request",
            &phone.credential,
            &lookup.to_string(),
        )
        .await;
        assert_eq!(history["record"]["operation_id"], request.operation_id);
        let expected_state = if scenario == "answer_unknown" {
            "unknown"
        } else if declined {
            "fenced_no_effect"
        } else if queue_action.is_some() {
            "completed"
        } else if scenario == "queued" {
            "queued"
        } else if scenario == "replacement_dispatch" || scenario == "replacement_lost" {
            "dispatched"
        } else {
            "accepted"
        };
        assert_eq!(history["record"]["state"], expected_state);
        if let Some(action) = replacement_action {
            let replacement_data = &history["record"]["replacement"];
            assert_eq!(replacement_data["target_turn_id"], "44".repeat(16));
            if action == 11 {
                assert_eq!(replacement_data["entry_id"], "55".repeat(16));
                assert_eq!(replacement_data["original_operation_id"], "66".repeat(16));
            }
        }
        assert_eq!(
            archive.lookup(&request.operation_id).unwrap().outcome,
            if scenario == "answer_unknown" {
                ActionOutcome::Unknown
            } else {
                outcome.clone()
            }
        );
        if queue_action.is_some() {
            let mut altered = reserved.identity.clone();
            altered.payload_hash = "ab".repeat(32);
            assert_eq!(
                archive.reserve_session_prompt(&generation, &altered, &[]),
                Err(ActionEvidenceError::Conflict)
            );
        }
        server_task.abort();
        if queue_action.is_some() {
            assert!(server_task.await.unwrap_err().is_cancelled());
            drop(service);
            let reopened = ActionEvidenceStore::open_bound(
                capture.join("phone-control/action-evidence"),
                tls.join("phone-action-evidence.json"),
                &receiver,
                ActionEvidenceKind::Archive,
            )
            .unwrap();
            assert_eq!(
                reopened.lookup(&request.operation_id).unwrap().outcome,
                outcome
            );
        }
    }
}
