//! Offline editor handoff to the durable Attention store.
#![allow(
    clippy::unwrap_used,
    reason = "Fixture setup and behavioral assertions"
)]

use louiselm_capture::{AttentionDraft, AttentionKey, AttentionStore};
use serde_json::json;
use std::{
    fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::Path,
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
