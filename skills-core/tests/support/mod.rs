//! Shared fixtures for the integration tests.
//!
//! Each test binary compiles this module separately, so helpers used by only
//! some of them are not dead code from the suite's point of view.
#![allow(dead_code)]

use std::{
    fs,
    path::{Path, PathBuf},
};

use louiselm_skills::{Package, Policy, PublishOutcome, Store, StoreError};
use tempfile::TempDir;

/// Prepares an ordinary-key replacement through the public recovery API.
pub fn key_change(
    trust: &louiselm_skills::trust::TrustStore,
    role: louiselm_skills::trust::Role,
    public_key: &str,
) -> louiselm_skills::trust::recovery::RecoveryChange {
    use louiselm_skills::trust::recovery::{RecoveryChange, ReplacementKey};
    RecoveryChange::new(
        trust,
        vec![ReplacementKey {
            attestation: None,
            role,
            public_key: public_key.to_owned(),
        }],
        None,
    )
    .expect("key replacement plan")
}

/// Applies a single-key fixture change, authorized by the current release role.
pub fn apply_key_change(
    store: &Store,
    change: &louiselm_skills::trust::recovery::RecoveryChange,
    signature: &str,
    replacement: &SshKey,
    at_ms: u64,
) -> Result<louiselm_skills::trust::TrustStore, louiselm_skills::trust::recovery::RecoveryError> {
    use louiselm_skills::trust::{
        Role,
        recovery::{
            self, POSSESSION_NAMESPACE, RecoveryAuthorization, RecoveryConfirmation,
            ReplacementProof,
        },
    };
    recovery::apply(
        store,
        change,
        RecoveryAuthorization::SigningKey {
            role: Role::Release,
            signature,
        },
        &[ReplacementProof {
            role: change.replacements[0].role,
            signature: replacement.sign(POSSESSION_NAMESPACE, &change.canonical_bytes()),
        }],
        RecoveryConfirmation::default(),
        at_ms,
    )
}

/// A temporary working directory holding candidates and one store.
pub struct Fixture {
    directory: TempDir,
}

impl Fixture {
    /// Creates an empty fixture with an initialized store.
    pub fn new() -> Self {
        let directory = TempDir::new().expect("temporary directory is creatable");
        fs::create_dir_all(directory.path().join("store")).expect("store root is creatable");
        Self { directory }
    }

    /// Returns a path inside the fixture, without creating it.
    pub fn path(&self, relative: &str) -> PathBuf {
        self.directory.path().join(relative)
    }

    /// Creates and returns a candidate directory.
    pub fn candidate(&self, relative: &str) -> PathBuf {
        let path = self.path(relative);
        fs::create_dir_all(&path).expect("candidate directory is creatable");
        path
    }

    /// Returns the store root.
    pub fn store_root(&self) -> PathBuf {
        self.path("store")
    }

    /// Opens the fixture's store.
    pub fn store(&self) -> Store {
        Store::open(&self.store_root()).expect("store opens")
    }

    /// Captures a candidate under the embedded policy.
    pub fn capture(&self, source: &Path) -> Result<(Package, PublishOutcome), StoreError> {
        self.capture_with(source, &Policy::embedded())
    }

    /// Captures a candidate under a caller-supplied policy.
    pub fn capture_with(
        &self,
        source: &Path,
        policy: &Policy,
    ) -> Result<(Package, PublishOutcome), StoreError> {
        self.store().capture(source, policy, 1_756_800_000_000)
    }

    /// Returns a bare git repository standing in for the protected remote.
    ///
    /// A local bare repo exercises the real git witness path — fetch, commit,
    /// push, read-back — without a network or a server.
    pub fn witness_remote(&self) -> PathBuf {
        let path = self.path("witness-remote.git");
        if !path.exists() {
            let status = std::process::Command::new("git")
                .args(["init", "--bare", "-q"])
                .arg(&path)
                .status()
                .expect("git is installed; witnessing depends on it");
            assert!(status.success(), "git failed to create the witness remote");
        }
        path
    }

    /// Asserts no package and no staging leftovers exist.
    pub fn assert_store_is_empty(&self) {
        let store = self.store();
        assert!(
            store.list().expect("store lists").is_empty(),
            "a refused capture must publish nothing",
        );
        let staging = self.store_root().join("staging");
        let leftovers = fs::read_dir(&staging)
            .expect("staging directory exists")
            .count();
        assert_eq!(leftovers, 0, "a refused capture must leave no staging tree");
    }
}

/// Writes `content` to `path`, creating parent directories.
pub fn write_file(path: &Path, content: &str) {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).expect("parent directory is creatable");
    }
    fs::write(path, content).expect("file is writable");
}

/// Returns the embedded policy with `replacements` applied to its bytes.
pub fn policy_with(replacements: &[(&str, &str)]) -> Policy {
    let mut text =
        String::from_utf8(Policy::embedded_bytes().to_vec()).expect("policy bytes are UTF-8");
    for (from, to) in replacements {
        assert!(text.contains(from), "policy does not contain '{from}'");
        text = text.replace(from, to);
    }
    Policy::from_bytes(text.as_bytes()).expect("edited policy is valid")
}

/// Builds the profile Dossier a fixture reviewer approves before Admission.
pub fn reviewed_profile(
    store: &Store,
    profile: &louiselm_skills::Digest,
    base: Option<&louiselm_skills::Digest>,
) -> louiselm_skills::Digest {
    use louiselm_skills::{
        ReviewDepth,
        dossier::{Dossier, DossierRequest},
    };
    let mut request = DossierRequest::new(profile).with_review_depth(ReviewDepth::Read);
    if let Some(base) = base {
        request = request.against(base);
    }
    let mut dossier = Dossier::build(store, &Policy::embedded(), &request).unwrap();
    dossier.base_generation = louiselm_skills::admission::current(store)
        .unwrap()
        .map(|r| r.generation);
    dossier.portable_digest()
}

/// A software SSH key generated for a test, used to make real signatures.
///
/// Hardware-backed keys cannot be produced in an automated test, so the
/// cryptographic path is exercised with software keys and the FIDO assertion
/// path with crafted blobs. Neither substitutes for the manual ceremony.
pub struct SshKey {
    path: PathBuf,
}

impl SshKey {
    /// Generates an ed25519 key pair inside the fixture.
    pub fn generate(fixture: &Fixture, name: &str) -> Self {
        let path = fixture.path(&format!("keys/{name}"));
        fs::create_dir_all(path.parent().expect("keys directory has a parent"))
            .expect("keys directory is creatable");
        let status = std::process::Command::new("ssh-keygen")
            .args(["-t", "ed25519", "-N", "", "-C", name, "-q", "-f"])
            .arg(&path)
            .status()
            .expect("ssh-keygen is installed; the trust ceremony depends on it");
        assert!(status.success(), "ssh-keygen failed to generate a key");
        Self { path }
    }

    /// Returns the public key in `authorized_keys` form.
    pub fn public_key(&self) -> String {
        let text = fs::read_to_string(self.path.with_extension("pub"))
            .expect("the generated public key is readable");
        text.split_whitespace()
            .take(2)
            .collect::<Vec<_>>()
            .join(" ")
    }

    /// Returns the private key path, for signers that take one.
    pub fn private_key_path(&self) -> &Path {
        &self.path
    }

    /// Signs `payload` under `namespace`, returning the armored signature.
    ///
    /// Each call uses a fresh message file: `ssh-keygen` prompts before
    /// overwriting an existing `.sig`, which turns a reused path into a test
    /// run that hangs waiting for an answer nobody is there to give.
    pub fn sign(&self, namespace: &str, payload: &[u8]) -> String {
        let serial = SIGN_COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let message = self.path.with_extension(format!("message-{serial}"));
        let _ = fs::remove_file(format!("{}.sig", message.display()));
        fs::write(&message, payload).expect("the message is writable");
        let status = std::process::Command::new("ssh-keygen")
            .args(["-Y", "sign", "-q", "-n", namespace, "-f"])
            .arg(&self.path)
            .arg(&message)
            .status()
            .expect("ssh-keygen is installed");
        assert!(status.success(), "ssh-keygen failed to sign");
        fs::read_to_string(format!("{}.sig", message.display())).expect("the signature is readable")
    }
}

static SIGN_COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

const SK_ALGORITHM: &str = "sk-ssh-ed25519@openssh.com";

fn ssh_string(bytes: &[u8]) -> Vec<u8> {
    let mut encoded = u32::try_from(bytes.len())
        .expect("SSH fixture string fits its wire length")
        .to_be_bytes()
        .to_vec();
    encoded.extend_from_slice(bytes);
    encoded
}

fn base64_encode(bytes: &[u8]) -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut encoded = String::new();
    for chunk in bytes.chunks(3) {
        let mut buffer = [0_u8; 3];
        buffer[..chunk.len()].copy_from_slice(chunk);
        let value = u32::from_be_bytes([0, buffer[0], buffer[1], buffer[2]]);
        let indices = [
            (value >> 18) & 0x3f,
            (value >> 12) & 0x3f,
            (value >> 6) & 0x3f,
            value & 0x3f,
        ];
        for (position, index) in indices.iter().enumerate() {
            if position <= chunk.len() {
                encoded.push(ALPHABET[*index as usize] as char);
            } else {
                encoded.push('=');
            }
        }
    }
    encoded
}

fn crafted_sk_public_key_blob() -> Vec<u8> {
    let mut blob = ssh_string(SK_ALGORITHM.as_bytes());
    blob.extend(ssh_string(&[0x42_u8; 32]));
    blob.extend(ssh_string(b"ssh:"));
    blob
}

/// Returns the public key of the crafted hardware-style signature.
pub fn crafted_sk_public_key() -> String {
    format!(
        "{SK_ALGORITHM} {}",
        base64_encode(&crafted_sk_public_key_blob())
    )
}

/// Builds an sk-ed25519 signature blob carrying exactly `flags`.
///
/// The signature bytes are not real, which is the point: it must be refused
/// for its flags before anything tries to verify it.
pub fn crafted_sk_signature(namespace: &str, flags: u8) -> String {
    let mut inner = ssh_string(SK_ALGORITHM.as_bytes());
    inner.extend(ssh_string(&[0x11_u8; 64]));
    inner.push(flags);
    inner.extend(7_u32.to_be_bytes());

    let mut blob = b"SSHSIG".to_vec();
    blob.extend(1_u32.to_be_bytes());
    blob.extend(ssh_string(&crafted_sk_public_key_blob()));
    blob.extend(ssh_string(namespace.as_bytes()));
    blob.extend(ssh_string(b""));
    blob.extend(ssh_string(b"sha512"));
    blob.extend(ssh_string(&inner));

    let encoded = base64_encode(&blob);
    let mut armored = String::from("-----BEGIN SSH SIGNATURE-----\n");
    for line in encoded.as_bytes().chunks(70) {
        armored.push_str(std::str::from_utf8(line).expect("base64 is ASCII"));
        armored.push('\n');
    }
    armored.push_str("-----END SSH SIGNATURE-----\n");
    armored
}

/// Writes a registry describing one Agent, runtime, and envelope.
pub fn write_registry(registry_root: &Path, runtime_root: &Path) {
    write_runtime_registry(registry_root, runtime_root, "bin/agent");
    write_file(
        &registry_root.join("agents.json"),
        r#"{"schema":"louiselm.launch.registry/1","entries":[{"id":"demo","provider":"demo-provider","runtime_id":"demo-runtime","arguments":["--acp"],"environment":{"LOUISELM_SESSION":"1"}}]}"#,
    );
    write_file(
        &registry_root.join("envelopes.json"),
        r#"{"schema":"louiselm.launch.registry/1","entries":[{"id":"denied","network":"denied","description":"No network at all."}]}"#,
    );
}

/// Measures and registers the executable at its runtime-relative path.
pub fn write_runtime_registry(registry_root: &Path, runtime_root: &Path, executable: &str) {
    let adapter = runtime_root.join("lib/adapter.js");
    let digest = |path: &Path| {
        louiselm_skills::registry::measure_file(path)
            .expect("the file measures")
            .hex()
            .to_owned()
    };

    write_file(
        &registry_root.join("runtimes.json"),
        &format!(
            r#"{{"schema":"louiselm.launch.registry/1","entries":[{{"id":"demo-runtime","root":{root},"executable":{path},"executable_sha256":"{executable_digest}","adapters":[{{"path":"lib/adapter.js","sha256":"{adapter_digest}"}}],"version":"1.0.0","origin":"test fixture"}}]}}"#,
            root = serde_json::to_string(&runtime_root.display().to_string())
                .expect("a path serializes"),
            path = serde_json::to_string(executable).expect("a path serializes"),
            executable_digest = digest(&runtime_root.join(executable)),
            adapter_digest = digest(&adapter),
        ),
    );
}
