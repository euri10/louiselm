//! Exact dismissal, restart, delivery and selection boundaries.
#![allow(
    clippy::unwrap_used,
    reason = "Behavioral fixtures assert exact results."
)]

use std::{fs, os::unix::fs::PermissionsExt, path::Path};

use louiselm_capture::{
    AttentionDraft, AttentionError, AttentionItem, AttentionKey, AttentionKind, AttentionStore,
    BrokerProjection, NotificationHealth, PairingRegistry, ProjectionChange,
};
use serde_json::json;

const FRESH: &str = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";

fn draft(operation: &str) -> AttentionDraft {
    serde_json::from_value(json!({
        "subject_kind":"session", "subject_id":"codex/session-1", "kind":"turn_ready",
        "source_operation_id":operation, "created_at_ms":100
    }))
    .unwrap()
}

fn proof_path(root: &Path, key: &AttentionKey) -> std::path::PathBuf {
    root.join(format!("stopped/{}.json", key.source_operation_id))
}

fn insert_stopped(root: &Path, store: &AttentionStore, index: u128) -> AttentionKey {
    let id = uuid::Uuid::from_u128(index).to_string();
    let item = draft(&id);
    let key = AttentionKey {
        subject_id: item.subject_id.clone(),
        subject_kind: item.subject_kind,
        kind: item.kind,
        source_operation_id: id,
    };
    store.upsert(item).unwrap();
    let path = proof_path(root, &key);
    fs::write(
        &path,
        json!({"version":1,"key":key,
            "agent":"codex","working_dir":"/project"})
        .to_string(),
    )
    .unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    key
}

fn stopped_turns(root: &Path, count: u128) -> (AttentionStore, Vec<AttentionKey>) {
    let store = AttentionStore::new(root, None).unwrap();
    let records = root.join("stopped");
    fs::create_dir(&records).unwrap();
    fs::set_permissions(&records, fs::Permissions::from_mode(0o700)).unwrap();
    let mut keys = Vec::new();
    for index in 1..=count {
        let key = insert_stopped(root, &store, index);
        keys.push(key);
    }
    assert!(
        store
            .snapshot()
            .unwrap()
            .items
            .iter()
            .all(|item| item.stopped)
    );
    (store, keys)
}

#[test]
fn dismissed_turns_survive_restart_with_or_without_proof() {
    for count in [1, 4] {
        let root = tempfile::tempdir().unwrap();
        let (store, keys) = stopped_turns(root.path(), count);
        let generation = store.snapshot().unwrap().generation;
        let stopped = root.path().join("stopped");
        fs::set_permissions(&stopped, fs::Permissions::from_mode(0o500)).unwrap();
        let cleared = store.clear_stopped(generation, &keys).unwrap();
        assert_eq!(cleared.generation, generation + 1);
        assert_eq!(cleared.items, [] as [AttentionItem; 0]);
        drop(store);
        for remove_proof in [false, true] {
            if remove_proof {
                fs::set_permissions(&stopped, fs::Permissions::from_mode(0o700)).unwrap();
            }
            for key in &keys {
                let store = AttentionStore::new(root.path(), None).unwrap();
                assert_eq!(proof_path(root.path(), key).exists(), !remove_proof);
                let replay = draft(&key.source_operation_id);
                assert_eq!(store.upsert(replay).unwrap(), cleared);
                assert_eq!(store.set_eligible(key, true).unwrap(), cleared);
                assert_eq!(store.snapshot().unwrap(), cleared);
            }
        }
        let store = AttentionStore::new(root.path(), None).unwrap();
        let reused = &keys[0].source_operation_id;
        for (index, item) in [
            draft(FRESH),
            AttentionDraft {
                subject_id: "another".into(),
                ..draft(reused)
            },
            AttentionDraft {
                kind: AttentionKind::PermissionRequired,
                ..draft(reused)
            },
        ]
        .into_iter()
        .enumerate()
        {
            assert_eq!(store.upsert(item).unwrap().items.len(), index + 1);
        }
    }
}

#[test]
fn dismissed_projection_advances_only_the_cursor_and_never_resubmits_an_alert() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("attention");
    let (store, keys) = stopped_turns(&path, 1);
    let pairing = PairingRegistry::open(root.path().join("pairing")).unwrap();
    let offer = pairing
        .issue("https://192.0.2.1:7391", &"a".repeat(64), 1000, 60_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "test", 2000).unwrap();
    pairing
        .register_notification_installation(&phone.credential, "cphonetoken00000000000")
        .unwrap();
    pairing
        .configure_notifications(NotificationHealth::Ready)
        .unwrap();
    let deliver = |store: &AttentionStore, now| {
        let mut sent = Vec::new();
        pairing
            .deliver_notifications(
                || {
                    let current = store.snapshot()?;
                    Ok(current
                        .items
                        .iter()
                        .any(|item| item.eligible)
                        .then_some(current.generation))
                },
                now,
                |_, generation| {
                    sent.push(generation);
                    Ok(())
                },
            )
            .unwrap();
        sent
    };
    let ready = store.set_eligible(&keys[0], true).unwrap();
    assert_eq!(deliver(&store, 3000), [ready.generation]);
    let proof = proof_path(&path, &keys[0]);
    let bytes = fs::read(&proof).unwrap();
    let cleared = store.clear_stopped(ready.generation, &keys).unwrap();
    assert!(!proof.exists());
    let pending = path.join(format!("{}.pending", keys[0].source_operation_id));
    fs::write(&pending, bytes).unwrap();
    fs::set_permissions(&pending, fs::Permissions::from_mode(0o600)).unwrap();
    drop(store);
    let store = AttentionStore::new(&path, None).unwrap();
    assert!(!pending.exists() && !proof.exists());
    let replay = draft(&keys[0].source_operation_id);
    assert_eq!(store.upsert(replay.clone()).unwrap(), cleared);
    assert_eq!(store.set_eligible(&keys[0], true).unwrap(), cleared);
    assert_eq!(deliver(&store, 3500), [] as [u64; 0]);
    let delayed = BrokerProjection {
        sequence: 1,
        change: ProjectionChange::Upsert {
            attention: AttentionDraft {
                created_at_ms: 999,
                ..replay
            },
        },
    };
    assert!(store.project(&delayed).unwrap().applied);
    assert_eq!(deliver(&store, 4000), [] as [u64; 0]);
    assert_eq!(store.snapshot().unwrap(), cleared);
    let store = AttentionStore::new(&path, None).unwrap();
    assert!(!store.project(&delayed).unwrap().applied);
    let fresh = BrokerProjection {
        sequence: 2,
        change: ProjectionChange::Upsert {
            attention: draft(FRESH),
        },
    };
    assert!(store.project(&fresh).unwrap().applied);
    assert_eq!(deliver(&store, 5000), [cleared.generation + 1]);
    assert_eq!(
        store.snapshot().unwrap().items[0].source_operation_id,
        FRESH
    );
}

#[test]
fn failed_dismissal_preserves_cards_and_proofs_for_retry() {
    let root = tempfile::tempdir().unwrap();
    let (store, keys) = stopped_turns(root.path(), 4);
    let before = store.snapshot().unwrap();
    let proofs = || {
        keys.iter()
            .map(|key| fs::read(proof_path(root.path(), key)).unwrap())
            .collect::<Vec<_>>()
    };
    let original = proofs();
    for mode in [0o500, 0o300] {
        fs::set_permissions(root.path(), fs::Permissions::from_mode(mode)).unwrap();
        let result = store.clear_stopped(before.generation, &keys);
        fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).unwrap();
        assert!(
            matches!(result, Err(AttentionError::Io(err)) if err.kind() == std::io::ErrorKind::PermissionDenied)
        );
        assert_eq!(proofs(), original);
        assert_eq!(store.snapshot().unwrap(), before);
    }
    assert_eq!(
        store.clear_stopped(before.generation, &keys).unwrap().items,
        [] as [AttentionItem; 0]
    );
}

#[test]
fn uncertain_turn_aborts_the_whole_dismissal() {
    let root = tempfile::tempdir().unwrap();
    let (store, keys) = stopped_turns(root.path(), 4);
    let current = store.snapshot().unwrap();
    let path = proof_path(root.path(), &keys[3]);
    let proof = fs::read(&path).unwrap();
    fs::write(&path, b"{}").unwrap();
    assert!(
        matches!(store.clear_stopped(current.generation, &keys), Err(AttentionError::Invalid(reason)) if reason == "Attention changed; refresh the displayed results")
    );
    let refreshed = store.snapshot().unwrap();
    assert_eq!(refreshed.items.len(), 4);
    assert_eq!(
        refreshed.items.iter().filter(|item| item.stopped).count(),
        3
    );
    assert!(
        matches!(store.clear_stopped(refreshed.generation, &keys[3..]), Err(AttentionError::Invalid(reason)) if reason == "Session stop has not been verified")
    );
    assert_eq!(fs::read(&path).unwrap(), b"{}");
    assert!(
        keys[..3]
            .iter()
            .all(|key| proof_path(root.path(), key).is_file())
    );
    fs::write(path, proof).unwrap();
    assert_eq!(store.snapshot().unwrap().items, current.items);
}

#[test]
fn dismissed_bulk_is_one_generation_even_beyond_a_seen_page() {
    let root = tempfile::tempdir().unwrap();
    let (store, keys) = stopped_turns(root.path(), 51);
    let generation = store.snapshot().unwrap().generation;
    let cleared = store.clear_stopped(generation, &keys).unwrap();
    assert_eq!(cleared.generation, generation + 1);
    assert_eq!(cleared.items, [] as [AttentionItem; 0]);
}

#[test]
fn seen_turns_are_not_dismissals() {
    let root = tempfile::tempdir().unwrap();
    let (store, keys) = stopped_turns(root.path(), 1);
    let generation = store.snapshot().unwrap().generation;
    assert_eq!(
        store.clear_seen(generation, &keys).unwrap().items,
        [] as [AttentionItem; 0]
    );
    let reopened = AttentionStore::new(root.path(), None).unwrap();
    let replay = reopened
        .upsert(draft(&keys[0].source_operation_id))
        .unwrap();
    assert_eq!(replay.items.len(), 1);
    assert!(reopened.snapshot().unwrap().items[0].stopped);
}

#[test]
fn invalid_or_contradictory_dismissals_fail_closed() {
    let root = tempfile::tempdir().unwrap();
    let (store, keys) = stopped_turns(root.path(), 1);
    let path = root.path().join("attention.json");
    let mut state: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert!(state.get("dismissed_turns").is_none());
    for (session, operation, reason) in [
        (
            "",
            FRESH,
            "subject_id is empty, too long, or contains whitespace",
        ),
        ("test", "bad", "source_operation_id must be a UUID"),
        (
            keys[0].subject_id.as_str(),
            keys[0].source_operation_id.as_str(),
            "dismissed turn is still unresolved",
        ),
    ] {
        state["dismissed_turns"] = json!([[session, operation]]);
        fs::write(&path, state.to_string()).unwrap();
        assert!(
            matches!(store.snapshot(), Err(AttentionError::Invalid(message)) if message == reason)
        );
    }
}

#[test]
fn consumed_stopped_proofs_do_not_accumulate_across_restarts() {
    let root = tempfile::tempdir().unwrap();
    stopped_turns(root.path(), 0);
    let open = || AttentionStore::new(root.path(), None).unwrap();
    for index in 1..=4 {
        let store = open();
        let key = insert_stopped(root.path(), &store, index);
        let before = store.snapshot().unwrap();
        assert_eq!(before.items.len(), 1);
        assert!(before.items[0].stopped);
        let cleared = store
            .clear_stopped(before.generation, std::slice::from_ref(&key))
            .unwrap();
        assert_eq!(cleared.generation, before.generation + 1);
        assert_eq!(cleared.items, [] as [AttentionItem; 0]);
        let reopened = open();
        assert_eq!(reopened.snapshot().unwrap(), cleared);
        assert_eq!(
            reopened.upsert(draft(&key.source_operation_id)).unwrap(),
            cleared
        );
    }
    let store = open();
    assert_eq!(store.upsert(draft(FRESH)).unwrap().items.len(), 1);
    assert_eq!(
        store.snapshot().unwrap().items[0].source_operation_id,
        FRESH
    );
    assert_eq!(
        fs::read_dir(root.path().join("stopped")).unwrap().count(),
        0
    );
}

#[test]
fn cleanup_without_a_dismissal_cannot_remove_a_proof() {
    let root = tempfile::tempdir().unwrap();
    let (store, keys) = stopped_turns(root.path(), 1);
    let path = root.path().join("attention.json");
    let mut state: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    state["retiring_stops"] = json!({(keys[0].source_operation_id.clone()): vec![0u8;32]});
    fs::write(&path, state.to_string()).unwrap();
    assert!(
        matches!(store.snapshot(), Err(AttentionError::Invalid(reason)) if reason == "missing stop dismissal")
    );
    assert!(proof_path(root.path(), &keys[0]).is_file());
}
