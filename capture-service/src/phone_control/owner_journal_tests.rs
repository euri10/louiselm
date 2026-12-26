#![allow(
    clippy::expect_used,
    clippy::panic,
    clippy::unwrap_used,
    reason = "test fixtures and assertions"
)]

use std::{fs, sync::Arc, thread};

use super::{Begin, Fence, OwnerJournal, handle};
use crate::phone_control::{ActionEvidenceError, ActionIdentity, ActionOutcome};

fn identity(project: &std::path::Path, id: u8) -> ActionIdentity {
    ActionIdentity {
        operation_id: format!("{id:02x}").repeat(16),
        receiver_identity: "02".repeat(32),
        controller_id: "03".repeat(16),
        subject_id: "04".repeat(16),
        action: 3,
        payload_hash: "05".repeat(32),
        grant_id: "06".repeat(16),
        grant_revision: 1,
        period_id: "07".repeat(16),
        expected_revision: 2,
        project: fs::canonicalize(project).unwrap().to_str().unwrap().into(),
        agent: "codex".into(),
        recorded_at_ms: 1_000,
    }
}

#[test]
fn fence_survives_restart_and_excludes_a_late_original() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let request = identity(temp.path(), 1);
    let owner = OwnerJournal::create_fixture(&path).unwrap();
    let Fence::Fenced(evidence) = owner.fence(&request, 2_000).unwrap() else {
        panic!("the first fence should win");
    };
    drop(owner);
    let owner = OwnerJournal::open(&path).unwrap();
    assert_eq!(
        owner.fence(&request, 3_000),
        Ok(Fence::Fenced(evidence.clone()))
    );
    assert_eq!(
        owner.begin(&request),
        Ok(Begin::Existing(ActionOutcome::FencedNoEffect { evidence }))
    );
    let mut changed = request.clone();
    changed.payload_hash = "08".repeat(32);
    assert_eq!(owner.begin(&changed), Err(ActionEvidenceError::Conflict));
}

#[test]
fn begun_attempt_remains_unknown_and_cannot_be_fenced_by_absence() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let request = identity(temp.path(), 2);
    let owner = OwnerJournal::create_fixture(&path).unwrap();
    assert_eq!(owner.begin(&request), Ok(Begin::New));
    drop(owner);
    let owner = OwnerJournal::open(&path).unwrap();
    assert_eq!(
        owner.begin(&request),
        Ok(Begin::Existing(ActionOutcome::Unknown))
    );
    assert_eq!(owner.fence(&request, 2_000), Ok(Fence::Uncertain));
    fs::remove_file(path.join("actions.json")).unwrap();
    assert_eq!(
        owner.fence(&request, 3_000),
        Err(ActionEvidenceError::Unavailable)
    );
}

#[test]
fn removing_journal_and_lock_never_reopens_an_old_operation() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let request = identity(temp.path(), 12);
    let owner = OwnerJournal::create_fixture(&path).unwrap();
    assert_eq!(owner.begin(&request), Ok(Begin::New));
    drop(owner);
    fs::remove_dir_all(&path).unwrap();
    fs::remove_file(path.with_extension("lock")).unwrap();
    assert!(matches!(
        OwnerJournal::open(&path),
        Err(ActionEvidenceError::Unavailable)
    ));
    assert!(!path.exists());
    assert!(!path.with_extension("lock").exists());
}

#[test]
fn damaged_storage_cannot_confirm_a_new_fence() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let owner = OwnerJournal::create_fixture(&path).unwrap();
    let request = identity(temp.path(), 11);
    fs::write(path.join("seal.json"), b"{}").unwrap();
    assert_eq!(
        owner.fence(&request, 2_000),
        Err(ActionEvidenceError::Unavailable)
    );
    assert_eq!(owner.begin(&request), Err(ActionEvidenceError::Unavailable));
    drop(owner);
    assert!(matches!(
        OwnerJournal::open(&path),
        Err(ActionEvidenceError::Unavailable)
    ));
}

#[test]
fn malformed_fence_times_do_not_reserve_an_operation() {
    let temp = tempfile::tempdir().unwrap();
    let owner = OwnerJournal::create_fixture(temp.path().join("owner")).unwrap();
    for (id, at_ms) in [(7, 999), (8, crate::phone_control::MAX_INTEGER + 1)] {
        let request = identity(temp.path(), id);
        assert_eq!(
            owner.fence(&request, at_ms),
            Err(ActionEvidenceError::Malformed)
        );
        assert_eq!(owner.begin(&request), Ok(Begin::New));
    }
}

#[test]
fn inspect_is_exact_and_never_reserves_missing_evidence() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let request = identity(temp.path(), 9);
    let inspect = |request: &ActionIdentity| {
        let message = serde_json::json!({"v":1,"type":"inspect","identity":request});
        handle(&path, message.to_string().as_bytes())
    };

    assert_eq!(inspect(&request)["code"], "unavailable");
    assert!(!path.exists());
    assert!(!path.with_extension("lock").exists());

    let owner = OwnerJournal::create_fixture(&path).unwrap();
    assert_eq!(owner.begin(&request), Ok(Begin::New));
    drop(owner);
    assert_eq!(inspect(&request)["outcome"], "unknown");

    let mut changed = request.clone();
    changed.payload_hash = "0a".repeat(32);
    assert_eq!(inspect(&changed)["code"], "conflict");
    let missing = identity(temp.path(), 10);
    assert_eq!(inspect(&missing)["code"], "unavailable");
    let owner = OwnerJournal::open(&path).unwrap();
    assert_eq!(owner.begin(&missing), Ok(Begin::New));
    drop(owner);

    fs::remove_file(path.join("actions.json")).unwrap();
    assert_eq!(inspect(&request)["code"], "unavailable");
}

#[test]
fn only_native_owner_outcomes_for_the_exact_identity_are_retained() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let request = identity(temp.path(), 4);
    let owner = OwnerJournal::create_fixture(&path).unwrap();
    assert_eq!(owner.begin(&request), Ok(Begin::New));
    let outcome = ActionOutcome::Accepted {
        evidence: "09".repeat(32),
    };
    let mut changed = request.clone();
    changed.subject_id = "0a".repeat(16);
    assert_eq!(
        owner.report(&changed, &outcome, 2_000),
        Err(ActionEvidenceError::Conflict)
    );
    owner.report(&request, &outcome, 2_000).unwrap();
    drop(owner);
    let owner = OwnerJournal::open(&path).unwrap();
    assert_eq!(owner.begin(&request), Ok(Begin::Existing(outcome)));
    assert_eq!(owner.fence(&request, 3_000), Ok(Fence::Uncertain));
}

#[test]
fn owner_can_fence_a_begun_action_after_proving_no_effect() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let request = identity(temp.path(), 6);
    let owner = OwnerJournal::create_fixture(&path).unwrap();
    assert_eq!(owner.begin(&request), Ok(Begin::New));
    let fence = ActionOutcome::FencedNoEffect {
        evidence: "0b".repeat(32),
    };
    owner.report(&request, &fence, 2_000).unwrap();
    drop(owner);
    let owner = OwnerJournal::open(&path).unwrap();
    assert_eq!(owner.begin(&request), Ok(Begin::Existing(fence)));
}

#[test]
fn concurrent_begin_and_fence_have_only_one_safe_winner() {
    let temp = tempfile::tempdir().unwrap();
    let request = identity(temp.path(), 3);
    let owner = Arc::new(OwnerJournal::create_fixture(temp.path().join("owner")).unwrap());
    let first = Arc::clone(&owner);
    let original = request.clone();
    let begun = thread::spawn(move || first.begin(&original));
    let second = Arc::clone(&owner);
    let original = request.clone();
    let fenced = thread::spawn(move || second.fence(&original, 2_000));
    let begun = begun.join().unwrap().unwrap();
    let fenced = fenced.join().unwrap().unwrap();
    assert!(matches!(
        (&begun, &fenced),
        (Begin::New, Fence::Uncertain) | (Begin::Existing(_), Fence::Fenced(_))
    ));
    assert!(matches!(owner.begin(&request), Ok(Begin::Existing(_))));
}

#[test]
fn malformed_owner_commands_do_not_initialize_storage() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let request = identity(temp.path(), 5);
    for message in [
        serde_json::json!({"v":2,"type":"begin","identity":request}),
        serde_json::json!({"v":1,"type":"begin","identity":request,"role":"operator"}),
        serde_json::json!({"v":1,"type":"fence","identity":request}),
        serde_json::json!({"v":1,"type":"inspect","identity":request,"payload":"secret prompt"}),
    ] {
        assert_eq!(
            handle(&path, message.to_string().as_bytes())["code"],
            "malformed"
        );
        assert!(!path.exists());
    }
}

#[test]
fn interrupted_requires_prompt_dispatch_and_never_proves_no_effect() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("owner");
    let owner = OwnerJournal::create_fixture(&path).unwrap();
    let interrupted: ActionOutcome =
        serde_json::from_value(serde_json::json!({"interrupted":{"evidence":"45".repeat(32)}}))
            .unwrap();
    let accepted = ActionOutcome::Accepted {
        evidence: "46".repeat(32),
    };
    let queued = ActionOutcome::Queued {
        evidence: "46".repeat(32),
    };
    for (id, action, admission, allowed) in [
        (1, 3, Some(&accepted), true),
        (2, 3, Some(&queued), true),
        (3, 11, None, true),
        (4, 9, None, false),
        (5, 3, None, false),
        (6, 11, Some(&accepted), false),
    ] {
        let mut request = identity(temp.path(), id);
        request.action = action;
        assert_eq!(owner.begin(&request), Ok(Begin::New));
        assert_eq!(
            owner.report(&request, &interrupted, 1100),
            Err(ActionEvidenceError::Conflict)
        );
        if let Some(admission) = admission {
            owner.report(&request, admission, 1200).unwrap();
        }
        assert_eq!(
            owner.report(&request, &interrupted, 1250),
            Err(ActionEvidenceError::Conflict)
        );
        owner
            .report(
                &request,
                &ActionOutcome::Dispatched {
                    evidence: "47".repeat(32),
                },
                1300,
            )
            .unwrap();
        let result = owner.report(&request, &interrupted, 1400);
        if allowed {
            result.unwrap();
            assert_eq!(
                owner.report(&request, &ActionOutcome::Unknown, 1500),
                Err(ActionEvidenceError::Conflict)
            );
            assert_eq!(
                owner.begin(&request),
                Ok(Begin::Existing(interrupted.clone()))
            );
        } else {
            assert_eq!(result, Err(ActionEvidenceError::Conflict));
        }
        assert_eq!(owner.fence(&request, 1600), Ok(Fence::Uncertain));
    }
}

#[test]
fn vanished_project_does_not_prevent_excluding_a_late_begin() {
    let temp = tempfile::tempdir().unwrap();
    let owner = OwnerJournal::create_fixture(temp.path().join("owner")).unwrap();
    let mut request = identity(temp.path(), 1);
    request.project.push_str("/ended");
    let result = owner.fence(&request, 1100).unwrap();
    assert!(matches!(result, Fence::Fenced(_)));
    fs::create_dir(&request.project).unwrap();
    assert!(matches!(
        owner.begin(&request),
        Ok(Begin::Existing(ActionOutcome::FencedNoEffect { .. }))
    ));
}
