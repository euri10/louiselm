//! Real-process coverage for offline phone revocation.
#![cfg(target_os = "linux")]
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Test fixtures abort on setup failure and assert failures directly."
)]

use std::{
    fs::{self, OpenOptions},
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::net::{UnixListener, UnixStream},
    path::PathBuf,
    process::{Child, Command, Output, Stdio},
    thread,
    time::{Duration, Instant},
};

use fs2::FileExt;
use louiselm_capture::{ActionEvidenceKind, DeviceCredential, PairingRegistry, TlsIdentity};
use rustix::fs::{FlockOperation, fcntl_lock};

#[path = "support/phone_evidence.rs"]
#[allow(
    dead_code,
    reason = "this integration uses only the bound archive fixture"
)]
mod phone_evidence;

#[path = "support/socket_fixture.rs"]
mod socket_fixture;

struct OwnedChild(Child);

impl Drop for OwnedChild {
    fn drop(&mut self) {
        if self.0.try_wait().ok().flatten().is_none() {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
}

#[test]
fn offline_receiver_lock_child() {
    let Ok(tls) = std::env::var("LOUISELM_TEST_OFFLINE_RECEIVER_TLS") else {
        return;
    };
    let pairing = std::io::stdin();
    fcntl_lock(&pairing, FlockOperation::NonBlockingLockExclusive).unwrap();
    let registrar = OpenOptions::new()
        .read(true)
        .write(true)
        .open(std::path::Path::new(&tls).join("phone-admission-registrar.lock"))
        .unwrap();
    fcntl_lock(&registrar, FlockOperation::NonBlockingLockExclusive).unwrap();
    let mut peer =
        UnixStream::connect(std::path::Path::new(&tls).join("receiver-ready.sock")).unwrap();
    peer.write_all(b"R").unwrap();
    let mut finish = [0];
    peer.read_exact(&mut finish).unwrap();
}

fn assert_cutoff_unavailable(output: &Output) {
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(output.stdout.as_slice(), b"");
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        "louiselm-capture: phone revocation unconfirmed: admission cutoff is unavailable. Run louiselm-capture status to check the pairing"
    );
}

#[test]
fn offline_forget_without_a_receiver_identity_is_unconfirmed() {
    let root = socket_fixture::root().unwrap();
    let state = root.path().join("state");
    let pairing = state.join("louiselm/capture/pairing");
    let registry = PairingRegistry::open(&pairing).unwrap();
    let offer = registry
        .issue("https://192.0.2.1:7391", &"a".repeat(64), 1_000, 5_000)
        .unwrap();
    let phone = registry.consume(&offer.token, "phone", 2_000).unwrap();
    drop(registry);

    let output = Command::new(env!("CARGO_BIN_EXE_louiselm-capture"))
        .env("LOUISELM_CAPTURE_DATA_DIR", root.path().join("data"))
        .env("LOUISELM_CAPTURE_STATE_DIR", &state)
        .env("LOUISELM_CAPTURE_CONFIG_DIR", &state)
        .args(["revoke-device", &phone.device_id])
        .output()
        .unwrap();
    assert_cutoff_unavailable(&output);
    assert_eq!(
        PairingRegistry::open(pairing)
            .unwrap()
            .authenticate_device(&phone.credential)
            .unwrap(),
        Some(phone.device_id)
    );
}

#[test]
fn unanswered_live_administration_is_bounded_and_unconfirmed() {
    let root = socket_fixture::root().unwrap();
    let state = root.path().join("state");
    let workflow = state.join("louiselm/workflow");
    fs::create_dir_all(&workflow).unwrap();
    fs::write(workflow.join("operator-capability"), "a".repeat(64)).unwrap();
    let listener = UnixListener::bind(workflow.join("phone-control-admin.sock")).unwrap();
    listener.set_nonblocking(true).unwrap();
    let mut revoke = Command::new(env!("CARGO_BIN_EXE_louiselm-capture"))
        .env("LOUISELM_CAPTURE_DATA_DIR", root.path().join("data"))
        .env("LOUISELM_CAPTURE_STATE_DIR", &state)
        .env("LOUISELM_CAPTURE_CONFIG_DIR", &state)
        .args(["revoke-device", "22222222-2222-4222-8222-222222222222"])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    let peer = loop {
        match listener.accept() {
            Ok((peer, _)) => break peer,
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                if Instant::now() >= deadline {
                    revoke.kill().unwrap();
                    revoke.wait().unwrap();
                    panic!("administration was not contacted");
                }
                thread::sleep(Duration::from_millis(10));
            }
            Err(error) => panic!("administration accept failed: {error}"),
        }
    };
    peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let mut request = String::new();
    BufReader::new(&peer).read_line(&mut request).unwrap();
    assert!(request.contains("forget"));
    let deadline = Instant::now() + Duration::from_secs(10);
    let exited = loop {
        if revoke.try_wait().unwrap().is_some() {
            break true;
        }
        if Instant::now() >= deadline {
            revoke.kill().unwrap();
            break false;
        }
        thread::sleep(Duration::from_millis(10));
    };
    let output = revoke.wait_with_output().unwrap();
    assert!(exited, "unanswered administration hung");
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("unconfirmed"));
    drop(peer);
}

struct OfflinePhone {
    root: tempfile::TempDir,
    pairing: PathBuf,
    cutoff: PathBuf,
    phone: DeviceCredential,
}

impl OfflinePhone {
    fn capture_only() -> Self {
        let root = socket_fixture::root().unwrap();
        let capture = root.path().join("state/louiselm/capture");
        let tls = capture.join("tls");
        let pairing = capture.join("pairing");
        let identity = TlsIdentity::load_or_create(&tls).unwrap();
        let receiver = identity.public_key_sha256();
        let registry = PairingRegistry::open(&pairing).unwrap();
        let offer = registry
            .issue("https://192.0.2.1:7391", receiver, 1_000, 5_000)
            .unwrap();
        let phone = registry.consume(&offer.token, "phone", 2_000).unwrap();
        Self {
            root,
            pairing,
            cutoff: tls.join("phone-admission-cutoff.json"),
            phone,
        }
    }

    fn new() -> Self {
        let fixture = Self::capture_only();
        let capture = fixture.root.path().join("state/louiselm/capture");
        let tls = capture.join("tls");
        let identity = TlsIdentity::load_or_create(&tls).unwrap();
        let receiver = identity.public_key_sha256();
        phone_evidence::initialize(
            &capture.join("phone-control/action-evidence"),
            &tls.join("phone-action-evidence.json"),
            receiver,
            ActionEvidenceKind::Archive,
        );
        phone_evidence::initialize_barrier(&tls, receiver);
        phone_evidence::bind_barrier_to_archive(&tls);
        fixture
    }

    fn revoke(&self) -> Output {
        let state = self.root.path().join("state");
        let mut revoke = Command::new(env!("CARGO_BIN_EXE_louiselm-capture"))
            .env("LOUISELM_CAPTURE_DATA_DIR", self.root.path().join("data"))
            .env("LOUISELM_CAPTURE_STATE_DIR", &state)
            .env("LOUISELM_CAPTURE_CONFIG_DIR", &state)
            .args(["revoke-device", &self.phone.device_id])
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        while revoke.try_wait().unwrap().is_none() {
            if Instant::now() >= deadline {
                revoke.kill().unwrap();
                revoke.wait().unwrap();
                panic!("offline revoke did not finish within its bound");
            }
            thread::sleep(Duration::from_millis(10));
        }
        revoke.wait_with_output().unwrap()
    }

    fn authenticated_device(&self) -> Option<String> {
        PairingRegistry::open(&self.pairing)
            .unwrap()
            .authenticate_device(&self.phone.credential)
            .unwrap()
    }

    fn assert_revoke_succeeds(&self) {
        let output = self.revoke();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(
            String::from_utf8_lossy(&output.stdout).trim(),
            self.phone.device_id
        );
        assert_eq!(self.authenticated_device(), None);
    }

    fn cutoff_entries(&self) -> Vec<serde_json::Value> {
        fs::read_to_string(&self.cutoff)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }
}

#[test]
fn offline_capture_only_revoke_confirms_the_device_once() {
    let fixture = OfflinePhone::capture_only();
    fixture.assert_revoke_succeeds();
    let repeat = fixture.revoke();
    assert_eq!(repeat.status.code(), Some(1));
    assert_eq!(repeat.stdout.as_slice(), b"");
    assert!(String::from_utf8_lossy(&repeat.stderr).contains("device is unknown"));
}

#[test]
fn offline_revoke_requires_cutoff_for_each_sign_of_phone_control() {
    for path in [
        "phone-control/grants.json",
        "tls/phone-action-evidence.json",
        "tls/phone-admission-barrier.json",
        "phone-send-unavailable",
    ] {
        let fixture = OfflinePhone::capture_only();
        let file = fixture.pairing.parent().unwrap().join(path);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, b"{}").unwrap();
        assert_cutoff_unavailable(&fixture.revoke());
        assert_eq!(
            fixture.authenticated_device().as_ref(),
            Some(&fixture.phone.device_id)
        );
    }
}

#[test]
fn offline_revoke_respects_personal_send_initialization() {
    for phase in ["starting", "ready"] {
        let fixture = OfflinePhone::capture_only();
        let path = fixture.pairing.join("pairing.json");
        let mut state: serde_json::Value =
            serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        let tls = TlsIdentity::load_or_create(fixture.cutoff.parent().unwrap()).unwrap();
        state["personal_send"] = serde_json::json!({
            "phase":phase, "receiver":tls.public_key_sha256(), "generation":"ab".repeat(16)
        });
        fs::write(path, serde_json::to_vec(&state).unwrap()).unwrap();
        assert_cutoff_unavailable(&fixture.revoke());
        assert_eq!(
            fixture.authenticated_device().as_ref(),
            Some(&fixture.phone.device_id)
        );
    }
}

#[test]
#[ignore = "requires a disposable network namespace"]
fn offline_forget_without_a_provable_cutoff_is_unconfirmed() {
    let fixture = OfflinePhone::new();
    let saved = fixture.cutoff.with_extension("saved");
    fs::rename(&fixture.cutoff, &saved).unwrap();
    assert_cutoff_unavailable(&fixture.revoke());
    assert!(!fixture.cutoff.try_exists().unwrap());
    assert_eq!(
        fixture.authenticated_device().as_ref(),
        Some(&fixture.phone.device_id)
    );

    // Restore the exact inode bound to the receiver.
    fs::rename(saved, &fixture.cutoff).unwrap();
    fixture.assert_revoke_succeeds();
}

#[test]
#[ignore = "requires a disposable network namespace"]
fn offline_forget_refuses_a_live_lock_within_a_bound() {
    let fixture = OfflinePhone::new();
    let held = OpenOptions::new()
        .read(true)
        .write(true)
        .open(fixture.pairing.join("pairing.lock"))
        .unwrap();
    fcntl_lock(&held, FlockOperation::NonBlockingLockExclusive).unwrap();
    let output = fixture.revoke();
    fcntl_lock(&held, FlockOperation::NonBlockingUnlock).unwrap();
    assert_cutoff_unavailable(&output);

    // The CLI reports the same error for missing TLS or a missing barrier.
    // Only the operation inside the cutoff leaves this device's Forget pending.
    let pending = fixture.cutoff_entries();
    assert_eq!(pending.len(), 2);
    let intent = &pending[1]["body"];
    assert_eq!(intent["type"], "pending");
    assert_eq!(intent["kind"], "forget");
    assert_eq!(intent["device_id"], fixture.phone.device_id);
    let intent_id = intent["intent_id"].as_str().unwrap();
    assert_eq!(
        fixture.authenticated_device().as_ref(),
        Some(&fixture.phone.device_id)
    );

    fixture.assert_revoke_succeeds();
    let completed = fixture.cutoff_entries();
    assert_eq!(completed.len(), 3);
    assert_eq!(completed[..2], pending);
    assert_eq!(completed[2]["body"]["type"], "complete");
    assert_eq!(completed[2]["body"]["intent_id"], intent_id);
}

#[test]
#[ignore = "requires a disposable network namespace"]
fn offline_forget_succeeds_after_lock_owner_death_with_a_duplicate_open() {
    let fixture = OfflinePhone::new();
    // Death releases the process-owned record lock. The duplicate keeps
    // flock alive, so a regression to flock would still block the CLI.
    let duplicate = OpenOptions::new()
        .read(true)
        .write(true)
        .open(fixture.pairing.join("pairing.lock"))
        .unwrap();
    let mut holder = OwnedChild(
        Command::new("python3")
            .args([
                "-c",
                "import fcntl, signal\nfcntl.flock(0, fcntl.LOCK_EX)\nfcntl.lockf(0, fcntl.LOCK_EX)\nsignal.alarm(30)\nprint('locked', flush=True)\nsignal.pause()",
            ])
            .stdin(Stdio::from(duplicate.try_clone().unwrap()))
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut ready = String::new();
    BufReader::new(holder.0.stdout.take().unwrap())
        .read_line(&mut ready)
        .unwrap();
    assert_eq!(ready, "locked\n");
    holder.0.kill().unwrap();
    holder.0.wait().unwrap();

    fixture.assert_revoke_succeeds();
    FileExt::unlock(&duplicate).unwrap();
}

#[test]
#[ignore = "requires a disposable network namespace"]
#[allow(
    clippy::too_many_lines,
    reason = "one real-process acceptance scenario"
)]
fn offline_forget_succeeds_after_receiver_death_with_duplicate_and_paused_neovim() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("state");
    let capture = state.join("louiselm/capture");
    let tls = capture.join("tls");
    let pairing = capture.join("pairing");
    let identity = louiselm_capture::TlsIdentity::load_or_create(&tls).unwrap();
    let receiver = identity.public_key_sha256().to_owned();
    let registry = PairingRegistry::open(&pairing).unwrap();
    let offer = registry
        .issue("https://192.0.2.1:7391", &receiver, 1_000, 5_000)
        .unwrap();
    let phone = registry.consume(&offer.token, "phone", 2_000).unwrap();
    drop(registry);
    phone_evidence::initialize(
        &capture.join("phone-control/action-evidence"),
        &tls.join("phone-action-evidence.json"),
        &receiver,
        louiselm_capture::ActionEvidenceKind::Archive,
    );
    phone_evidence::initialize_barrier(&tls, &receiver);
    phone_evidence::bind_barrier_to_archive(&tls);

    let workflow = state.join("louiselm/workflow");
    fs::create_dir_all(&workflow).unwrap();
    let orphaned_admin = UnixListener::bind(workflow.join("phone-control-admin.sock")).unwrap();
    drop(orphaned_admin);

    let ready = UnixListener::bind(tls.join("receiver-ready.sock")).unwrap();
    let duplicate = OpenOptions::new()
        .read(true)
        .write(true)
        .open(pairing.join("pairing.lock"))
        .unwrap();
    let mut receiver_process = OwnedChild(
        Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "offline_receiver_lock_child", "--nocapture"])
            .env("LOUISELM_TEST_OFFLINE_RECEIVER_TLS", &tls)
            .stdin(Stdio::from(duplicate.try_clone().unwrap()))
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let (mut ready_peer, _) = ready.accept().unwrap();
    let mut byte = [0];
    ready_peer.read_exact(&mut byte).unwrap();
    assert_eq!(byte, *b"R");
    receiver_process.0.kill().unwrap();
    receiver_process.0.wait().unwrap();

    let mut neovim = OwnedChild(
        Command::new(std::env::var_os("LOUISELM_TEST_NVIM").expect("set LOUISELM_TEST_NVIM"))
            .args([
                "--headless",
                "--clean",
                "-u",
                "NONE",
                "-c",
                "lua vim.wait(30000)",
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    Command::new("kill")
        .args(["-STOP", &neovim.0.id().to_string()])
        .status()
        .unwrap();

    let mut revoke = Command::new(env!("CARGO_BIN_EXE_louiselm-capture"))
        .env("LOUISELM_CAPTURE_DATA_DIR", root.path().join("data"))
        .env("LOUISELM_CAPTURE_STATE_DIR", &state)
        .env("LOUISELM_CAPTURE_CONFIG_DIR", &state)
        .args(["revoke-device", &phone.device_id])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while revoke.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            revoke.kill().unwrap();
            panic!("offline revoke did not finish within its bound");
        }
        thread::sleep(Duration::from_millis(10));
    }
    let output = revoke.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        String::from_utf8_lossy(&output.stdout).trim(),
        phone.device_id
    );
    assert!(duplicate.metadata().is_ok());
    assert!(neovim.0.try_wait().unwrap().is_none());
    assert_eq!(
        PairingRegistry::open(pairing)
            .unwrap()
            .authenticate_device(&phone.credential)
            .unwrap(),
        None
    );
}
