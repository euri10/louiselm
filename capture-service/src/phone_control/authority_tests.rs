//! Authority, grant and challenge behavior.

use std::{
    path::Path,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use aws_lc_rs::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::super::{ActionEvidenceStore, ActionIdentity, Proof, Request, fixed, prefix};
use super::{
    Authority, GrantInspection, History, IssuedChallenge, Lease, LegacyScopeApproval, Refusal,
    Scope, StoredGrant, grant_scope_hash, read_stored_state, validate_scope,
};
use crate::hex::lower_hex;

const FIXTURE: &str = include_str!("../../../android/app/src/test/resources/phone-control-v1.json");

fn unhex(text: &str) -> Vec<u8> {
    text.as_bytes()
        .as_chunks::<2>()
        .0
        .iter()
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect()
}

fn signed_proof(grant: &StoredGrant, challenge: &IssuedChallenge) -> Proof {
    signed_proof_for_key(grant, challenge, false)
}

fn signed_proof_for_key(grant: &StoredGrant, challenge: &IssuedChallenge, read: bool) -> Proof {
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let enrolled_hash = fixture[if read { "read_proof" } else { "proof" }]["enrolled_key_hash"]
        .as_str()
        .unwrap();
    let working_key = fixture["keys"]["working"]["sec1"].as_str().unwrap();
    let mut transcript = prefix(1);
    transcript.extend(fixed::<16>(&grant.grant_id).unwrap());
    transcript.extend(grant.grant_revision.to_be_bytes());
    transcript.extend(fixed::<32>(enrolled_hash).unwrap());
    transcript.extend(fixed::<32>(&challenge.receiver_identity).unwrap());
    transcript.extend(fixed::<16>(&challenge.challenge_id).unwrap());
    transcript.extend(fixed::<32>(&challenge.challenge).unwrap());
    transcript.extend(fixed::<65>(working_key).unwrap());
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(
            fixture["keys"][if read { "read" } else { "enrolled" }]["pkcs8"]
                .as_str()
                .unwrap(),
        ),
    )
    .unwrap();
    let signature = key.sign(&SystemRandom::new(), &transcript).unwrap();
    Proof {
        grant_id: grant.grant_id.clone(),
        grant_revision: grant.grant_revision,
        enrolled_key_hash: enrolled_hash.to_owned(),
        receiver_identity: challenge.receiver_identity.clone(),
        challenge_id: challenge.challenge_id.clone(),
        challenge: challenge.challenge.clone(),
        working_key: working_key.to_owned(),
        signature: lower_hex(signature.as_ref()),
    }
}

fn signed_request(grant: &StoredGrant, lease: &Lease, interaction: u8, operation: u128) -> Request {
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let controller = fixture["request"]["controller_id"].as_str().unwrap();
    let subject = fixture["request"]["subject_id"].as_str().unwrap();
    let payload = fixture["request"]["payload"].as_str().unwrap();
    let payload_hash = fixture["request"]["payload_hash"].as_str().unwrap();
    let operation_id = format!("{operation:032x}");
    let mut transcript = prefix(2);
    transcript.extend(fixed::<16>(&grant.grant_id).unwrap());
    transcript.extend(grant.grant_revision.to_be_bytes());
    transcript.extend(fixed::<16>(&lease.period_id).unwrap());
    transcript.extend(fixed::<32>(&grant.receiver_identity).unwrap());
    transcript.extend(fixed::<16>(controller).unwrap());
    transcript.extend(fixed::<16>(subject).unwrap());
    transcript.push(1);
    transcript.extend(fixed::<32>(payload_hash).unwrap());
    transcript.extend(fixed::<16>(&operation_id).unwrap());
    transcript.extend(0_u64.to_be_bytes());
    transcript.push(interaction);
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    let signature = key.sign(&SystemRandom::new(), &transcript).unwrap();
    Request {
        grant_id: grant.grant_id.clone(),
        grant_revision: grant.grant_revision,
        period_id: lease.period_id.clone(),
        receiver_identity: grant.receiver_identity.clone(),
        controller_id: controller.to_owned(),
        subject_id: subject.to_owned(),
        action: 1,
        payload: payload.to_owned(),
        payload_hash: payload_hash.to_owned(),
        operation_id,
        expected_revision: 0,
        interaction: u64::from(interaction),
        signature: lower_hex(signature.as_ref()),
    }
}

fn signed_history(
    grant: &StoredGrant,
    lease: &Lease,
    original: &ActionIdentity,
    operation: u128,
) -> Request {
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let mut request = signed_request(grant, lease, 0, operation);
    request.action = 2;
    request.controller_id.clone_from(&original.controller_id);
    request.subject_id.clone_from(&original.subject_id);
    request.payload = format!("00{}", original.operation_id);
    request.payload_hash = lower_hex(&Sha256::digest(unhex(&request.payload)));
    let mut bytes = prefix(2);
    bytes.extend(fixed::<16>(&request.grant_id).unwrap());
    bytes.extend(request.grant_revision.to_be_bytes());
    bytes.extend(fixed::<16>(&request.period_id).unwrap());
    bytes.extend(fixed::<32>(&request.receiver_identity).unwrap());
    bytes.extend(fixed::<16>(&request.controller_id).unwrap());
    bytes.extend(fixed::<16>(&request.subject_id).unwrap());
    bytes.push(2);
    bytes.extend(fixed::<32>(&request.payload_hash).unwrap());
    bytes.extend(fixed::<16>(&request.operation_id).unwrap());
    bytes.extend(request.expected_revision.to_be_bytes());
    bytes.push(0);
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    request.signature = lower_hex(key.sign(&SystemRandom::new(), &bytes).unwrap().as_ref());
    request
}

fn unlocked(authority: &Authority, grant: &StoredGrant, now: Instant) -> Lease {
    let challenge = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    authority
        .unlock("phone", &signed_proof(grant, &challenge), now, 1_000)
        .unwrap()
}

fn clocked_authority(directory: &Path) -> (Authority, Arc<AtomicU64>) {
    let ticks = Arc::new(AtomicU64::new(10_000));
    let source = Arc::clone(&ticks);
    let authority = Authority::open_with_clock(
        &directory.join("grants"),
        &"01".repeat(32),
        Arc::new(move || {
            Ok(super::sleep_clock::Sample {
                centiseconds: source.load(Ordering::SeqCst),
                namespace: "time:[1]".into(),
            })
        }),
    )
    .unwrap();
    (authority, ticks)
}

fn approved(authority: &Authority, project: &Path, now: Instant) -> StoredGrant {
    approved_with_groups(authority, project, now, vec!["read".into()])
}

fn approved_with_groups(
    authority: &Authority,
    project: &Path,
    now: Instant,
    groups: Vec<String>,
) -> StoredGrant {
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let offer = authority.start("phone", now, 1_000).unwrap();
    authority
        .submit(
            "phone",
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            read_key,
            now,
        )
        .unwrap();
    authority
        .approve(
            "phone",
            &offer.enrollment_id,
            key,
            read_key,
            Scope {
                projects: vec![project.to_str().unwrap().to_owned()],
                agents: vec!["codex".into()],
                groups,
            },
            &[],
            now,
        )
        .unwrap()
}

#[test]
fn project_offer_uses_one_reviewed_directory_and_preserves_history_on_withdrawal() {
    use std::fs;
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("grants");
    let project = temp.path().join("chosen");
    fs::create_dir_all(project.join("child")).unwrap();
    let name = project.to_str().unwrap();
    let receiver = "01".repeat(32);
    let authority = Authority::open(&path, &receiver).unwrap();
    let grant = approved_with_groups(
        &authority,
        temp.path(),
        Instant::now(),
        vec!["read".into(), "operate_sessions".into()],
    );
    let other = authority.register_root(name).unwrap();
    let id = authority
        .register_project(name, std::slice::from_ref(&other))
        .unwrap();
    assert!(
        authority
            .resolve_create_project(&grant, &id, "codex")
            .is_err()
    );
    let review = authority.project_offer(name, "").unwrap();
    assert_eq!(review.len(), 1);
    assert!(!review[0].offered);
    assert!(
        authority
            .project_offer(project.join("child").to_str().unwrap(), &review[0].review)
            .is_err()
    );
    assert!(
        authority
            .resolve_create_project(&grant, &id, "codex")
            .is_err()
    );
    authority.project_offer(name, &review[0].review).unwrap();
    assert_eq!(
        authority.resolve_create_project(&grant, &id, "codex"),
        Ok(project.clone())
    );
    assert!(authority.project_offer(name, &review[0].review).is_err());
    let withdrawal = authority.project_offer(name, "").unwrap();
    assert!(withdrawal[0].offered);
    authority
        .project_offer(name, &withdrawal[0].review)
        .unwrap();
    drop(authority);
    let reopened = Authority::open(&path, &receiver).unwrap();
    assert!(
        reopened
            .resolve_create_project(&grant, &id, "codex")
            .is_err()
    );
    let rows = reopened.projects("").unwrap().projects;
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].id, id);
    assert!(rows[0].root_ids.contains(&other));
    assert!(rows[0].root_ids.contains(&grant.project_root_ids[0]));
    let fresh = reopened.project_offer(name, "").unwrap();
    fs::rename(&project, temp.path().join("old")).unwrap();
    fs::create_dir(&project).unwrap();
    assert!(reopened.project_offer(name, &fresh[0].review).is_err());
}

#[test]
fn approving_a_folder_does_not_offer_it_or_its_children() {
    let temp = tempfile::tempdir().unwrap();
    let name = temp.path().to_str().unwrap();
    let child = temp.path().join("child");
    std::fs::create_dir(&child).unwrap();
    let authority = Authority::open(&temp.path().join("grants"), &"01".repeat(32)).unwrap();
    let now = Instant::now();
    approved(&authority, temp.path(), now);
    assert!(authority.project_offer(name, "").unwrap().is_empty());
    let grant = approved_with_groups(
        &authority,
        temp.path(),
        now,
        vec!["read".into(), "operate_sessions".into()],
    );
    assert!(authority.projects("").unwrap().projects.is_empty());
    let review = authority.project_offer(name, "").unwrap();
    authority.project_offer(name, &review[0].review).unwrap();
    let rows = authority.projects("").unwrap().projects;
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].path, name);
    assert!(
        !authority
            .project_offer(child.to_str().unwrap(), "")
            .unwrap()[0]
            .offered
    );
    let review = authority.project_offer(name, "").unwrap();
    authority.project_offer(name, &review[0].review).unwrap();
    let row = authority.projects("").unwrap().projects.remove(0);
    assert!(
        authority
            .current_selection_project(&grant, &row, false)
            .unwrap()
    );
    assert!(
        !authority
            .current_selection_project(&grant, &row, true)
            .unwrap()
    );
}

fn legacy_approval(review: &GrantInspection, scope: Scope) -> LegacyScopeApproval {
    LegacyScopeApproval {
        grant_id: review.grant_id.clone(),
        grant_revision: review.grant_revision,
        scope_digest: review.scope_digest.clone(),
        enrolled_key: review.enrolled_key.clone(),
        scope,
    }
}

fn signed_session_request(grant: &StoredGrant, lease: &Lease, action: u8) -> Request {
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let mut request = signed_request(grant, lease, 1, 921 + u128::from(action));
    request.action = u64::from(action);
    request.interaction = u64::from(!matches!(action, 11 | 89));
    request.payload = match action {
        3 => "0168656c6c6f".into(),
        5 | 9 | 89 => format!("01{}", "44".repeat(16)),
        6 => format!("01{}0001", "44".repeat(16)),
        7 | 10 => format!("01{}68656c6c6f", "44".repeat(16)),
        8 | 14 => "01".into(),
        11 => format!(
            "01{}{}{}",
            "44".repeat(16),
            "55".repeat(16),
            "66".repeat(16)
        ),
        13 => "010102".into(),
        51 => format!("01{}636f646578", "44".repeat(16)),
        _ => "01000000000000000c02".into(),
    };
    request.payload_hash = lower_hex(&Sha256::digest(unhex(&request.payload)));
    request.expected_revision = u64::from(action != 51);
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
    bytes.push(u8::from(!matches!(action, 11 | 89)));
    let working_key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    request.signature = lower_hex(
        working_key
            .sign(&SystemRandom::new(), &bytes)
            .unwrap()
            .as_ref(),
    );
    request
}

fn replace_enrolled_key(frame: &mut super::super::Frame) {
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let wrong = &fixture["keys"]["wrong"];
    frame.grant.enrolled_key = wrong["sec1"].as_str().unwrap().into();
    frame.proof.enrolled_key_hash = lower_hex(&Sha256::digest(unhex(&frame.grant.enrolled_key)));
    let mut proof_bytes = prefix(1);
    proof_bytes.extend(fixed::<16>(&frame.proof.grant_id).unwrap());
    proof_bytes.extend(frame.proof.grant_revision.to_be_bytes());
    proof_bytes.extend(fixed::<32>(&frame.proof.enrolled_key_hash).unwrap());
    proof_bytes.extend(fixed::<32>(&frame.proof.receiver_identity).unwrap());
    proof_bytes.extend(fixed::<16>(&frame.proof.challenge_id).unwrap());
    proof_bytes.extend(fixed::<32>(&frame.proof.challenge).unwrap());
    proof_bytes.extend(fixed::<65>(&frame.proof.working_key).unwrap());
    let wrong_key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(wrong["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    frame.proof.signature = lower_hex(
        wrong_key
            .sign(&SystemRandom::new(), &proof_bytes)
            .unwrap()
            .as_ref(),
    );
}

#[test]
fn native_session_writes_check_local_enrollment_even_for_self_consistent_signed_frames() {
    for action in [3, 4, 9, 10, 11, 13, 14] {
        check_native_session_write_enrollment(action);
    }
}

fn write_groups(action: u8) -> Vec<String> {
    if matches!(action, 13 | 14) {
        vec!["read".into(), "operate_sessions".into()]
    } else {
        vec!["operate_sessions".into()]
    }
}

fn check_native_session_write_enrollment(action: u8) {
    use super::super::{
        Frame, GrantRecord, PeriodRecord, PhoneControlError, verify_phone_control_frame,
    };
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("grants");
    let receiver = "01".repeat(32);
    let authority = Authority::open(&path, &receiver).unwrap();
    let now = Instant::now();
    let grant = approved_with_groups(&authority, root.path(), now, write_groups(action));
    let challenge = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    let proof = signed_proof(&grant, &challenge);
    let lease = authority.unlock("phone", &proof, now, 1_000).unwrap();
    let request = signed_session_request(&grant, &lease, action);
    let mut frame = Frame {
        v: 1,
        kind: match action {
            3 => "send_prompt",
            9 => "stop_turn",
            10 => "stop_and_send",
            11 => "dispatch_replacement",
            13 => "set_setting",
            14 => "close_session",
            _ => "answer_question",
        }
        .into(),
        controller_id: request.controller_id.clone(),
        grant: GrantRecord {
            grant_id: grant.grant_id.clone(),
            grant_revision: grant.grant_revision,
            enrolled_key: grant.enrolled_key.clone(),
            read_key: grant.read_key.clone(),
            projects: grant.scope.projects.clone(),
            agents: grant.scope.agents.clone(),
            groups: grant.scope.controller_groups(),
        },
        period: PeriodRecord {
            period_id: lease.period_id,
            challenge_id: proof.challenge_id.clone(),
            idle_expires_at_ms: lease.idle_expires_at_ms,
            absolute_expires_at_ms: lease.absolute_expires_at_ms,
        },
        proof,
        request,
        create_project: None,
    };
    let encode = |frame: &Frame| serde_json::to_vec(frame).unwrap();
    assert_eq!(
        super::verify_native_frame(&encode(&frame), &receiver, &path),
        Ok(())
    );
    frame.grant.agents.push("unapproved".into());
    assert_eq!(
        verify_phone_control_frame(&encode(&frame), &receiver),
        Ok(())
    );
    assert_eq!(
        super::verify_native_frame(&encode(&frame), &receiver, &path),
        Err(PhoneControlError::Unauthenticated)
    );
    frame.grant.agents.pop();
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    frame.grant.read_key = fixture["keys"]["wrong"]["sec1"].as_str().unwrap().into();
    assert_eq!(
        verify_phone_control_frame(&encode(&frame), &receiver),
        Ok(())
    );
    assert_eq!(
        super::verify_native_frame(&encode(&frame), &receiver, &path),
        Err(PhoneControlError::Unauthenticated)
    );
    frame.grant.read_key.clone_from(&grant.read_key);

    replace_enrolled_key(&mut frame);
    assert_eq!(
        verify_phone_control_frame(&encode(&frame), &receiver),
        Ok(())
    );
    assert_eq!(
        super::verify_native_frame(&encode(&frame), &receiver, &path),
        Err(PhoneControlError::Unauthenticated)
    );
    std::fs::remove_file(&path).unwrap();
    assert_eq!(
        super::verify_native_frame(&encode(&frame), &receiver, &path),
        Err(PhoneControlError::Unavailable)
    );
    assert!(!path.exists());
}

#[test]
fn new_grant_retains_private_root_identity_across_restart() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let authority = Authority::open(&path, &receiver).unwrap();
    let grant = approved(&authority, temporary.path(), Instant::now());
    assert_eq!(grant.project_root_ids.len(), 1);
    assert_eq!(grant.project_root_ids[0].len(), 32);
    drop(authority);

    let authority = Authority::open(&path, &receiver).unwrap();
    let state = authority.lock().unwrap();
    let restored = state.grants.get("phone").unwrap();
    assert_eq!(restored.project_root_ids, grant.project_root_ids);
    assert_eq!(restored.scope.projects, grant.scope.projects);
}

#[test]
fn second_phone_can_explicitly_select_an_existing_current_root() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let first = approved(&authority, temporary.path(), now);
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let offer = authority.start("second", now, 1_000).unwrap();
    authority
        .submit(
            "second",
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            read_key,
            now,
        )
        .unwrap();
    let scope = Scope {
        projects: first.scope.projects.clone(),
        agents: vec!["codex".into()],
        groups: vec!["read".into()],
    };
    let foreign = temporary.path().join("foreign");
    std::fs::create_dir(&foreign).unwrap();
    let mut wrong_scope = scope.clone();
    wrong_scope.projects = vec![foreign.to_str().unwrap().into()];
    assert_eq!(
        authority.approve(
            "second",
            &offer.enrollment_id,
            key,
            read_key,
            wrong_scope,
            &first.project_root_ids,
            now
        ),
        Err(Refusal::OutOfScope)
    );
    let second = authority
        .approve(
            "second",
            &offer.enrollment_id,
            key,
            read_key,
            scope,
            &first.project_root_ids,
            now,
        )
        .unwrap();
    assert_eq!(second.project_root_ids, first.project_root_ids);
}

#[test]
fn unavailable_project_identity_store_does_not_disable_session_reads() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let now = Instant::now();
    let authority = Authority::open(&path, &receiver).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    drop(authority);
    std::fs::remove_file(temporary.path().join("project-identities/projects.json")).unwrap();

    let authority = Authority::open(&path, &receiver).unwrap();
    assert!(authority.projects.is_err());
    let lease = unlocked(&authority, &grant, now);
    let request = signed_request(&grant, &lease, 0, 1234);
    let permit = authority.begin_read("phone", &request, now).unwrap();
    assert_eq!(permit.grant_id, grant.grant_id);
}

#[test]
fn unsealed_legacy_scope_cannot_issue_a_challenge() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let now = Instant::now();
    let authority = Authority::open(&path, &receiver).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let legacy = persisted["grants"]["phone"].as_object_mut().unwrap();
    legacy.remove("project_root_ids");
    legacy.remove("project_roots_sha256");
    legacy.remove("grant_scope_sha256");
    legacy["scope"]["agents"] = serde_json::json!(["codex", "foreign"]);
    std::fs::write(&path, serde_json::to_vec(&persisted).unwrap()).unwrap();

    let authority = Authority::open(&path, &receiver).unwrap();
    assert_eq!(
        authority.challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000),
        Err(Refusal::Unavailable)
    );
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "The regression follows one paired grant through corruption, explicit review, restart and revocation."
)]
fn legacy_scope_reapproval_replaces_untrusted_scope_without_repairing() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let now = Instant::now();
    let pairing = crate::PairingRegistry::open(temporary.path().join("pairing")).unwrap();
    let offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
    let authority = Authority::open(&path, &receiver).unwrap();
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let offer = authority.start(&phone.device_id, now, 1_000).unwrap();
    authority
        .submit(
            &phone.device_id,
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            read_key,
            now,
        )
        .unwrap();
    let selected_scope = Scope {
        projects: vec![temporary.path().to_str().unwrap().into()],
        agents: vec!["codex".into()],
        groups: vec!["read".into()],
    };
    let grant = authority
        .approve(
            &phone.device_id,
            &offer.enrollment_id,
            key,
            read_key,
            selected_scope.clone(),
            &[],
            now,
        )
        .unwrap();
    let foreign_project = tempfile::tempdir().unwrap();
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let legacy = persisted["grants"][&phone.device_id]
        .as_object_mut()
        .unwrap();
    legacy.remove("project_root_ids");
    legacy.remove("project_roots_sha256");
    legacy.remove("grant_scope_sha256");
    legacy["scope"]["projects"] = serde_json::json!([
        temporary.path().to_str().unwrap(),
        foreign_project.path().to_str().unwrap()
    ]);
    legacy["scope"]["agents"] = serde_json::json!(["codex", "foreign"]);
    legacy["scope"]["groups"] = serde_json::json!(["read", "operate_sessions"]);
    std::fs::write(&path, serde_json::to_vec(&persisted).unwrap()).unwrap();

    let authority = Authority::open(&path, &receiver).unwrap();
    assert_eq!(
        authority.challenge(
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            now,
            1_000
        ),
        Err(Refusal::Unavailable)
    );
    assert_eq!(
        pairing.authenticate_device(&phone.credential).unwrap(),
        Some(phone.device_id.clone())
    );
    let review = authority.inspect_grant(&pairing, &phone.device_id).unwrap();
    assert!(!review.scope_approved);
    assert!(review.scope.agents.contains(&"foreign".into()));
    assert!(
        review
            .scope
            .projects
            .contains(&foreign_project.path().to_str().unwrap().into())
    );
    let mut stale = legacy_approval(&review, selected_scope.clone());
    stale.scope_digest = "00".repeat(32);
    assert_eq!(
        authority.approve_legacy_scope(&pairing, &phone.device_id, stale),
        Err(Refusal::StaleSubject)
    );
    let mut wrong_key = legacy_approval(&review, selected_scope.clone());
    wrong_key.enrolled_key = fixture["keys"]["working"]["sec1"].as_str().unwrap().into();
    assert_eq!(
        authority.approve_legacy_scope(&pairing, &phone.device_id, wrong_key),
        Err(Refusal::StaleSubject)
    );
    assert_eq!(
        authority.approve_legacy_scope(
            &pairing,
            &phone.device_id,
            legacy_approval(&review, selected_scope.clone())
        ),
        Ok((selected_scope.clone(), true))
    );
    drop(authority);

    let authority = Authority::open(&path, &receiver).unwrap();
    let review = authority.inspect_grant(&pairing, &phone.device_id).unwrap();
    assert!(review.scope_approved);
    assert_eq!(review.scope, selected_scope);
    assert_eq!(review.grant_id, grant.grant_id);
    assert_eq!(review.grant_revision, grant.grant_revision);
    let challenge = authority
        .challenge(
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            now,
            1_000,
        )
        .unwrap();
    let lease = authority
        .unlock(
            &phone.device_id,
            &signed_proof(&grant, &challenge),
            now,
            1_000,
        )
        .unwrap();
    let request = signed_request(&grant, &lease, 0, 4567);
    let permit = authority
        .begin_read(&phone.device_id, &request, now)
        .unwrap();
    let frame: Value = serde_json::from_slice(&permit.frame).unwrap();
    assert_eq!(
        frame["grant"]["projects"],
        serde_json::json!(selected_scope.projects)
    );
    assert_eq!(frame["grant"]["agents"], serde_json::json!(["codex"]));
    assert_eq!(frame["grant"]["groups"], serde_json::json!(["read"]));
    authority.disable(&phone.device_id).unwrap();
    assert_eq!(
        authority.finish_read(&permit, true, now, 1_000),
        Err(Refusal::Revoked)
    );
    assert_eq!(
        pairing.authenticate_device(&phone.credential).unwrap(),
        Some(phone.device_id.clone())
    );
    assert_eq!(
        authority.approve_legacy_scope(
            &pairing,
            &phone.device_id,
            legacy_approval(&review, selected_scope)
        ),
        Err(Refusal::Revoked)
    );
}

#[test]
fn legacy_path_only_grant_does_not_acquire_a_project_identity() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let authority = Authority::open(&path, &receiver).unwrap();
    approved(&authority, temporary.path(), Instant::now());
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    persisted["grants"]["phone"]
        .as_object_mut()
        .unwrap()
        .remove("project_root_ids");
    persisted["grants"]["phone"]
        .as_object_mut()
        .unwrap()
        .remove("project_roots_sha256");
    persisted["grants"]["phone"]
        .as_object_mut()
        .unwrap()
        .remove("grant_scope_sha256");
    std::fs::write(&path, serde_json::to_vec(&persisted).unwrap()).unwrap();

    let authority = Authority::open(&path, &receiver).unwrap();
    let state = authority.lock().unwrap();
    assert_eq!(state.grants["phone"].project_roots(), Ok(None));
}

#[test]
fn corrupted_grant_root_identity_is_not_accepted() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let authority = Authority::open(&path, &receiver).unwrap();
    let grant = approved(&authority, temporary.path(), Instant::now());
    let foreign = temporary.path().join("foreign");
    std::fs::create_dir(&foreign).unwrap();
    let foreign_id = authority
        .projects
        .as_ref()
        .unwrap()
        .register_root(&foreign)
        .unwrap();
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    persisted["grants"]["phone"]["project_root_ids"][0] = foreign_id.clone().into();
    std::fs::write(&path, serde_json::to_vec(&persisted).unwrap()).unwrap();

    let authority = Authority::open(&path, &receiver).unwrap();
    let state = authority.lock().unwrap();
    assert_eq!(
        state.grants["phone"].project_roots(),
        Err(Refusal::Unavailable)
    );
    drop(state);
    let now = Instant::now();
    let lease = unlocked(&authority, &grant, now);
    let request = signed_request(&grant, &lease, 0, 5678);
    let permit = authority.begin_read("phone", &request, now).unwrap();
    assert_eq!(permit.grant_id, grant.grant_id);
}

#[test]
fn old_grant_keeps_its_seal_and_only_forwards_current_groups() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let authority = Authority::open(&path, &receiver).unwrap();
    let mut grant = approved(&authority, temporary.path(), Instant::now());
    drop(authority);
    grant
        .scope
        .groups
        .extend(["control_runs".into(), "saved_results".into()]);
    assert_eq!(validate_scope(&grant.scope), Err(Refusal::Unsupported));
    grant.grant_scope_sha256 = Some(grant_scope_hash(&grant).unwrap());
    let mut stored = read_stored_state(&path).unwrap();
    stored.grants.insert("phone".into(), grant.clone());
    std::fs::write(&path, serde_json::to_vec(&stored).unwrap()).unwrap();
    let restored = read_stored_state(&path).unwrap();
    let phone = &restored.grants["phone"];
    assert_eq!(phone.grant_scope_sha256, grant.grant_scope_sha256);
    assert_eq!(phone.scope.controller_groups(), ["read"]);
    let authority = Authority::open(&path, &receiver).unwrap();
    unlocked(&authority, phone, Instant::now());
}

#[test]
fn corrupted_base_grant_scope_is_not_used_for_session_access() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let authority = Authority::open(&path, &receiver).unwrap();
    approved(&authority, temporary.path(), Instant::now());
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    persisted["grants"]["phone"]["scope"]["agents"] = serde_json::json!(["codex", "foreign"]);
    std::fs::write(&path, serde_json::to_vec(&persisted).unwrap()).unwrap();
    assert!(matches!(
        Authority::open(&path, &receiver),
        Err(Refusal::Unavailable)
    ));
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "One legacy lifecycle proves per-phone confirmation, restart, revocation and corruption handling."
)]
fn legacy_project_confirmation_is_exact_per_phone_and_survives_restart() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants");
    let receiver = "01".repeat(32);
    let now = Instant::now();
    let approved_root = temporary.path().join("approved");
    std::fs::create_dir(&approved_root).unwrap();
    let pairing = crate::PairingRegistry::open(temporary.path().join("pairing")).unwrap();
    let offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
    let authority = Authority::open(&path, &receiver).unwrap();
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let offer = authority.start(&phone.device_id, now, 1_000).unwrap();
    authority
        .submit(
            &phone.device_id,
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            read_key,
            now,
        )
        .unwrap();
    let grant = authority
        .approve(
            &phone.device_id,
            &offer.enrollment_id,
            key,
            read_key,
            Scope {
                projects: vec![approved_root.to_str().unwrap().into()],
                agents: vec!["codex".into()],
                groups: vec!["read".into()],
            },
            &[],
            now,
        )
        .unwrap();
    let original_project = approved_root.join("original-project");
    std::fs::create_dir(&original_project).unwrap();
    let project_id = authority
        .projects
        .as_ref()
        .unwrap()
        .register_project(&original_project, &grant.project_root_ids)
        .unwrap();
    let second_offer = pairing
        .issue("https://127.0.0.1:7391", &receiver, 2_000, 10_000)
        .unwrap();
    let second_phone = pairing
        .consume(&second_offer.token, "second", 2_001)
        .unwrap();
    let second_enrollment = authority
        .start(&second_phone.device_id, now, 2_000)
        .unwrap();
    authority
        .submit(
            &second_phone.device_id,
            &second_enrollment.enrollment_id,
            &second_enrollment.matching_code,
            key,
            read_key,
            now,
        )
        .unwrap();
    authority
        .approve(
            &second_phone.device_id,
            &second_enrollment.enrollment_id,
            key,
            read_key,
            grant.scope.clone(),
            &grant.project_root_ids,
            now,
        )
        .unwrap();
    std::fs::remove_dir(&original_project).unwrap();
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    for device in [&phone.device_id, &second_phone.device_id] {
        let saved = persisted["grants"][device].as_object_mut().unwrap();
        saved.remove("project_root_ids");
        saved.remove("project_roots_sha256");
        saved.remove("grant_scope_sha256");
    }
    std::fs::write(&path, serde_json::to_vec(&persisted).unwrap()).unwrap();

    let authority = Authority::open(&path, &receiver).unwrap();
    let review = authority.inspect_grant(&pairing, &phone.device_id).unwrap();
    assert_eq!(review.grant_id, grant.grant_id);
    assert!(!review.scope_approved);
    assert_eq!(
        authority.confirm_legacy_project(
            &pairing,
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            &review.scope_digest,
            &project_id,
            false,
        ),
        Err(Refusal::Unavailable)
    );
    assert_eq!(
        authority.confirm_legacy_project(
            &pairing,
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            &review.scope_digest,
            &project_id,
            true,
        ),
        Err(Refusal::Unavailable)
    );
    authority
        .approve_legacy_scope(
            &pairing,
            &phone.device_id,
            legacy_approval(&review, grant.scope.clone()),
        )
        .unwrap();
    assert_eq!(
        authority.confirm_legacy_project(
            &pairing,
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            &"00".repeat(32),
            &project_id,
            false,
        ),
        Err(Refusal::StaleSubject)
    );
    authority
        .confirm_legacy_project(
            &pairing,
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            &review.scope_digest,
            &project_id,
            false,
        )
        .unwrap();
    // A project confirmation created before scope re-approval is not itself
    // evidence that the whole legacy scope was approved.
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    persisted["grants"][&phone.device_id]
        .as_object_mut()
        .unwrap()
        .remove("legacy_scope_approval_sha256");
    std::fs::write(&path, serde_json::to_vec(&persisted).unwrap()).unwrap();
    let authority = Authority::open(&path, &receiver).unwrap();
    let review = authority.inspect_grant(&pairing, &phone.device_id).unwrap();
    assert!(!review.scope_approved);
    assert!(review.project_confirmations_valid);
    authority
        .approve_legacy_scope(
            &pairing,
            &phone.device_id,
            legacy_approval(&review, grant.scope.clone()),
        )
        .unwrap();
    assert_eq!(
        authority.lock().unwrap().grants[&phone.device_id].legacy_project_confirmed(&project_id),
        Ok(true)
    );
    std::fs::rename(&approved_root, temporary.path().join("retired-root")).unwrap();
    authority
        .confirm_legacy_project(
            &pairing,
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            &review.scope_digest,
            &project_id,
            false,
        )
        .unwrap();
    drop(authority);
    let authority = Authority::open(&path, &receiver).unwrap();
    let state = authority.lock().unwrap();
    let restored = &state.grants[&phone.device_id];
    assert_eq!(restored.legacy_project_confirmed(&project_id), Ok(true));
    assert_eq!(
        restored.legacy_project_confirmed(&"04".repeat(16)),
        Ok(false)
    );
    assert_eq!(
        state.grants[&second_phone.device_id].legacy_project_confirmed(&project_id),
        Ok(false)
    );
    drop(state);
    let second_review = authority
        .inspect_grant(&pairing, &second_phone.device_id)
        .unwrap();
    authority.disable(&second_phone.device_id).unwrap();
    assert_eq!(
        authority.confirm_legacy_project(
            &pairing,
            &second_phone.device_id,
            &second_review.grant_id,
            second_review.grant_revision,
            &second_review.scope_digest,
            &project_id,
            false,
        ),
        Err(Refusal::Revoked)
    );
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    persisted["grants"][&phone.device_id]["confirmed_project_ids"][0] = "04".repeat(16).into();
    std::fs::write(&path, serde_json::to_vec(&persisted).unwrap()).unwrap();
    let authority = Authority::open(&path, &receiver).unwrap();
    let state = authority.lock().unwrap();
    assert_eq!(
        state.grants[&phone.device_id].legacy_project_confirmed(&project_id),
        Err(Refusal::Unavailable)
    );
    drop(state);
    assert_eq!(
        authority.confirm_legacy_project(
            &pairing,
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            &review.scope_digest,
            &project_id,
            false,
        ),
        Err(Refusal::Unavailable)
    );
    let challenge = authority
        .challenge(
            &phone.device_id,
            &grant.grant_id,
            grant.grant_revision,
            now,
            1_000,
        )
        .unwrap();
    let lease = authority
        .unlock(
            &phone.device_id,
            &signed_proof(&grant, &challenge),
            now,
            1_000,
        )
        .unwrap();
    let request = signed_request(&grant, &lease, 0, 1234);
    let permit = authority
        .begin_read(&phone.device_id, &request, now)
        .unwrap();
    assert!(authority.finish_read(&permit, true, now, 1_000).is_ok());
}

#[test]
fn history_polling_cannot_renew_the_working_period() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let receiver = "01".repeat(32);
    let authority = Authority::open(&temporary.path().join("grants"), &receiver).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    let store = ActionEvidenceStore::create_fixture(temporary.path().join("history")).unwrap();
    let original = ActionIdentity {
        operation_id: "11".repeat(16),
        receiver_identity: receiver,
        controller_id: "12".repeat(16),
        subject_id: "13".repeat(16),
        action: 3,
        payload_hash: "14".repeat(32),
        grant_id: grant.grant_id.clone(),
        grant_revision: grant.grant_revision,
        period_id: lease.period_id.clone(),
        expected_revision: 1,
        project: std::fs::canonicalize(temporary.path())
            .unwrap()
            .to_str()
            .unwrap()
            .into(),
        agent: "codex".into(),
        recorded_at_ms: 1_000,
    };
    store.reserve_fixture(&original).unwrap();
    let first = signed_history(&grant, &lease, &original, 300);
    assert!(matches!(
        authority.read_history(&store, "phone", &first, now + Duration::from_secs(299)),
        Ok(History::Record(record)) if record.identity == original
    ));
    let second = signed_history(&grant, &lease, &original, 301);
    assert_eq!(
        authority.read_history(&store, "phone", &second, now + Duration::from_secs(300)),
        Err(Refusal::Expired)
    );
}

#[test]
fn history_polling_does_not_renew_the_sleep_aware_idle_deadline() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let (authority, ticks) = clocked_authority(temporary.path());
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    let store = ActionEvidenceStore::create_fixture(temporary.path().join("history")).unwrap();
    let original = ActionIdentity {
        operation_id: "11".repeat(16),
        receiver_identity: "01".repeat(32),
        controller_id: "12".repeat(16),
        subject_id: "13".repeat(16),
        action: 3,
        payload_hash: "14".repeat(32),
        grant_id: grant.grant_id.clone(),
        grant_revision: grant.grant_revision,
        period_id: lease.period_id.clone(),
        expected_revision: 1,
        project: std::fs::canonicalize(temporary.path())
            .unwrap()
            .to_str()
            .unwrap()
            .into(),
        agent: "codex".into(),
        recorded_at_ms: 1_000,
    };
    store.reserve_fixture(&original).unwrap();
    ticks.store(10_000 + 299 * 100, Ordering::SeqCst);
    assert!(matches!(
        authority.read_history(
            &store,
            "phone",
            &signed_history(&grant, &lease, &original, 1_100),
            now
        ),
        Ok(History::Record(_))
    ));
    ticks.store(10_000 + 300 * 100, Ordering::SeqCst);
    assert_eq!(
        authority.read_history(
            &store,
            "phone",
            &signed_history(&grant, &lease, &original, 1_101),
            now
        ),
        Err(Refusal::Expired)
    );
}

#[test]
fn answer_seen_expires_while_the_owner_checks_the_page() {
    let root = tempfile::tempdir().unwrap();
    let (authority, ticks) = clocked_authority(root.path());
    let now = Instant::now();
    let grant = approved_with_groups(&authority, root.path(), now, vec!["read".into()]);
    let challenge = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    let proof = signed_proof_for_key(&grant, &challenge, true);
    let read = authority.unlock("phone", &proof, now, 1_000).unwrap();
    let request = signed_session_request(&grant, &read, 89);
    let permit = authority.begin_read("phone", &request, now).unwrap();
    ticks.store(10_000 + 300 * 100, Ordering::SeqCst);
    assert_eq!(
        authority.check_pending_read_locked(
            &mut authority.lock().unwrap(),
            &permit,
            now,
            Instant::now()
        ),
        Err(Refusal::Expired)
    );
    assert_eq!(
        authority.finish_read(&permit, true, now, 1_000),
        Err(Refusal::Expired)
    );
}

#[test]
fn answer_seen_requires_a_current_read_key_and_never_renews_a_period() {
    let root = tempfile::tempdir().unwrap();
    let (authority, _) = clocked_authority(root.path());
    let now = Instant::now();
    let grant = approved_with_groups(&authority, root.path(), now, vec!["read".into()]);
    let act = unlocked(&authority, &grant, now);
    let challenge = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    let proof = signed_proof_for_key(&grant, &challenge, true);
    let read = authority.unlock("phone", &proof, now, 1_000).unwrap();
    let request = signed_session_request(&grant, &read, 89);
    let later = now + Duration::from_secs(10);
    let permit = authority.begin_read("phone", &request, later).unwrap();
    assert!(!permit.interaction);
    authority.finish_read(&permit, true, later, 11_000).unwrap();
    assert_eq!(
        authority.begin_read("phone", &request, later).err(),
        Some(Refusal::Unauthenticated)
    );
    assert_eq!(
        authority
            .begin_read("phone", &signed_session_request(&grant, &act, 89), later)
            .err(),
        Some(Refusal::OutOfScope)
    );
    for (field, value) in [
        ("payload", json!("01")),
        ("payload", json!(format!("01{}", "00".repeat(16)))),
        ("payload", json!(format!("02{}", "aa".repeat(16)))),
        ("interaction", json!(1)),
        ("expected_revision", json!(0)),
        ("operation_id", json!("00".repeat(16))),
        ("controller_id", json!("00".repeat(16))),
        ("subject_id", json!("00".repeat(16))),
        ("payload", json!(format!("01{}00", "aa".repeat(16)))),
    ] {
        let mut bad = serde_json::to_value(&request).unwrap();
        bad[field] = value;
        assert_eq!(
            authority
                .begin_read("phone", &serde_json::from_value(bad).unwrap(), later)
                .err(),
            Some(Refusal::Malformed),
            "{field}"
        );
    }
    let mut forged = request.clone();
    forged.expected_revision += 1;
    assert_eq!(
        authority.begin_read("phone", &forged, later).err(),
        Some(Refusal::Unauthenticated)
    );
    let expired = now + Duration::from_secs(300);
    for lease in [&read, &act] {
        assert_eq!(
            authority
                .begin_read("phone", &signed_session_request(&grant, lease, 89), expired)
                .err(),
            Some(Refusal::Expired)
        );
    }
}

#[test]
fn read_key_cannot_act_even_with_all_groups_and_cannot_extend_the_act_period() {
    let root = tempfile::tempdir().unwrap();
    let (authority, ticks) = clocked_authority(root.path());
    let now = Instant::now();
    let grant = approved_with_groups(
        &authority,
        root.path(),
        now,
        vec!["read".into(), "operate_sessions".into()],
    );
    let act = unlocked(&authority, &grant, now);
    let later = now + Duration::from_secs(10);
    ticks.store(11_000, Ordering::SeqCst);
    let challenge = authority
        .challenge(
            "phone",
            &grant.grant_id,
            grant.grant_revision,
            later,
            11_000,
        )
        .unwrap();
    let proof = signed_proof_for_key(&grant, &challenge, true);
    assert_eq!(
        authority.validate_unlock("phone", &proof),
        Ok((super::KeyRole::Read, false))
    );
    let read = authority.unlock("phone", &proof, later, 11_000).unwrap();

    for action in (3..=11).chain([13, 14, 51]) {
        assert_eq!(
            authority
                .begin_read(
                    "phone",
                    &signed_session_request(&grant, &read, action),
                    later
                )
                .err(),
            Some(Refusal::OutOfScope),
            "read key action {action}"
        );
        let permit = authority
            .begin_read(
                "phone",
                &signed_session_request(&grant, &act, action),
                later,
            )
            .unwrap();
        // The refusal did not consume the operation, and the Act period was not replaced.
        assert_eq!(
            authority.finish_read(&permit, false, later, 11_000),
            Err(Refusal::Unavailable)
        );
    }
    let permit = authority
        .begin_read("phone", &signed_request(&grant, &read, 1, 1_500), later)
        .unwrap();
    authority.finish_read(&permit, true, later, 11_000).unwrap();
    assert_eq!(
        authority
            .begin_read("phone", &signed_request(&grant, &read, 1, 1_500), later)
            .err(),
        Some(Refusal::Unauthenticated)
    );

    ticks.store(40_000, Ordering::SeqCst);
    let expired = now + Duration::from_secs(300);
    assert_eq!(
        authority
            .begin_read("phone", &signed_session_request(&grant, &act, 3), expired)
            .err(),
        Some(Refusal::Expired)
    );
    let still_readable = authority
        .begin_read("phone", &signed_request(&grant, &read, 0, 1_501), expired)
        .unwrap();
    authority
        .finish_read(&still_readable, true, expired, 301_000)
        .unwrap();
    authority.disable("phone").unwrap();
    assert_eq!(
        authority
            .begin_read("phone", &signed_request(&grant, &read, 0, 1_502), expired)
            .err(),
        Some(Refusal::Revoked)
    );
}

#[test]
fn old_one_key_grant_is_refused_and_can_only_be_replaced_by_fresh_enrollment() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("grants");
    let receiver = "01".repeat(32);
    let now = Instant::now();
    let authority = Authority::open(&path, &receiver).unwrap();
    let old = approved(&authority, root.path(), now);
    drop(authority);
    let mut stored: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let saved = stored["grants"]["phone"].as_object_mut().unwrap();
    saved.remove("read_key");
    // The seal of a previously approved one-key grant was computed without a read key.
    let old_seal = lower_hex(&Sha256::digest(
        serde_json::to_vec(&(
            &old.device_id,
            &old.enrollment_id,
            &old.grant_id,
            old.grant_revision,
            &old.enrolled_key,
            &old.receiver_identity,
            &old.scope,
        ))
        .unwrap(),
    ));
    saved.insert("grant_scope_sha256".into(), old_seal.into());
    let original = serde_json::to_vec(&stored).unwrap();
    std::fs::write(&path, &original).unwrap();

    let reopened = Authority::open(&path, &receiver).unwrap();
    assert_eq!(
        reopened.challenge("phone", &old.grant_id, old.grant_revision, now, 1_000),
        Err(Refusal::Revoked)
    );
    assert_eq!(std::fs::read(&path).unwrap(), original);
    let new = approved(&reopened, root.path(), now);
    assert_ne!(new.grant_id, old.grant_id);
    assert_eq!(new.grant_revision, old.grant_revision + 1);
    assert_eq!(
        reopened.challenge("phone", &old.grant_id, old.grant_revision, now, 1_000),
        Err(Refusal::Revoked)
    );
    assert_ne!(new.enrolled_key, new.read_key);
}

#[test]
fn enrollment_binds_first_pair_and_invalidates_on_conflict() {
    let temporary = tempfile::tempdir().unwrap();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let act = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let other = fixture["keys"]["working"]["sec1"].as_str().unwrap();
    let now = Instant::now();
    for (first, second) in [(act, other), (other, act)] {
        let offer = authority.start("phone", now, 1_000).unwrap();
        let id = &offer.enrollment_id;
        let submit = |key| authority.submit("phone", id, &offer.matching_code, key, read, now);
        assert_eq!(submit(first), Ok(()));
        assert_eq!(submit(first), Ok(()));
        assert_eq!(submit(second), Err(Refusal::Unauthenticated));
        assert!(matches!(
            authority.enrollment("phone", Some(id), now),
            Err(Refusal::Unauthenticated)
        ));
        assert_eq!(submit(first), Err(Refusal::Unauthenticated));
    }
    let offer = authority.start("phone", now, 1_000).unwrap();
    let submit = |read_key| {
        authority.submit(
            "phone",
            &offer.enrollment_id,
            &offer.matching_code,
            act,
            read_key,
            now,
        )
    };
    std::thread::scope(|scope| {
        let a = scope.spawn(|| submit(read));
        let b = scope.spawn(|| submit(other));
        let results = [a.join().unwrap(), b.join().unwrap()];
        assert!(results.contains(&Ok(())));
        assert!(results.contains(&Err(Refusal::Unauthenticated)));
    });
    assert_eq!(submit(read), Err(Refusal::Unauthenticated));
}

// Run the real registry and authority in a disposable process. The test harness normally
// captures print macros and would hide accidental output on either stream.
#[test]
fn setup_secrets_stay_off_the_console() {
    let probe = "phone_control::authority::tests::setup_secret_probe";
    let result = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", probe, "--nocapture"])
        // Stack addresses can themselves contain runs of eight digits.
        .env("RUST_BACKTRACE", "0")
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    let out = String::from_utf8_lossy(&result.stdout);
    assert!(
        result.status.success() && out.contains("1 passed"),
        "setup probe failed"
    );
    assert!(String::from_utf8_lossy(&result.stderr).contains("synthetic setup panic"));
    for stream in [&result.stdout, &result.stderr] {
        assert!(!stream.windows(8).any(|s| s.iter().all(u8::is_ascii_digit)));
        assert!(
            !stream
                .windows(64)
                .any(|s| s.iter().all(u8::is_ascii_hexdigit))
        );
        assert!(!String::from_utf8_lossy(stream).contains(['█', '▀', '▄']));
    }
}

#[test]
#[should_panic(expected = "synthetic setup panic")]
fn setup_secret_probe() {
    let root = tempfile::tempdir().unwrap();
    let registry = crate::PairingRegistry::open(root.path()).unwrap();
    let issue = || {
        registry
            .issue("https://laptop.example", &"ab".repeat(32), 1_000, 500)
            .unwrap()
    };
    let qr = issue();
    let token = &qr.token;
    assert!(serde_json::to_string(&qr).unwrap().contains(token));
    let state = || std::fs::read_to_string(root.path().join("pairing.json")).unwrap();
    assert!(!state().contains(token));
    let expired = registry.consume(token, "Pocket", 1_501).unwrap_err();
    assert!(matches!(expired, crate::PairingError::Rejected(ref msg) if msg.contains("expired")));
    assert!(!format!("{expired} {expired:?}").contains(token));
    let fresh = issue();
    let phone = registry.consume(&fresh.token, "Pocket", 1_001).unwrap();
    let status = registry.status().unwrap();
    assert_eq!(status.devices.len(), 1);
    let public = format!(
        "{status:?} {} {}",
        serde_json::to_string(&status).unwrap(),
        state()
    );
    for secret in [token, &fresh.token, &phone.credential] {
        assert!(!public.contains(secret));
    }

    let now = Instant::now();
    let auth = Authority::open(&root.path().join("grants.json"), &"ab".repeat(32)).unwrap();
    let device = &phone.device_id;
    for reason in [
        super::EndReason::Cancelled,
        super::EndReason::Refused,
        super::EndReason::Expired,
    ] {
        let offer = auth.start(device, now, 1_000).unwrap();
        let id = &offer.enrollment_id;
        let error = auth
            .submit(device, id, &offer.matching_code, "bad", "bad", now)
            .unwrap_err();
        assert_eq!(error, Refusal::Malformed);
        assert!(!format!("{error:?}").contains(&offer.matching_code));
        let at = if reason == super::EndReason::Expired {
            now + super::OFFER_LIFETIME
        } else {
            auth.cancel(device, id, reason == super::EndReason::Refused)
                .unwrap();
            now
        };
        assert!(matches!(auth.enrollment(device, Some(id), at),
            Ok(super::EnrollmentStatus::Ended(end)) if end == reason));
        assert!(!state().contains(&format!(r#""{}""#, offer.matching_code)));
        assert!(!root.path().join("grants.json").exists());
    }
    let offer = auth.start(device, now, 1_000).unwrap();
    panic!("synthetic setup panic: {fresh:?} {phone:?} {offer:?}");
}

#[test]
fn setup_debug_never_formats_qr_or_comparison_secrets() {
    let qr = crate::PairingOffer {
        version: 2,
        receiver_url: "https://laptop.example".into(),
        receiver_identity_sha256: "ab".repeat(32),
        token: "FACEB00C".repeat(8),
        expires_at_ms: 60_000,
    };
    let phone = crate::DeviceCredential {
        device_id: "phone".into(),
        device_name: "Pocket".into(),
        credential: "decafbad".repeat(8),
    };
    let offer = super::EnrollmentOffer {
        enrollment_id: "ac".repeat(16),
        matching_code: "04713926".into(),
        expires_at_ms: 120_000,
    };
    let report = format!("{qr:#?} {phone:?} {offer:#?}");
    assert!(!report.contains(&qr.token));
    assert!(!report.contains(&phone.credential));
    assert!(!report.contains(&offer.matching_code));
}

#[test]
fn enrollment_requires_current_offer_and_explicit_approval() {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().join("grants.json");
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&path, &"01".repeat(32)).unwrap();
    assert_eq!(
        authority.challenge("phone", "missing", 1, now, 1_000),
        Err(Refusal::Revoked)
    );
    let offer = authority.start("phone", now, 1_000).unwrap();
    assert_eq!(offer.matching_code.len(), 8);
    assert_eq!(
        authority.submit(
            "other",
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            read_key,
            now
        ),
        Err(Refusal::Unauthenticated)
    );
    authority
        .submit(
            "phone",
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            read_key,
            now,
        )
        .unwrap();
    assert_eq!(
        authority.challenge("phone", "missing", 1, now, 1_000),
        Err(Refusal::Revoked)
    );
    let scope = Scope {
        projects: vec![temporary.path().to_str().unwrap().to_owned()],
        agents: vec!["codex".into()],
        groups: vec!["read".into()],
    };
    let grant = authority
        .approve(
            "phone",
            &offer.enrollment_id,
            key,
            read_key,
            scope,
            &[],
            now,
        )
        .unwrap();
    let stored = std::fs::read_to_string(&path).unwrap();
    assert!(!stored.contains("matching_code"));
    assert!(!stored.contains(&format!(r#""{}""#, offer.matching_code)));
    assert_ne!(grant.grant_revision, 0);
    assert!(
        authority
            .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
            .is_ok()
    );
    drop(authority);
    let reopened = Authority::open(&path, &"01".repeat(32)).unwrap();
    assert!(
        reopened
            .challenge(
                "phone",
                &grant.grant_id,
                grant.grant_revision,
                now + Duration::from_secs(1),
                2_000
            )
            .is_ok()
    );
}

#[test]
fn offers_expire_are_replaced_and_stop_after_five_failures() {
    let temporary = tempfile::tempdir().unwrap();
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let old = authority.start("phone", now, 1_000).unwrap();
    let current = authority.start("phone", now, 1_000).unwrap();
    assert_eq!(
        authority.submit(
            "phone",
            &old.enrollment_id,
            &old.matching_code,
            key,
            read_key,
            now
        ),
        Err(Refusal::Unauthenticated)
    );
    let incorrect = if current.matching_code == "00000000" {
        "99999999"
    } else {
        "00000000"
    };
    for _ in 0..4 {
        assert_eq!(
            authority.submit(
                "phone",
                &current.enrollment_id,
                incorrect,
                key,
                read_key,
                now
            ),
            Err(Refusal::Unauthenticated)
        );
    }
    assert_eq!(
        authority.submit(
            "phone",
            &current.enrollment_id,
            &current.matching_code,
            key,
            read_key,
            now
        ),
        Err(Refusal::Unauthenticated)
    );
    let later = authority.start("phone", now, 1_000).unwrap();
    assert_eq!(
        authority.submit(
            "phone",
            &later.enrollment_id,
            &later.matching_code,
            key,
            read_key,
            now + Duration::from_secs(120)
        ),
        Err(Refusal::Expired)
    );
}

#[test]
fn malformed_enrollment_keys_and_codes_have_closed_refusals() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let offer = authority.start("phone", now, 1_000).unwrap();
    assert_eq!(
        authority.submit(
            "phone",
            &offer.enrollment_id,
            &offer.matching_code,
            "not-a-key",
            read_key,
            now
        ),
        Err(Refusal::Malformed)
    );
    assert_eq!(
        authority.submit(
            "phone",
            &offer.enrollment_id,
            "not-a-code",
            key,
            read_key,
            now
        ),
        Err(Refusal::Malformed)
    );
    assert_eq!(
        authority.submit(
            "phone",
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            key,
            now
        ),
        Err(Refusal::Malformed)
    );
}

#[test]
fn cancelling_an_offer_cannot_approve_it_and_preserves_existing_grant() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    let offer = authority.start("phone", now, 1_000).unwrap();
    authority
        .cancel("phone", &offer.enrollment_id, false)
        .unwrap();
    assert!(matches!(
        authority.enrollment("phone", Some(&offer.enrollment_id), now),
        Ok(super::EnrollmentStatus::Ended(super::EndReason::Cancelled))
    ));
    assert_eq!(
        authority.cancel("phone", &offer.enrollment_id, true),
        Err(Refusal::Unauthenticated)
    );
    let next = authority.start("phone", now, 1_000).unwrap();
    assert_eq!(
        authority.cancel("phone", &offer.enrollment_id, false),
        Err(Refusal::Unauthenticated)
    );
    authority
        .cancel("phone", &next.enrollment_id, true)
        .unwrap();
    assert!(matches!(
        authority.enrollment("phone", Some(&next.enrollment_id), now),
        Ok(super::EnrollmentStatus::Ended(super::EndReason::Refused))
    ));
    assert!(matches!(
        authority.enrollment(
            "phone",
            Some(&next.enrollment_id),
            now + Duration::from_secs(121)
        ),
        Err(Refusal::Unauthenticated)
    ));
    let last = authority.start("phone", now, 1_000).unwrap();
    for elapsed in [120, 121] {
        assert!(matches!(
            authority.enrollment(
                "phone",
                Some(&last.enrollment_id),
                now + Duration::from_secs(elapsed)
            ),
            Ok(super::EnrollmentStatus::Ended(super::EndReason::Expired))
        ));
    }
    assert!(
        authority
            .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
            .is_ok()
    );
}

#[test]
fn unlock_consumes_only_the_current_unexpired_signed_challenge() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    let first = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    let stale = signed_proof(&grant, &first);
    let current = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    assert_eq!(
        authority.unlock("phone", &stale, now, 1_000),
        Err(Refusal::Unauthenticated)
    );
    let proof = signed_proof(&grant, &current);
    let mut forged = signed_proof(&grant, &current);
    let last = forged.signature.pop().unwrap();
    forged.signature.push(if last == '0' { '1' } else { '0' });
    assert_eq!(
        authority.unlock("phone", &forged, now, 1_000),
        Err(Refusal::Unauthenticated)
    );
    let mut malformed = signed_proof(&grant, &current);
    malformed.challenge_id = "invalid".into();
    assert_eq!(
        authority.unlock("phone", &malformed, now, 1_000),
        Err(Refusal::Malformed)
    );
    let lease = authority.unlock("phone", &proof, now, 1_000).unwrap();
    assert_eq!(lease.idle_expires_at_ms, 301_000);
    assert_eq!(lease.absolute_expires_at_ms, 3_601_000);
    assert_eq!(
        authority.unlock("phone", &proof, now, 1_000),
        Err(Refusal::Unauthenticated)
    );
    let timed = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    let timed_proof = signed_proof(&grant, &timed);
    assert_eq!(
        authority.unlock(
            "phone",
            &timed_proof,
            now + Duration::from_secs(120),
            121_000
        ),
        Err(Refusal::Expired)
    );
}

#[test]
fn preflight_checks_pending_lease_without_consuming_or_renewing_it() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    let request = signed_request(&grant, &lease, 1, 444);
    let permit = authority
        .begin_read("phone", &request, now + Duration::from_secs(299))
        .unwrap();
    let mut state = authority.lock().unwrap();
    let deadline = state.periods["phone"].idle_deadline;
    authority
        .check_pending_read_locked(
            &mut state,
            &permit,
            now + Duration::from_secs(299),
            Instant::now(),
        )
        .unwrap();
    assert_eq!(state.periods["phone"].idle_deadline, deadline);
    assert!(state.pending_reads.contains(&permit.operation_id));
    drop(state);
    assert_eq!(
        authority.begin_read(
            "phone",
            &signed_request(&grant, &lease, 1, 445),
            now + Duration::from_secs(300)
        ),
        Err(Refusal::Expired)
    );
}

#[test]
fn only_successful_interactions_refresh_idle_and_absolute_limit_never_moves() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    let background = signed_request(&grant, &lease, 0, 1);
    let permit = authority
        .begin_read("phone", &background, now + Duration::from_secs(299))
        .unwrap();
    authority
        .finish_read(&permit, true, now + Duration::from_secs(299), 300_000)
        .unwrap();
    assert_eq!(
        authority.finish_read(&permit, true, now + Duration::from_secs(299), 300_000),
        Err(Refusal::Unauthenticated)
    );
    assert_eq!(
        authority.begin_read(
            "phone",
            &signed_request(&grant, &lease, 1, 2),
            now + Duration::from_secs(300)
        ),
        Err(Refusal::Expired)
    );

    let lease = unlocked(&authority, &grant, now);
    let failed = signed_request(&grant, &lease, 1, 3);
    let permit = authority
        .begin_read("phone", &failed, now + Duration::from_secs(299))
        .unwrap();
    assert_eq!(
        authority.finish_read(&permit, false, now + Duration::from_secs(299), 300_000),
        Err(Refusal::Unavailable)
    );
    assert_eq!(
        authority.begin_read(
            "phone",
            &signed_request(&grant, &lease, 1, 4),
            now + Duration::from_secs(300)
        ),
        Err(Refusal::Expired)
    );

    let lease = unlocked(&authority, &grant, now);
    for i in 1..=12_u64 {
        let elapsed = i * 299;
        let request = signed_request(&grant, &lease, 1, u128::from(100 + i));
        let permit = authority
            .begin_read("phone", &request, now + Duration::from_secs(elapsed))
            .unwrap();
        authority
            .finish_read(
                &permit,
                true,
                now + Duration::from_secs(elapsed),
                1_000 + elapsed * 1_000,
            )
            .unwrap();
    }
    assert_eq!(
        authority.begin_read(
            "phone",
            &signed_request(&grant, &lease, 1, 200),
            now + Duration::from_secs(3_600)
        ),
        Err(Refusal::Expired)
    );
}

#[test]
fn suspended_time_expires_an_idle_period_before_protected_read() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let (authority, ticks) = clocked_authority(temporary.path());
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    ticks.store(10_000 + 300 * 100, Ordering::SeqCst);
    assert!(matches!(
        authority.begin_read("phone", &signed_request(&grant, &lease, 0, 901), now),
        Err(Refusal::Expired)
    ));
}

#[test]
fn suspended_time_expires_in_flight_delivery() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let (authority, ticks) = clocked_authority(temporary.path());
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    let permit = authority
        .begin_read("phone", &signed_request(&grant, &lease, 1, 902), now)
        .unwrap();
    ticks.store(10_000 + 300 * 100, Ordering::SeqCst);
    assert_eq!(
        authority.finish_read(&permit, true, now, 1_000),
        Err(Refusal::Expired)
    );
}

#[test]
fn delayed_delivery_does_not_extend_idle_past_the_phone_interaction() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let (authority, ticks) = clocked_authority(temporary.path());
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    ticks.store(10_000 + 100 * 100, Ordering::SeqCst);
    let permit = authority
        .begin_read("phone", &signed_request(&grant, &lease, 1, 903), now)
        .unwrap();
    ticks.store(10_000 + 200 * 100, Ordering::SeqCst);
    authority.finish_read(&permit, true, now, 201_000).unwrap();
    let next = authority
        .begin_read("phone", &signed_request(&grant, &lease, 0, 905), now)
        .unwrap();
    let frame: Value = serde_json::from_slice(&next.frame).unwrap();
    assert_eq!(frame["period"]["idle_expires_at_ms"], 400_990);
    ticks.store(10_000 + 400 * 100, Ordering::SeqCst);
    assert!(matches!(
        authority.begin_read("phone", &signed_request(&grant, &lease, 0, 904), now),
        Err(Refusal::Expired)
    ));
}

#[test]
fn older_delayed_interaction_cannot_shorten_a_newer_idle_deadline() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let (authority, ticks) = clocked_authority(temporary.path());
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    ticks.store(10_000 + 100 * 100, Ordering::SeqCst);
    let earlier = authority
        .begin_read("phone", &signed_request(&grant, &lease, 1, 920), now)
        .unwrap();
    ticks.store(10_000 + 150 * 100, Ordering::SeqCst);
    let later = authority
        .begin_read("phone", &signed_request(&grant, &lease, 1, 921), now)
        .unwrap();
    ticks.store(10_000 + 200 * 100, Ordering::SeqCst);
    authority.finish_read(&later, true, now, 201_000).unwrap();
    ticks.store(10_000 + 220 * 100, Ordering::SeqCst);
    authority.finish_read(&earlier, true, now, 221_000).unwrap();
    ticks.store(10_000 + 440 * 100, Ordering::SeqCst);
    let next = authority
        .begin_read("phone", &signed_request(&grant, &lease, 0, 922), now)
        .unwrap();
    let frame: Value = serde_json::from_slice(&next.frame).unwrap();
    assert_eq!(frame["period"]["idle_expires_at_ms"], 450_990);
    ticks.store(10_000 + 450 * 100, Ordering::SeqCst);
    assert!(matches!(
        authority.begin_read("phone", &signed_request(&grant, &lease, 0, 923), now),
        Err(Refusal::Expired)
    ));
}

#[test]
fn unsupported_sleep_clock_cannot_start_a_working_period() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open_with_clock(
        &temporary.path().join("grants"),
        &"01".repeat(32),
        Arc::new(|| {
            Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                "unsupported",
            ))
        }),
    )
    .unwrap();
    let grant = approved(&authority, temporary.path(), now);
    let challenge = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    assert_eq!(
        authority.unlock("phone", &signed_proof(&grant, &challenge), now, 1_000),
        Err(Refusal::Unsupported)
    );
}

#[test]
fn suspended_time_counts_toward_absolute_cap_despite_interaction() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let (authority, ticks) = clocked_authority(temporary.path());
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    for step in 1..=12_u64 {
        ticks.store(10_000 + step * 299 * 100, Ordering::SeqCst);
        let permit = authority
            .begin_read(
                "phone",
                &signed_request(&grant, &lease, 1, u128::from(910 + step)),
                now,
            )
            .unwrap();
        authority.finish_read(&permit, true, now, 1_000).unwrap();
    }
    ticks.store(10_000 + 3_600 * 100, Ordering::SeqCst);
    assert!(matches!(
        authority.begin_read("phone", &signed_request(&grant, &lease, 1, 999), now),
        Err(Refusal::Expired)
    ));
}

#[test]
fn unavailable_rewinding_or_changed_namespace_clock_cannot_authorize_reads() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let current = Arc::new(Mutex::new(Some(super::sleep_clock::Sample {
        centiseconds: 10_000,
        namespace: "time:[1]".into(),
    })));
    let source = Arc::clone(&current);
    let authority = Authority::open_with_clock(
        &temporary.path().join("grants"),
        &"01".repeat(32),
        Arc::new(move || {
            source
                .lock()
                .unwrap()
                .clone()
                .ok_or_else(|| std::io::Error::other("unavailable"))
        }),
    )
    .unwrap();
    let grant = approved(&authority, temporary.path(), now);
    let lease = unlocked(&authority, &grant, now);
    current.lock().unwrap().as_mut().unwrap().centiseconds = 11_000;
    authority
        .begin_read("phone", &signed_request(&grant, &lease, 0, 1_001), now)
        .unwrap();
    current.lock().unwrap().as_mut().unwrap().centiseconds = 10_999;
    assert!(matches!(
        authority.begin_read("phone", &signed_request(&grant, &lease, 0, 1_002), now),
        Err(Refusal::Unavailable)
    ));
    *current.lock().unwrap() = Some(super::sleep_clock::Sample {
        centiseconds: 11_001,
        namespace: "time:[2]".into(),
    });
    assert!(matches!(
        authority.begin_read("phone", &signed_request(&grant, &lease, 0, 1_003), now),
        Err(Refusal::Unavailable)
    ));
    *current.lock().unwrap() = None;
    assert!(matches!(
        authority.begin_read("phone", &signed_request(&grant, &lease, 0, 1_004), now),
        Err(Refusal::Unavailable)
    ));
}

#[test]
fn signed_reads_resist_tampering_replay_and_revocation_races() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    let challenge = authority
        .challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000)
        .unwrap();
    let old_proof = signed_proof(&grant, &challenge);
    let lease = authority.unlock("phone", &old_proof, now, 1_000).unwrap();
    let request = signed_request(&grant, &lease, 1, 1);
    let mut malformed = signed_request(&grant, &lease, 1, 3);
    malformed.grant_id = "invalid".into();
    assert_eq!(
        authority.begin_read("phone", &malformed, now),
        Err(Refusal::Malformed)
    );
    let mut forged = signed_request(&grant, &lease, 0, 2);
    forged.interaction = 1;
    assert_eq!(
        authority.begin_read("phone", &forged, now),
        Err(Refusal::Unauthenticated)
    );
    let permit = authority.begin_read("phone", &request, now).unwrap();
    assert_eq!(
        authority.begin_read("phone", &signed_session_request(&grant, &lease, 14), now),
        Err(Refusal::OutOfScope)
    );
    assert_eq!(
        authority.begin_read("phone", &signed_session_request(&grant, &lease, 13), now),
        Err(Refusal::OutOfScope)
    );
    assert_eq!(
        super::super::verify_phone_control_frame(&permit.frame, &grant.receiver_identity),
        Ok(())
    );
    assert_eq!(
        authority.begin_read("phone", &request, now),
        Err(Refusal::Unauthenticated)
    );
    authority.disable("phone").unwrap();
    assert_eq!(
        authority.finish_read(&permit, true, now, 1_000),
        Err(Refusal::Revoked)
    );
    assert_eq!(
        authority.begin_read("phone", &request, now),
        Err(Refusal::Revoked)
    );
    drop(authority);
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let replacement = approved(&authority, temporary.path(), now);
    assert_ne!(grant.grant_id, replacement.grant_id);
    assert!(replacement.grant_revision > grant.grant_revision);
    assert_eq!(
        authority.unlock("phone", &old_proof, now, 1_000),
        Err(Refusal::Unauthenticated)
    );
    assert_eq!(
        authority.begin_read("phone", &request, now),
        Err(Refusal::Revoked)
    );
}

#[test]
fn other_permission_groups_do_not_imply_read_access() {
    let temporary = tempfile::tempdir().unwrap();
    let now = Instant::now();
    let authority = Authority::open(&temporary.path().join("grants"), &"01".repeat(32)).unwrap();
    let fixture: Value = serde_json::from_str(FIXTURE).unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let offer = authority.start("phone", now, 1_000).unwrap();
    authority
        .submit(
            "phone",
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            read_key,
            now,
        )
        .unwrap();
    let grant = authority
        .approve(
            "phone",
            &offer.enrollment_id,
            key,
            read_key,
            Scope {
                projects: vec![temporary.path().to_str().unwrap().into()],
                agents: vec!["codex".into()],
                groups: vec!["operate_sessions".into()],
            },
            &[],
            now,
        )
        .unwrap();
    let lease = unlocked(&authority, &grant, now);
    let request = signed_request(&grant, &lease, 1, 1);
    let mut forged = signed_request(&grant, &lease, 0, 2);
    forged.interaction = 1;
    assert_eq!(
        authority.begin_read("phone", &forged, now),
        Err(Refusal::Unauthenticated)
    );
    assert_eq!(
        authority.begin_read("phone", &request, now),
        Err(Refusal::OutOfScope)
    );
    assert_eq!(
        authority.begin_read("phone", &signed_session_request(&grant, &lease, 14), now),
        Err(Refusal::OutOfScope)
    );
    assert_eq!(
        authority.begin_read("phone", &signed_session_request(&grant, &lease, 13), now),
        Err(Refusal::OutOfScope)
    );
}

#[cfg(unix)]
#[test]
fn uncertain_grant_persistence_seals_the_running_authority() {
    use std::os::unix::fs::PermissionsExt;

    let temporary = tempfile::tempdir().unwrap();
    let directory = temporary.path().join("grants");
    let now = Instant::now();
    let authority = Authority::open(&directory.join("state"), &"01".repeat(32)).unwrap();
    let grant = approved(&authority, temporary.path(), now);
    std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o500)).unwrap();
    assert_eq!(authority.disable("phone"), Err(Refusal::Unavailable));
    assert_eq!(
        authority.challenge("phone", &grant.grant_id, grant.grant_revision, now, 1_000),
        Err(Refusal::Unavailable)
    );
    std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o700)).unwrap();
}
