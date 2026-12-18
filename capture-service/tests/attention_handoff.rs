//! Offline editor handoff to the durable Attention store.
#![allow(
    clippy::unwrap_used,
    reason = "Fixture setup and behavioral assertions"
)]

use louiselm_capture::{AttentionDraft, AttentionError, AttentionKey, AttentionStore};
use serde_json::json;
use std::{
    fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::Path,
    sync::Barrier,
    thread,
};

const OP: &str = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";

fn key() -> AttentionKey {
    serde_json::from_value(
        json!({"subject_kind":"session","subject_id":"offline-session",
        "kind":"turn_ready","source_operation_id":OP}),
    )
    .unwrap()
}

fn card() -> AttentionDraft {
    let mut value = serde_json::to_value(key()).unwrap();
    value["created_at_ms"] = 100.into();
    serde_json::from_value(value).unwrap()
}

fn proof() -> serde_json::Value {
    json!({"version":1,"key":key(),"agent":"codex","working_dir":"/project"})
}

fn deliver(path: &Path, record: &serde_json::Value) {
    fs::write(path, record.to_string()).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    fs::File::open(path).unwrap().sync_all().unwrap();
    fs::File::open(path.parent().unwrap())
        .unwrap()
        .sync_all()
        .unwrap();
}

#[test]
fn concurrent_creators_make_the_handoff_tree_private() {
    let state = tempfile::tempdir().unwrap();
    let workflow = state.path().join("louiselm/workflow");
    let root = workflow.join("attention");
    let start = Barrier::new(2);
    thread::scope(|scope| {
        for _ in 0..2 {
            scope.spawn(|| {
                start.wait();
                AttentionStore::new(&root, None).unwrap();
            });
        }
    });
    // Missing parents expose the mkdir mode even after the store repairs its root.
    for path in [workflow.parent().unwrap(), &workflow, &root] {
        assert_eq!(
            fs::metadata(path).unwrap().mode() & 0o777,
            0o700,
            "{path:?}"
        );
    }
}

#[test]
fn opening_repairs_a_wide_directory_without_following_a_symlink() {
    let state = tempfile::tempdir().unwrap();
    let root = state.path().join("attention");
    let alias = state.path().join("alias");
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o775)).unwrap();
    std::os::unix::fs::symlink(&root, &alias).unwrap();
    assert!(matches!(
        AttentionStore::new(&alias, None),
        Err(AttentionError::Io(error)) if error.kind() == std::io::ErrorKind::NotADirectory
    ));
    assert_eq!(fs::metadata(&root).unwrap().mode() & 0o777, 0o775);
    assert_eq!(fs::read_dir(&root).unwrap().count(), 0);
    AttentionStore::new(&root, None).unwrap();
    assert_eq!(fs::metadata(&root).unwrap().mode() & 0o777, 0o700);
}

#[test]
fn receipt_before_card_survives_lost_ack_and_restart() {
    let root = tempfile::tempdir().unwrap();
    let pending = root.path().join(format!("{OP}.pending"));
    let permanent = root.path().join(format!("stopped/{OP}.json"));
    deliver(&pending, &proof());
    let open = || AttentionStore::new(root.path(), None).unwrap();
    assert_eq!(open().snapshot().unwrap().items, []);
    assert!(
        permanent.is_file(),
        "Capture must durably receive unmatched proof"
    );
    assert!(!pending.exists());
    let received = fs::File::open(&permanent).unwrap();
    assert_eq!(received.metadata().unwrap().mode() & 0o777, 0o600);
    // Crash after permanent sync, before the editor handoff disappears.
    deliver(&pending, &proof());
    let store = open();
    assert!(!pending.exists());
    assert_eq!(
        received.metadata().unwrap().ino(),
        fs::metadata(&permanent).unwrap().ino()
    );
    store.upsert(card()).unwrap();
    let current = open().snapshot().unwrap();
    assert!(current.items[0].stopped);
    let dismissed = open().clear_stopped(current.generation, &[key()]).unwrap();
    assert_eq!(dismissed.items, []);
    assert_eq!(open().snapshot().unwrap().items, []);
}

#[test]
fn failed_receipt_and_conflicting_replacement_remain_retryable_and_unknown() {
    let root = tempfile::tempdir().unwrap();
    let pending = root.path().join(format!("{OP}.pending"));
    let stopped = root.path().join("stopped");
    let permanent = stopped.join(format!("{OP}.json"));
    let store = AttentionStore::new(root.path(), None).unwrap();
    store.upsert(card()).unwrap();
    deliver(&pending, &proof());
    fs::create_dir(&stopped).unwrap();
    fs::set_permissions(&stopped, fs::Permissions::from_mode(0o500)).unwrap();
    assert!(!store.snapshot().unwrap().items[0].stopped);
    assert!(!permanent.exists());
    assert_eq!(fs::read_to_string(&pending).unwrap(), proof().to_string());
    fs::set_permissions(&stopped, fs::Permissions::from_mode(0o700)).unwrap();
    let mut replacement = proof();
    replacement["working_dir"] = "/other".into();
    deliver(&permanent, &replacement);
    assert!(!store.snapshot().unwrap().items[0].stopped);
    assert_eq!(fs::read_to_string(&pending).unwrap(), proof().to_string());
    assert_eq!(
        fs::read_to_string(&permanent).unwrap(),
        replacement.to_string()
    );
    fs::rename(&permanent, root.path().join("preserved")).unwrap();
    assert!(store.snapshot().unwrap().items[0].stopped);
    assert!(!pending.exists());
}

#[test]
fn failed_ack_retries_without_overwriting_a_later_handoff() {
    let root = tempfile::tempdir().unwrap();
    let pending = root.path().join(format!("{OP}.pending"));
    let received = root.path().join(format!("{OP}.received"));
    let permanent = root.path().join(format!("stopped/{OP}.json"));
    let store = AttentionStore::new(root.path(), None).unwrap();
    store.upsert(card()).unwrap();
    fs::create_dir(root.path().join("stopped")).unwrap();
    fs::set_permissions(
        root.path().join("stopped"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    deliver(&pending, &proof());
    // Publication in stopped/ succeeds, but renaming the handoff cannot.
    fs::set_permissions(root.path(), fs::Permissions::from_mode(0o500)).unwrap();
    let snapshot = store.snapshot().unwrap();
    assert!(!snapshot.items[0].stopped);
    assert_eq!(fs::read_to_string(&permanent).unwrap(), proof().to_string());
    assert_eq!(fs::read_to_string(&pending).unwrap(), proof().to_string());
    fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).unwrap();
    // Interrupt acknowledgement after Capture took ownership of the old name.
    fs::rename(&pending, &received).unwrap();
    let mut later = proof();
    later["agent"] = "other".into();
    deliver(&pending, &later);
    let reopened = AttentionStore::new(root.path(), None).unwrap();
    assert!(!reopened.snapshot().unwrap().items[0].stopped);
    assert!(!received.exists());
    assert_eq!(fs::read_to_string(&pending).unwrap(), later.to_string());
    assert_eq!(fs::read_to_string(&permanent).unwrap(), proof().to_string());
}

#[test]
fn untrusted_or_misaddressed_handoffs_cannot_establish_a_stop() {
    let root = tempfile::tempdir().unwrap();
    let store = AttentionStore::new(root.path(), None).unwrap();
    store.upsert(card()).unwrap();
    let pending = root.path().join(format!("{OP}.pending"));
    let permanent = root.path().join(format!("stopped/{OP}.json"));
    let unknown = || {
        assert!(!store.snapshot().unwrap().items[0].stopped);
        assert!(pending.symlink_metadata().is_ok());
        assert!(!permanent.exists());
    };
    for (pointer, value) in [
        (
            "/key/source_operation_id",
            json!("bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"),
        ),
        ("/key/subject_id", json!("")),
        ("/key/kind", json!("session_failed")),
        ("/key/subject_kind", json!("run")),
        ("/agent", json!("bad\nname")),
        ("/working_dir", json!("relative")),
        ("/working_dir", json!("/project/../other")),
        ("/version", json!(2)),
    ] {
        let mut bad = proof();
        *bad.pointer_mut(pointer).unwrap() = value;
        deliver(&pending, &bad);
        unknown();
    }
    let mut extra = proof();
    extra["extra"] = true.into();
    deliver(&pending, &extra);
    unknown();
    deliver(&pending, &proof());
    fs::set_permissions(&pending, fs::Permissions::from_mode(0o644)).unwrap();
    unknown();
    fs::set_permissions(&pending, fs::Permissions::from_mode(0o600)).unwrap();
    let other = root.path().join("other");
    fs::hard_link(&pending, &other).unwrap();
    unknown();
    fs::remove_file(&pending).unwrap();
    std::os::unix::fs::symlink(&other, &pending).unwrap();
    unknown();
    fs::remove_file(&pending).unwrap();
    fs::rename(&other, &pending).unwrap();
    std::os::unix::fs::symlink(root.path(), root.path().join("stopped")).unwrap();
    unknown();
    assert!(!root.path().join(format!("{OP}.json")).exists());
}

fn dismiss(root: &Path) -> louiselm_capture::AttentionSnapshot {
    let store = AttentionStore::new(root, None).unwrap();
    store.upsert(card()).unwrap();
    deliver(&root.join(format!("{OP}.pending")), &proof());
    let before = store.snapshot().unwrap();
    store.clear_stopped(before.generation, &[key()]).unwrap()
}

#[test]
fn same_key_conflict_after_last_check_survives_restart() {
    for suffix in ["pending", "received"] {
        let root = tempfile::tempdir().unwrap();
        let cleared = dismiss(root.path());
        let delayed = root.path().join(format!("{OP}.{suffix}"));
        let mut changed = proof();
        changed["working_dir"] = "/changed".into();
        deliver(&delayed, &changed);
        let store = AttentionStore::new(root.path(), None).unwrap();
        assert_eq!(store.upsert(card()).unwrap(), cleared);
        assert_eq!(fs::read_to_string(&delayed).unwrap(), changed.to_string());
        assert!(!root.path().join(format!("stopped/{OP}.json")).exists());
    }
}

#[test]
fn delayed_handoff_after_dismissal_never_republishes_proof() {
    for suffix in ["pending", "received"] {
        let root = tempfile::tempdir().unwrap();
        let open = || AttentionStore::new(root.path(), None).unwrap();
        let permanent = root.path().join(format!("stopped/{OP}.json"));
        let cleared = dismiss(root.path());
        assert!(!permanent.exists());
        let delayed = root.path().join(format!("{OP}.{suffix}"));
        deliver(&delayed, &proof());
        let store = open();
        assert_eq!(store.upsert(card()).unwrap(), cleared);
        assert!(!delayed.exists());
        assert!(!permanent.exists(), "republished after {suffix}");
    }
}

fn interrupted_cleanup(root: &Path) -> louiselm_capture::AttentionSnapshot {
    let store = AttentionStore::new(root, None).unwrap();
    store.upsert(card()).unwrap();
    deliver(&root.join(format!("{OP}.pending")), &proof());
    let before = store.snapshot().unwrap();
    let stopped = root.join("stopped");
    fs::set_permissions(&stopped, fs::Permissions::from_mode(0o500)).unwrap();
    let cleared = store.clear_stopped(before.generation, &[key()]).unwrap();
    assert_eq!(cleared.items, []);
    assert_eq!(cleared.generation, before.generation + 1);
    assert_eq!(
        fs::read_to_string(stopped.join(format!("{OP}.json"))).unwrap(),
        proof().to_string()
    );
    fs::set_permissions(&stopped, fs::Permissions::from_mode(0o700)).unwrap();
    cleared
}

#[test]
fn recovery_preserves_replacements_and_finishes_only_the_original() {
    let root = tempfile::tempdir().unwrap();
    let cleared = interrupted_cleanup(root.path());
    let permanent = root.path().join(format!("stopped/{OP}.json"));
    let original = root.path().join("original");
    fs::rename(&permanent, &original).unwrap();
    let reopen = || {
        assert_eq!(
            AttentionStore::new(root.path(), None)
                .unwrap()
                .snapshot()
                .unwrap(),
            cleared
        );
    };
    let mut changed = proof();
    changed["working_dir"] = "/other".into();
    deliver(&permanent, &changed);
    let replacement = fs::File::open(&permanent).unwrap();
    reopen();
    assert_eq!(
        fs::metadata(&permanent).unwrap().ino(),
        replacement.metadata().unwrap().ino()
    );
    assert_eq!(fs::read_to_string(&permanent).unwrap(), changed.to_string());
    // Simulate #8229 replacing the name between validation and the atomic claim,
    // followed by interruption before Capture can recheck the claimed file.
    let retiring = permanent.with_extension("retiring");
    fs::rename(&permanent, &retiring).unwrap();
    reopen();
    assert_eq!(
        fs::metadata(&permanent).unwrap().ino(),
        replacement.metadata().unwrap().ino()
    );
    fs::rename(&permanent, root.path().join("replacement")).unwrap();
    fs::rename(&original, &retiring).unwrap();
    reopen();
    assert!(!retiring.exists());
    assert!(!permanent.exists());
    assert_eq!(replacement.metadata().unwrap().nlink(), 1);
}

#[test]
fn conflicting_handoffs_block_cleanup_until_resolved() {
    let root = tempfile::tempdir().unwrap();
    let cleared = interrupted_cleanup(root.path());
    let received = root.path().join(format!("{OP}.received"));
    let pending = root.path().join(format!("{OP}.pending"));
    let permanent = root.path().join(format!("stopped/{OP}.json"));
    deliver(&received, &proof());
    let mut conflict = proof();
    conflict["agent"] = "other".into();
    deliver(&pending, &conflict);
    let open = || AttentionStore::new(root.path(), None).unwrap();
    assert_eq!(open().snapshot().unwrap(), cleared);
    for path in [&permanent, &received] {
        assert_eq!(fs::read_to_string(path).unwrap(), proof().to_string());
    }
    assert_eq!(fs::read_to_string(&pending).unwrap(), conflict.to_string());
    fs::rename(&pending, root.path().join("conflict")).unwrap();
    deliver(&pending, &proof());
    let store = open();
    assert!(!received.exists() && !pending.exists() && !permanent.exists());
    assert_eq!(store.upsert(card()).unwrap(), cleared);
}

#[test]
fn same_operation_elsewhere_does_not_confirm_a_dismissal() {
    let root = tempfile::tempdir().unwrap();
    let open = || AttentionStore::new(root.path(), None).unwrap();
    let pending = root.path().join(format!("{OP}.pending"));
    let permanent = root.path().join(format!("stopped/{OP}.json"));
    let cleared = dismiss(root.path());
    let mut other = proof();
    other["key"]["subject_id"] = "other".into();
    deliver(&pending, &other);
    let reopened = open();
    assert_eq!(reopened.upsert(card()).unwrap(), cleared);
    assert_eq!(fs::read_to_string(&permanent).unwrap(), other.to_string());
    let mut fresh = card();
    fresh.subject_id = "other".into();
    reopened.upsert(fresh).unwrap();
    let current = open().snapshot().unwrap();
    assert_eq!(current.items.len(), 1);
    assert!(current.items[0].stopped);
}

#[test]
fn a_prior_decision_without_file_identity_never_authorizes_removal() {
    let root = tempfile::tempdir().unwrap();
    let cleared = interrupted_cleanup(root.path());
    let path = root.path().join("attention.json");
    let mut state: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    state
        .as_object_mut()
        .unwrap()
        .remove("retiring_stops")
        .unwrap();
    deliver(&path, &state);
    let permanent = root.path().join(format!("stopped/{OP}.json"));
    let pending = root.path().join(format!("{OP}.pending"));
    deliver(&pending, &proof());
    let store = AttentionStore::new(root.path(), None).unwrap();
    assert_eq!(store.upsert(card()).unwrap(), cleared);
    assert!(!pending.exists());
    assert_eq!(fs::read_to_string(&permanent).unwrap(), proof().to_string());

    // Earlier key-only dismissals suppress replay but cannot verify a late handoff.
    state
        .as_object_mut()
        .unwrap()
        .remove("dismissed_proofs")
        .unwrap();
    deliver(&path, &state);
    deliver(&pending, &proof());
    assert_eq!(store.upsert(card()).unwrap(), cleared);
    assert_eq!(fs::read_to_string(&pending).unwrap(), proof().to_string());
    assert_eq!(fs::read_to_string(&permanent).unwrap(), proof().to_string());
}

#[test]
fn conflicting_pending_cannot_bypass_an_unfinished_dismissed_receipt() {
    let root = tempfile::tempdir().unwrap();
    let open = || AttentionStore::new(root.path(), None).unwrap();
    let pending = root.path().join(format!("{OP}.pending"));
    let received = root.path().join(format!("{OP}.received"));
    let permanent = root.path().join(format!("stopped/{OP}.json"));
    let cleared = dismiss(root.path());
    deliver(&received, &proof());
    let mut other = proof();
    other["key"]["subject_id"] = "other".into();
    deliver(&pending, &other);
    assert_eq!(open().snapshot().unwrap(), cleared);
    assert_eq!(fs::read_to_string(&received).unwrap(), proof().to_string());
    assert_eq!(fs::read_to_string(&pending).unwrap(), other.to_string());
    assert!(!permanent.exists());
}
