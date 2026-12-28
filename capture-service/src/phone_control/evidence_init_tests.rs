//! Disposable first-store initialization and publication ordering.

use std::{
    fs::{self, File},
    io,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::PathBuf,
};

use tempfile::TempDir;

use super::{FirstStoreInput, StoreOwner, initialize_first_stores};
use crate::phone_control::{
    ActionEvidenceError, ActionEvidenceKind, ActionEvidenceStore,
    barrier::{
        Barrier,
        namespace_exclusion::{Registrar, Startup},
    },
};

struct Fixture {
    root: TempDir,
    parent: PathBuf,
    capture: PathBuf,
    parent_fd: File,
    capture_fd: File,
    private: File,
    stage: File,
    registrar: Registrar,
    startup: Startup,
    receiver: String,
    generation: String,
    owner: StoreOwner,
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let parent = root.path().join("louiselm");
        let capture = parent.join("capture");
        let stage_path = root.path().join("private-staging");
        fs::create_dir_all(&capture).unwrap();
        let identity = crate::TlsIdentity::load_or_create(capture.join("tls")).unwrap();
        fs::create_dir(&stage_path).unwrap();
        fs::set_permissions(&stage_path, fs::Permissions::from_mode(0o700)).unwrap();
        let parent_fd = File::open(&parent).unwrap();
        let capture_fd = File::open(&capture).unwrap();
        let private = File::open(root.path()).unwrap();
        let stage = File::open(stage_path).unwrap();
        let startup = Startup::for_fixture(root.path()).unwrap();
        let registrar = startup.registrar().unwrap();
        let metadata = parent_fd.metadata().unwrap();
        let owner = StoreOwner {
            uid: if metadata.uid() == 0 {
                1000
            } else {
                metadata.uid()
            },
            gid: if metadata.gid() == 0 {
                1000
            } else {
                metadata.gid()
            },
        };
        Self {
            root,
            parent,
            capture,
            parent_fd,
            capture_fd,
            private,
            stage,
            registrar,
            startup,
            receiver: identity.public_key_sha256().to_owned(),
            generation: "09".repeat(16),
            owner,
        }
    }

    fn input(&self) -> FirstStoreInput<'_> {
        FirstStoreInput {
            parent: &self.parent_fd,
            capture: &self.capture_fd,
            private_state: &self.private,
            parent_stage: &self.stage,
            capture_stage: &self.stage,
            receiver: &self.receiver,
            generation: &self.generation,
            owner: self.owner,
            _startup: &self.startup,
            _registrar: &self.registrar,
        }
    }

    fn tls(&self) -> PathBuf {
        self.capture.join("tls")
    }

    fn assert_no_phone_records(&self) {
        let names: Vec<_> = fs::read_dir(self.tls())
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .filter(|name| name.starts_with("phone-"))
            .collect();
        assert_eq!(names, Vec::<String>::new());
    }
}

fn assert_owned_artifacts(fixture: &Fixture) {
    for (path, mode) in [
        (fixture.parent.join("workflow"), 0o700),
        (fixture.parent.join("workflow/phone-action-owner"), 0o700),
        (
            fixture.parent.join("workflow/phone-action-owner.lock"),
            0o600,
        ),
        (
            fixture
                .parent
                .join("workflow/phone-action-owner/actions.json"),
            0o600,
        ),
        (
            fixture.parent.join("workflow/phone-action-owner/seal.json"),
            0o600,
        ),
        (fixture.capture.join("phone-control"), 0o700),
        (fixture.capture.join("phone-control/action-evidence"), 0o700),
        (
            fixture.capture.join("phone-control/action-evidence.lock"),
            0o600,
        ),
        (
            fixture
                .capture
                .join("phone-control/action-evidence/actions.json"),
            0o600,
        ),
        (
            fixture
                .capture
                .join("phone-control/action-evidence/seal.json"),
            0o600,
        ),
        (fixture.tls(), 0o700),
        (fixture.tls().join("phone-action-owner.json"), 0o600),
        (fixture.tls().join("phone-action-owner.json.lock"), 0o600),
        (fixture.tls().join("phone-action-evidence.json"), 0o600),
        (fixture.tls().join("phone-action-evidence.json.lock"), 0o600),
        (fixture.tls().join("phone-admission-barrier.json"), 0o600),
        (fixture.tls().join("phone-admission-barrier.lock"), 0o600),
        (fixture.tls().join("phone-admission-registrar.lock"), 0o600),
        (fixture.tls().join("phone-admission-cutoff.json"), 0o600),
    ] {
        let metadata = fs::metadata(path).unwrap();
        assert_eq!(
            (metadata.uid(), metadata.gid(), metadata.mode() & 0o7777),
            (fixture.owner.uid, fixture.owner.gid, mode)
        );
    }
}

fn assert_reopened_store_bindings(fixture: &Fixture) {
    let owner = ActionEvidenceStore::open_bound(
        fixture.parent.join("workflow/phone-action-owner"),
        fixture.tls().join("phone-action-owner.json"),
        &fixture.receiver,
        ActionEvidenceKind::Owner,
    )
    .unwrap();
    let archive = ActionEvidenceStore::open_bound(
        fixture.capture.join("phone-control/action-evidence"),
        fixture.tls().join("phone-action-evidence.json"),
        &fixture.receiver,
        ActionEvidenceKind::Archive,
    )
    .unwrap();
    assert_eq!(owner.bound_generation(), Some(fixture.generation.as_str()));
    assert_eq!(
        archive.bound_generation(),
        Some(fixture.generation.as_str())
    );
    assert!(owner.bound_barrier().is_some());
    assert_eq!(owner.bound_barrier(), archive.bound_barrier());
}

#[test]
fn both_production_stores_exist_before_commit_and_reopen_after_it() {
    let fixture = Fixture::new();
    let input = fixture.input();
    let binding = std::cell::RefCell::new(None);
    let mut committed = false;
    initialize_first_stores(
        &input,
        |receipt| {
            assert!(!fixture.parent.join("workflow/phone-action-owner").exists());
            assert!(
                !fixture
                    .capture
                    .join("phone-control/action-evidence")
                    .exists()
            );
            *binding.borrow_mut() = Some(receipt.barrier.clone());
            Ok(())
        },
        || {
            assert!(
                fixture
                    .parent
                    .join("workflow/phone-action-owner/actions.json")
                    .exists()
            );
            assert!(
                fixture
                    .capture
                    .join("phone-control/action-evidence/actions.json")
                    .exists()
            );
            assert!(fixture.tls().join("phone-action-owner.json").exists());
            assert!(fixture.tls().join("phone-action-evidence.json").exists());
            let barrier =
                Barrier::existing(&fixture.tls(), &fixture.receiver, binding.take().unwrap())?;
            assert!(matches!(
                barrier.with_generation(&fixture.generation, || ()),
                Err(error) if error.kind() == io::ErrorKind::WouldBlock
            ));
            committed = true;
            Ok(())
        },
    )
    .unwrap();
    assert!(committed);
    assert_owned_artifacts(&fixture);
    assert_reopened_store_bindings(&fixture);
    assert!(matches!(
        initialize_first_stores(&input, |_| Ok(()), || Ok(())),
        Err(ActionEvidenceError::Unavailable)
    ));
}

#[test]
fn a_different_or_missing_receiver_key_refuses_before_any_record() {
    let mut fixture = Fixture::new();
    // A well-formed key, so only the comparison can refuse it.
    let other = Fixture::new();
    let receiver = std::mem::replace(&mut fixture.receiver, other.receiver.clone());
    assert!(matches!(
        initialize_first_stores(
            &fixture.input(),
            |_| panic!("barrier must not be created"),
            || panic!("store commit must not run")
        ),
        Err(ActionEvidenceError::Unavailable)
    ));
    fixture.assert_no_phone_records();
    fixture.receiver = receiver;
    fs::rename(fixture.tls(), fixture.capture.join("retained-tls")).unwrap();
    assert!(matches!(
        initialize_first_stores(
            &fixture.input(),
            |_| panic!("barrier must not be created"),
            || panic!("store commit must not run")
        ),
        Err(ActionEvidenceError::Unavailable)
    ));
    assert!(!fixture.tls().exists());
    assert!(!fixture.parent.join("workflow").exists());
}

#[test]
fn a_replaced_key_or_directory_during_setup_never_commits() {
    let replace_tls = |fixture: &Fixture| {
        fs::rename(fixture.tls(), fixture.capture.join("retained-tls")).unwrap();
        crate::TlsIdentity::load_or_create(fixture.tls()).unwrap();
    };
    let replace_key = |fixture: &Fixture| {
        fs::remove_file(fixture.tls().join("receiver-key.pem")).unwrap();
        fs::remove_file(fixture.tls().join("receiver-cert.pem")).unwrap();
        crate::TlsIdentity::load_or_create(fixture.tls()).unwrap();
    };
    let replace_capture = |fixture: &Fixture| {
        fs::rename(&fixture.capture, fixture.parent.join("moved-capture")).unwrap();
        fs::create_dir(&fixture.capture).unwrap();
    };
    for replace in [
        &replace_tls as &dyn Fn(&Fixture),
        &replace_key,
        &replace_capture,
    ] {
        let fixture = Fixture::new();
        let mut reached = false;
        assert!(matches!(
            initialize_first_stores(
                &fixture.input(),
                |_| {
                    replace(&fixture);
                    reached = true;
                    Ok(())
                },
                || panic!("store commit must not run")
            ),
            Err(ActionEvidenceError::Unavailable)
        ));
        assert!(reached);
    }
}

#[test]
fn failed_private_barrier_commit_never_creates_store_records() {
    let fixture = Fixture::new();
    let input = fixture.input();
    let mut reached = false;
    assert!(matches!(
        initialize_first_stores(
            &input,
            |_| {
                reached = true;
                Err(io::Error::other("injected protected storage failure"))
            },
            || panic!("store commit must not run")
        ),
        Err(ActionEvidenceError::Unavailable)
    ));
    assert!(reached);
    assert!(!fixture.parent.join("workflow/phone-action-owner").exists());
    assert!(
        !fixture
            .capture
            .join("phone-control/action-evidence")
            .exists()
    );
    assert!(matches!(
        initialize_first_stores(&input, |_| Ok(()), || Ok(())),
        Err(ActionEvidenceError::Unavailable)
    ));
}

#[test]
fn failed_store_commit_refuses_fresh_retry() {
    let fixture = Fixture::new();
    let input = fixture.input();
    let mut reached = false;
    assert!(matches!(
        initialize_first_stores(
            &input,
            |_| Ok(()),
            || {
                reached = true;
                Err(io::Error::other("injected protected commit failure"))
            }
        ),
        Err(ActionEvidenceError::Unavailable)
    ));
    assert!(reached);
    assert!(
        fixture
            .parent
            .join("workflow/phone-action-owner/actions.json")
            .exists()
    );
    assert!(
        fixture
            .capture
            .join("phone-control/action-evidence/actions.json")
            .exists()
    );
    assert!(matches!(
        initialize_first_stores(&input, |_| Ok(()), || Ok(())),
        Err(ActionEvidenceError::Unavailable)
    ));
}

#[test]
fn an_existing_owner_journal_is_never_replaced_or_chowned() {
    let fixture = Fixture::new();
    let journal = fixture.parent.join("workflow/phone-action-owner");
    fs::create_dir_all(&journal).unwrap();
    fs::write(journal.join("actions.json"), b"retained evidence").unwrap();
    let before = fs::metadata(&journal).unwrap();
    assert!(matches!(
        initialize_first_stores(&fixture.input(), |_| Ok(()), || Ok(())),
        Err(ActionEvidenceError::Unavailable)
    ));
    let after = fs::metadata(&journal).unwrap();
    assert_eq!(
        (before.uid(), before.gid(), before.ino()),
        (after.uid(), after.gid(), after.ino())
    );
    assert_eq!(
        fs::read(journal.join("actions.json")).unwrap(),
        b"retained evidence"
    );
    fixture.assert_no_phone_records();
}

#[test]
fn a_racing_destination_is_never_replaced_or_chowned() {
    let fixture = Fixture::new();
    let journal = fixture.parent.join("workflow/phone-action-owner");
    let mut before = None;
    assert!(matches!(
        initialize_first_stores(
            &fixture.input(),
            |_| {
                fs::create_dir(&journal)?;
                fs::set_permissions(&journal, fs::Permissions::from_mode(0o751))?;
                fs::write(journal.join("actions.json"), b"do not replace")?;
                let metadata = fs::metadata(&journal)?;
                before = Some((
                    metadata.uid(),
                    metadata.gid(),
                    metadata.ino(),
                    metadata.mode(),
                ));
                Ok(())
            },
            || panic!("store commit must not run")
        ),
        Err(ActionEvidenceError::Unavailable)
    ));
    let after = fs::metadata(&journal).unwrap();
    assert_eq!(
        before,
        Some((after.uid(), after.gid(), after.ino(), after.mode()))
    );
    assert_eq!(
        fs::read(journal.join("actions.json")).unwrap(),
        b"do not replace"
    );
}

#[test]
fn a_public_staging_directory_refuses_before_any_artifact_is_created() {
    let fixture = Fixture::new();
    fs::set_permissions(
        fixture.root.path().join("private-staging"),
        fs::Permissions::from_mode(0o755),
    )
    .unwrap();
    assert!(matches!(
        initialize_first_stores(&fixture.input(), |_| Ok(()), || Ok(())),
        Err(ActionEvidenceError::Unavailable)
    ));
    fixture.assert_no_phone_records();
    assert!(!fixture.parent.join("workflow").exists());
}
