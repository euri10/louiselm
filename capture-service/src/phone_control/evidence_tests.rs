//! Durable action evidence stores.

use super::{
    ActionEvidence, ActionEvidenceError, ActionEvidenceStore, ActionIdentity, ActionOutcome,
    ActionReservation, ReplacementLink,
};

#[test]
fn replacement_link_survives_archive_reopen_and_rejects_changed_identity() {
    use sha2::{Digest, Sha256};
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("actions");
    let target = "11".repeat(16);
    let entry = "22".repeat(16);
    let original = "33".repeat(16);
    let mut payload = vec![1];
    payload.extend([0x11; 16]);
    payload.extend([0x22; 16]);
    payload.extend([0x33; 16]);
    let identity = ActionIdentity {
        operation_id: "01".repeat(16),
        receiver_identity: "02".repeat(32),
        controller_id: "03".repeat(16),
        subject_id: "04".repeat(16),
        action: 11,
        payload_hash: crate::hex::lower_hex(&Sha256::digest(payload)),
        grant_id: "06".repeat(16),
        grant_revision: 1,
        period_id: "07".repeat(16),
        expected_revision: 1,
        project: root.path().to_str().unwrap().into(),
        agent: "codex".into(),
        recorded_at_ms: 1,
    };
    let link = ReplacementLink {
        target_turn_id: target,
        entry_id: Some(entry),
        original_operation_id: Some(original),
    };
    let store = ActionEvidenceStore::create_fixture(&directory).unwrap();
    assert_eq!(
        store.reserve_session_prompt_linked(&identity, &[], Some(&link)),
        Ok(ActionReservation::New)
    );
    store
        .report_fixture(
            &identity,
            &ActionOutcome::Dispatched {
                evidence: "08".repeat(32),
            },
            2,
        )
        .unwrap();
    drop(store);
    let reopened = ActionEvidenceStore::open_existing(&directory).unwrap();
    assert_eq!(
        reopened.lookup(&identity.operation_id).unwrap().replacement,
        Some(link.clone())
    );
    let mut altered = link;
    altered.original_operation_id = Some("44".repeat(16));
    assert!(!super::valid_replacement(&identity, Some(&altered)));
    assert_eq!(
        reopened.reserve_session_prompt_linked(&identity, &[], Some(&altered)),
        Err(ActionEvidenceError::Conflict)
    );
}

#[test]
#[expect(
    clippy::too_many_lines,
    reason = "The scenario checks the same bound archive before, during, and after barrier loss."
)]
fn archive_reservation_is_serialized_with_generation_and_refuses_a_lost_barrier() {
    use std::{sync::mpsc, time::Duration};

    let root = tempfile::tempdir().unwrap();
    let tls = root.path().join("tls");
    std::fs::create_dir(&tls).unwrap();
    let (receiver, generation, registrar) = super::super::barrier::receiver_fixture(&tls);
    let anchor: serde_json::Value =
        serde_json::from_slice(&std::fs::read(tls.join("phone-admission-barrier.json")).unwrap())
            .unwrap();
    let body = &anchor["body"];
    let binding: super::BarrierBinding = serde_json::from_value(serde_json::json!({
        "anchor": body["anchor"], "lock": body["lock"], "lock_nonce": body["lock_nonce"],
        "registrar": body["registrar"], "registrar_nonce": body["registrar_nonce"],
        "cutoff": body["cutoff"], "cutoff_nonce": body["cutoff_nonce"],
    }))
    .unwrap();
    let barrier = super::Barrier::existing(&tls, &receiver, binding.clone()).unwrap();
    let directory = root.path().join("actions");
    let guard = tls.join("phone-action-evidence.json");
    super::initialize_receiver_fixture(&directory, &guard, &receiver);
    let bytes = std::fs::read(directory.join("actions.json")).unwrap();
    super::write_guard(
        &super::GuardBinding {
            path: guard.clone(),
            receiver: receiver.clone(),
            generation: generation.clone(),
            barrier: Some(binding),
            kind: super::ActionEvidenceKind::Archive,
        },
        &bytes,
    )
    .unwrap();
    let store = ActionEvidenceStore::open_bound(
        &directory,
        &guard,
        &receiver,
        super::ActionEvidenceKind::Archive,
    )
    .unwrap();
    let identity = ActionIdentity {
        operation_id: "01".repeat(16),
        receiver_identity: receiver,
        controller_id: "03".repeat(16),
        subject_id: "04".repeat(16),
        action: 3,
        payload_hash: "05".repeat(32),
        grant_id: "06".repeat(16),
        grant_revision: 1,
        period_id: "07".repeat(16),
        expected_revision: 1,
        project: std::fs::canonicalize(root.path())
            .unwrap()
            .to_str()
            .unwrap()
            .into(),
        agent: "codex".into(),
        recorded_at_ms: 1,
    };
    assert_eq!(
        store.reserve_session_prompt(&"08".repeat(16), &identity, &[]),
        Err(ActionEvidenceError::Unavailable)
    );
    let (started_tx, started_rx) = mpsc::channel();
    let (result_tx, result_rx) = mpsc::channel();
    std::thread::scope(|scope| {
        barrier
            .with_generation(&generation, || {
                scope.spawn(|| {
                    started_tx.send(()).unwrap();
                    result_tx
                        .send(store.reserve_session_prompt(&generation, &identity, &[]))
                        .unwrap();
                });
                started_rx.recv_timeout(Duration::from_secs(2)).unwrap();
                assert_eq!(
                    result_rx.recv_timeout(Duration::from_millis(100)),
                    Err(mpsc::RecvTimeoutError::Timeout)
                );
            })
            .unwrap();
        assert_eq!(
            result_rx.recv_timeout(Duration::from_secs(3)).unwrap(),
            Ok(ActionReservation::New)
        );
    });
    assert_eq!(
        store.lookup(&identity.operation_id).unwrap().outcome,
        ActionOutcome::Unknown
    );
    let accepted = ActionOutcome::Accepted {
        evidence: "0a".repeat(32),
    };
    let (started_tx, started_rx) = mpsc::channel();
    let (result_tx, result_rx) = mpsc::channel();
    std::thread::scope(|scope| {
        barrier
            .with_generation(&generation, || {
                scope.spawn(|| {
                    started_tx.send(()).unwrap();
                    result_tx
                        .send(store.report(&identity, &accepted, 2))
                        .unwrap();
                });
                started_rx.recv_timeout(Duration::from_secs(2)).unwrap();
                assert_eq!(
                    result_rx.recv_timeout(Duration::from_millis(100)),
                    Err(mpsc::RecvTimeoutError::Timeout)
                );
            })
            .unwrap();
        assert_eq!(
            result_rx.recv_timeout(Duration::from_secs(3)).unwrap(),
            Ok(())
        );
    });
    assert_eq!(
        store.lookup(&identity.operation_id).unwrap().outcome,
        accepted
    );
    let mut next = identity.clone();
    next.operation_id = "02".repeat(16);
    std::fs::remove_file(tls.join("phone-admission-cutoff.json")).unwrap();
    assert_eq!(
        store.reserve_session_prompt(
            &generation,
            &next,
            std::slice::from_ref(&identity.operation_id)
        ),
        Err(ActionEvidenceError::Unavailable)
    );
    assert_eq!(
        store.lookup(&next.operation_id),
        Err(ActionEvidenceError::Unavailable)
    );
    assert_eq!(
        store.report(
            &identity,
            &ActionOutcome::Dispatched {
                evidence: "0b".repeat(32),
            },
            3,
        ),
        Err(ActionEvidenceError::Unavailable)
    );
    drop(registrar);
}

#[test]
fn lock_releases_even_when_its_descriptor_was_cloned() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("actions");
    let store = ActionEvidenceStore::create_fixture(&path).unwrap();
    let inherited = store.lock.0.file().unwrap().try_clone().unwrap();
    drop(store);
    let reopened = ActionEvidenceStore::open_existing(&path).unwrap();
    drop(reopened);
    drop(inherited);
}

fn capacity_request(project: &std::path::Path) -> ActionIdentity {
    ActionIdentity {
        operation_id: "01".repeat(16),
        receiver_identity: "02".repeat(32),
        controller_id: "03".repeat(16),
        subject_id: "04".repeat(16),
        action: 3,
        payload_hash: "05".repeat(32),
        grant_id: "06".repeat(16),
        grant_revision: 1,
        period_id: "07".repeat(16),
        expected_revision: 1,
        project: std::fs::canonicalize(project)
            .unwrap()
            .to_str()
            .unwrap()
            .into(),
        agent: "codex".into(),
        recorded_at_ms: 1,
    }
}

#[test]
fn oversized_fence_does_not_leave_a_begun_operation_after_restart() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("owner");
    let store = ActionEvidenceStore::create_fixture(&path).unwrap();
    let request = capacity_request(root.path());
    store.reserve_owner(&request).unwrap();
    // Fill to the exact limit with the request included as Unknown. A
    // fence needs more bytes. Remove only the request before the test.
    store
        .access(|snapshot| {
            let template = snapshot.actions[&request.operation_id].clone();
            for number in 0..2048 {
                let mut record = template.clone();
                record.identity.operation_id = format!("{number:032x}");
                snapshot
                    .actions
                    .insert(record.identity.operation_id.clone(), record);
            }
            let mut remaining = usize::try_from(super::MAX_STORE_BYTES).unwrap()
                - super::snapshot_bytes(snapshot)?.len();
            snapshot.actions.remove(&request.operation_id);
            for record in snapshot.actions.values_mut() {
                let extra = remaining.min(8192 - record.identity.agent.len());
                record.identity.agent.push_str(&"x".repeat(extra));
                remaining -= extra;
            }
            assert_eq!(remaining, 0);
            Ok(((), true))
        })
        .unwrap();
    drop(store);

    let owner = super::owner_journal::OwnerJournal::open(&path).unwrap();
    assert_eq!(
        owner.fence(&request, 2),
        Err(ActionEvidenceError::Unavailable)
    );
    drop(owner);
    let reopened = ActionEvidenceStore::open_existing(&path).unwrap();
    assert!(!reopened.is_reserved(&request.operation_id).unwrap());
    assert!(reopened.is_reserved(&"00".repeat(16)).unwrap());
}

#[test]
fn full_store_refuses_new_records_without_disabling_existing_history() {
    let root = tempfile::tempdir().unwrap();
    let store = ActionEvidenceStore::create_fixture(root.path().join("actions")).unwrap();
    let original = capacity_request(root.path());
    store.reserve_fixture(&original).unwrap();
    let result = store.access(|snapshot| {
        for number in 0..2_100 {
            let mut identity = original.clone();
            identity.operation_id = format!("{number:032x}");
            identity.agent = "x".repeat(8192);
            snapshot.actions.insert(
                identity.operation_id.clone(),
                ActionEvidence {
                    identity,
                    replacement: None,
                    outcome: ActionOutcome::Unknown,
                    phases: Vec::new(),
                    updated_at_ms: 1,
                },
            );
        }
        Ok(((), true))
    });
    assert_eq!(result, Err(ActionEvidenceError::Unavailable));
    assert_eq!(
        store.lookup(&original.operation_id).unwrap().identity,
        original
    );
}

#[test]
fn accepted_prompt_remains_reconcilable_without_blocking_distinct_sends() {
    let root = tempfile::tempdir().unwrap();
    let store = ActionEvidenceStore::create_fixture(root.path().join("actions")).unwrap();
    let first = capacity_request(root.path());
    store.reserve_session_prompt_inner(&first, &[]).unwrap();
    store
        .report_fixture(
            &first,
            &ActionOutcome::Accepted {
                evidence: "11".repeat(32),
            },
            2,
        )
        .unwrap();
    let mut next = first.clone();
    next.operation_id = "08".repeat(16);
    assert_eq!(store.unresolved(&first.receiver_identity).unwrap().len(), 1);
    assert_eq!(
        store.reserve_session_prompt_inner(&next, &[]),
        Ok(ActionReservation::New)
    );
    store
        .report_fixture(
            &first,
            &ActionOutcome::Completed {
                evidence: "22".repeat(32),
            },
            3,
        )
        .unwrap();
    assert_eq!(store.unresolved(&first.receiver_identity).unwrap().len(), 1); // The new Send is still unknown.
}

#[test]
fn durable_queued_receipts_do_not_exhaust_the_unresolved_limit() {
    let root = tempfile::tempdir().unwrap();
    let store = ActionEvidenceStore::create_fixture(root.path().join("actions")).unwrap();
    let mut identity = capacity_request(root.path());
    for index in 1..=51 {
        identity.operation_id = format!("{index:032x}");
        store.reserve_session_prompt_inner(&identity, &[]).unwrap();
        store
            .report_fixture(
                &identity,
                &ActionOutcome::Queued {
                    evidence: "11".repeat(32),
                },
                2,
            )
            .unwrap();
    }
    assert_eq!(store.unresolved(&identity.receiver_identity).unwrap(), []);
    identity.operation_id = format!("{:032x}", 52);
    assert_eq!(
        store.reserve_session_prompt_inner(&identity, &[]),
        Ok(ActionReservation::New)
    );
}

#[test]
fn removed_queued_send_is_terminal_without_claiming_no_admission() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("actions");
    let store = ActionEvidenceStore::create_fixture(&directory).unwrap();
    let mut identity = capacity_request(root.path());
    let queued = ActionOutcome::Queued {
        evidence: "11".repeat(32),
    };
    let removed: ActionOutcome =
        serde_json::from_value(serde_json::json!({"removed":{"evidence":"22".repeat(32)}}))
            .unwrap();
    store.reserve_session_prompt_inner(&identity, &[]).unwrap();
    store.report_fixture(&identity, &queued, 2).unwrap();
    store.report_fixture(&identity, &removed, 3).unwrap();
    store.report_fixture(&identity, &removed, 4).unwrap();
    assert_eq!(
        store.lookup(&identity.operation_id).unwrap().phases,
        vec![queued.clone()]
    );
    assert_eq!(
        store.report_fixture(
            &identity,
            &ActionOutcome::Dispatched {
                evidence: "33".repeat(32)
            },
            5
        ),
        Err(ActionEvidenceError::Conflict)
    );
    assert_eq!(
        store.reserve_session_prompt_inner(&identity, &[]),
        Ok(ActionReservation::Existing)
    );
    drop(store);
    let store = ActionEvidenceStore::open_existing(&directory).unwrap();
    assert_eq!(
        store.lookup(&identity.operation_id).unwrap().outcome,
        removed
    );
    identity.operation_id = "08".repeat(16);
    store.reserve_session_prompt_inner(&identity, &[]).unwrap();
    store.report_fixture(&identity, &queued, 2).unwrap();
    store
        .report_fixture(
            &identity,
            &ActionOutcome::Dispatched {
                evidence: "33".repeat(32),
            },
            3,
        )
        .unwrap();
    assert_eq!(
        store.report_fixture(&identity, &removed, 4),
        Err(ActionEvidenceError::Conflict)
    );
    store
        .report_fixture(
            &identity,
            &ActionOutcome::Completed {
                evidence: "44".repeat(32),
            },
            5,
        )
        .unwrap();
    identity.operation_id = "09".repeat(16);
    store.reserve_session_prompt_inner(&identity, &[]).unwrap();
    store.report_fixture(&identity, &queued, 2).unwrap();
    store
        .report_fixture(&identity, &ActionOutcome::Unknown, 3)
        .unwrap();
    store.report_fixture(&identity, &removed, 4).unwrap();
}

#[test]
fn unresolved_action_blocks_until_the_owner_proves_independence_or_fences_it() {
    let root = tempfile::tempdir().unwrap();
    let store = ActionEvidenceStore::create_fixture(root.path().join("actions")).unwrap();
    let first = ActionIdentity {
        operation_id: "01".repeat(16),
        receiver_identity: "02".repeat(32),
        controller_id: "03".repeat(16),
        subject_id: "04".repeat(16),
        action: 3,
        payload_hash: "05".repeat(32),
        grant_id: "06".repeat(16),
        grant_revision: 1,
        period_id: "07".repeat(16),
        expected_revision: 1,
        project: std::fs::canonicalize(root.path())
            .unwrap()
            .to_str()
            .unwrap()
            .into(),
        agent: "codex".into(),
        recorded_at_ms: 1,
    };
    assert_eq!(
        store.reserve_session_prompt_inner(&first, &[]),
        Ok(ActionReservation::New)
    );
    let mut next = first.clone();
    next.operation_id = "08".repeat(16);
    assert_eq!(
        store.reserve_session_prompt_inner(&next, &[]),
        Err(ActionEvidenceError::Unresolved)
    );
    let mut independent = next.clone();
    independent.operation_id = "0b".repeat(16);
    independent.subject_id = "09".repeat(16);
    assert_eq!(
        store.reserve_session_prompt_inner(&independent, &[]),
        Err(ActionEvidenceError::Unresolved)
    );
    assert_eq!(
        store.reserve_session_prompt_inner(&independent, std::slice::from_ref(&first.operation_id)),
        Ok(ActionReservation::New)
    );
    store
        .report_fixture(
            &first,
            &ActionOutcome::FencedNoEffect {
                evidence: "0a".repeat(32),
            },
            2,
        )
        .unwrap();
    assert_eq!(
        store.reserve_session_prompt_inner(&next, std::slice::from_ref(&independent.operation_id)),
        Ok(ActionReservation::New)
    );
}

#[test]
fn accepted_setting_blocks_dependent_actions_until_native_confirmation() {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("actions");
    let store = ActionEvidenceStore::create_fixture(&directory).unwrap();
    let setting = ActionIdentity {
        operation_id: "11".repeat(16),
        receiver_identity: "22".repeat(32),
        controller_id: "33".repeat(16),
        subject_id: "44".repeat(16),
        action: 13,
        payload_hash: "55".repeat(32),
        grant_id: "66".repeat(16),
        grant_revision: 1,
        period_id: "77".repeat(16),
        expected_revision: 1,
        project: std::fs::canonicalize(root.path())
            .unwrap()
            .to_str()
            .unwrap()
            .into(),
        agent: "codex".into(),
        recorded_at_ms: 1,
    };
    assert_eq!(
        store.reserve_session_prompt_inner(&setting, &[]),
        Ok(ActionReservation::New)
    );
    store
        .report_fixture(
            &setting,
            &ActionOutcome::Accepted {
                evidence: "88".repeat(32),
            },
            2,
        )
        .unwrap();
    drop(store);
    let store = ActionEvidenceStore::open_existing(&directory).unwrap();
    assert_eq!(
        store.unresolved(&setting.receiver_identity).unwrap()[0].identity,
        setting
    );
    let mut next = setting.clone();
    next.operation_id = "99".repeat(16);
    next.action = 3;
    assert_eq!(
        store.reserve_session_prompt_inner(&next, &[]),
        Err(ActionEvidenceError::Unresolved)
    );
    store
        .report_fixture(
            &setting,
            &ActionOutcome::Completed {
                evidence: "aa".repeat(32),
            },
            3,
        )
        .unwrap();
    assert_eq!(
        store.reserve_session_prompt_inner(&next, &[]),
        Ok(ActionReservation::New)
    );
}

#[test]
fn unresolved_creation_survives_restart_and_blocks_a_second_attempt_for_the_same_choice() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("actions");
    let first = ActionIdentity {
        operation_id: "01".repeat(16),
        receiver_identity: "02".repeat(32),
        controller_id: "03".repeat(16),
        subject_id: "04".repeat(16),
        action: 51,
        payload_hash: "05".repeat(32),
        grant_id: "06".repeat(16),
        grant_revision: 1,
        period_id: "07".repeat(16),
        expected_revision: 0,
        project: std::fs::canonicalize(root.path())
            .unwrap()
            .to_str()
            .unwrap()
            .into(),
        agent: "codex".into(),
        recorded_at_ms: 1,
    };
    let store = ActionEvidenceStore::create_fixture(&path).unwrap();
    assert_eq!(
        store.reserve_creation_inner(&first),
        Ok(ActionReservation::New)
    );
    drop(store);
    let store = ActionEvidenceStore::open_existing(&path).unwrap();
    assert_eq!(
        store.reserve_creation_inner(&first),
        Ok(ActionReservation::Existing)
    );
    let mut changed = first.clone();
    changed.payload_hash = "08".repeat(32);
    assert_eq!(
        store.reserve_creation_inner(&changed),
        Err(ActionEvidenceError::Conflict)
    );
    let mut second = first.clone();
    second.operation_id = "09".repeat(16);
    second.subject_id = "0a".repeat(16);
    assert_eq!(
        store.reserve_creation_inner(&second),
        Err(ActionEvidenceError::Unresolved)
    );
    let mut independent = second.clone();
    independent.operation_id = "0b".repeat(16);
    independent.subject_id = "0f".repeat(16);
    independent.agent = "other".into();
    assert_eq!(
        store.reserve_creation_inner(&independent),
        Ok(ActionReservation::New)
    );
    let mut prompt = second.clone();
    prompt.operation_id = "0d".repeat(16);
    prompt.action = 3;
    prompt.expected_revision = 1;
    assert_eq!(
        store.reserve_session_prompt_inner(&prompt, &[]),
        Ok(ActionReservation::New)
    );
    prompt.operation_id = "0e".repeat(16);
    prompt.subject_id = first.subject_id.clone();
    assert_eq!(
        store.reserve_session_prompt_inner(&prompt, &["0d".repeat(16)]),
        Err(ActionEvidenceError::Unresolved)
    );
    store
        .report_fixture(
            &first,
            &ActionOutcome::FencedNoEffect {
                evidence: "0c".repeat(32),
            },
            2,
        )
        .unwrap();
    assert_eq!(
        store.reserve_creation_inner(&second),
        Ok(ActionReservation::New)
    );
}
