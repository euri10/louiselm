//! Public Chrome virtual-authenticator fixture, captured 2026-09-07 in isolated
//! Playwright session passkey-fixture, codex/01a07753-51de-7733-bfeb-8a3f26fa907e.
//! No maintainer credential. Synthetic assertions use its disposable private key;
//! they test verifier semantics, not an observed Android event order.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Public test fixtures and assertions."
)]

mod support;

use louiselm_skills::sshsig::SkPolicy;
use louiselm_skills::trust::{
    Role, TrustStore,
    paper::PaperPhrase,
    passkey::{PendingAuthentication, PendingRegistration},
    recovery::{
        self, RecoveryAuthorization, RecoveryChange, RecoveryConfirmation, ReplacementKey,
        ReplacementProof,
    },
};
use openssl::{hash::MessageDigest, pkey::PKey, sign::Signer};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};
use std::process::Command;
use support::{Fixture, SshKey};
use webauthn_rs::prelude::{Base64UrlSafeData, PublicKeyCredential, RegisterPublicKeyCredential};

const CREDENTIAL_ID: &str = "hoiqR0MK1DUJTtd2xBHlXfc4wfM5_TZsnieCSbxIt0Y";
const ATTESTATION: &str = "o2NmbXRkbm9uZWdhdHRTdG10oGhhdXRoRGF0YVikSZYN5YgOjGh0NBcPZHZgW4_krrmihjLHmVzzuoMdl2NdAAAAAQECAwQFBgcIAQIDBAUGBwgAIIaIqkdDCtQ1CU7XdsQR5V33OMHzOf02bJ4ngkm8SLdGpQECAyYgASFYILcsYYG9SVzlzOsF8pwv6wzq79e_v1QPZmN0WI-CTBUnIlggjnfeVMLi3XpUvrTEKHOUQ7SF43bylxnH3Htjzp2mjhw";
// PUBLIC disposable virtual authenticator key, never use outside these fixtures.
const PRIVATE_KEY: &str = "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgtwtOuiZnq9p713fxEm7r\nD4z+6QtyswqIbksMKa4CNJmhRANCAAS3LGGBvUlc5czrBfKcL+sM6u/Xv79UD2Zj\ndFiPgkwVJ4533lTC4t16VL60xChzlEO0heN28pcZx9x7Y86dpo4c\n-----END PRIVATE KEY-----\n";

fn trust(fixture: &Fixture) -> (TrustStore, SshKey) {
    let primary = SshKey::generate(fixture, "primary");
    let recovery = SshKey::generate(fixture, "recovery");
    (
        TrustStore::bootstrap(
            &fixture.store(),
            "test/passkey",
            &primary.public_key(),
            &recovery.public_key(),
            SkPolicy::none(),
            1,
        )
        .unwrap(),
        primary,
    )
}

fn encoded(bytes: Vec<u8>) -> Value {
    serde_json::to_value(Base64UrlSafeData::from(bytes)).unwrap()
}

fn registration(challenge: &Value, origin: &str) -> RegisterPublicKeyCredential {
    serde_json::from_value(json!({
        "id": CREDENTIAL_ID, "rawId": CREDENTIAL_ID, "type":"public-key",
        "response": {"attestationObject":ATTESTATION,
            "clientDataJSON": encoded(serde_json::to_vec(&json!({"type":"webauthn.create", "challenge":challenge, "origin":origin, "crossOrigin":false})).unwrap()),
            "transports":["internal"]}, "extensions":{}
    })).unwrap()
}

#[test]
fn initial_setup_publishes_both_methods_only_after_exact_key_possession() {
    use louiselm_skills::trust::onboarding::{PendingSetup, SETUP_NAMESPACE};
    let fixture = Fixture::new();
    let primary = SshKey::generate(&fixture, "setup-primary");
    let release = SshKey::generate(&fixture, "setup-release");
    let paper = PaperPhrase::generate().unwrap();
    for fault in ["missing", "role", "namespace", "paper", "hardware", "none"] {
        let setup = PendingSetup::new(
            "test/setup",
            &primary.public_key(),
            &release.public_key(),
            if fault == "hardware" {
                SkPolicy::require_presence_and_verification()
            } else {
                SkPolicy::none()
            },
            1,
        )
        .unwrap();
        let (mut pending, options) = PendingRegistration::start(setup.trust(), 45081).unwrap();
        let registered = pending
            .finish(
                setup.trust(),
                &registration(
                    &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
                    "http://localhost:45081",
                ),
            )
            .unwrap();
        let bytes = setup.plan(&paper, &registered).unwrap();
        let mut proofs = vec![
            ReplacementProof {
                role: Role::Primary,
                signature: primary.sign(SETUP_NAMESPACE, &bytes),
            },
            ReplacementProof {
                role: Role::Release,
                signature: release.sign(SETUP_NAMESPACE, &bytes),
            },
        ];
        let wrong = PaperPhrase::generate().unwrap();
        match fault {
            "missing" => {
                proofs.pop();
            }
            "role" => proofs[1].role = Role::Primary,
            "namespace" => {
                proofs[1].signature = release.sign(recovery::POSSESSION_NAMESPACE, &bytes);
            }
            _ => (),
        }
        let result = setup.apply(
            &fixture.store(),
            if fault == "paper" { &wrong } else { &paper },
            &registered,
            &proofs,
        );
        if fault == "none" {
            let trust = result.unwrap();
            assert_eq!(trust.paper_verifier, Some(paper.verifier("test/setup")));
            assert!(trust.passkey.is_some());
            assert_eq!(trust.keys.len(), 2);
            assert_eq!(TrustStore::load(&fixture.store()).unwrap(), Some(trust));
        } else {
            assert!(result.is_err(), "{fault}");
            assert!(TrustStore::load(&fixture.store()).unwrap().is_none());
        }
    }
}

#[test]
fn setup_nonce_binds_registration_and_never_overwrites_existing_state() {
    use louiselm_skills::trust::onboarding::{PendingSetup, SETUP_NAMESPACE};
    let fixture = Fixture::new();
    let primary = SshKey::generate(&fixture, "setup-primary");
    let release = SshKey::generate(&fixture, "setup-release");
    let setup = || {
        PendingSetup::new(
            "test/setup",
            &primary.public_key(),
            &release.public_key(),
            SkPolicy::none(),
            1,
        )
        .unwrap()
    };
    let first = setup();
    let second = setup();
    assert_ne!(first.trust().digest(), second.trust().digest());
    let (mut pending, options) = PendingRegistration::start(first.trust(), 45081).unwrap();
    let registered = pending
        .finish(
            first.trust(),
            &registration(
                &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
                "http://localhost:45081",
            ),
        )
        .unwrap();
    let paper = PaperPhrase::generate().unwrap();
    assert!(second.plan(&paper, &registered).is_err());
    let bytes = first.plan(&paper, &registered).unwrap();
    let proofs = [
        ReplacementProof {
            role: Role::Primary,
            signature: primary.sign(SETUP_NAMESPACE, &bytes),
        },
        ReplacementProof {
            role: Role::Release,
            signature: release.sign(SETUP_NAMESPACE, &bytes),
        },
    ];
    let original = TrustStore::bootstrap(
        &fixture.store(),
        "test/existing",
        &primary.public_key(),
        &release.public_key(),
        SkPolicy::none(),
        1,
    )
    .unwrap();
    assert!(
        first
            .apply(&fixture.store(), &paper, &registered, &proofs)
            .is_err()
    );
    assert_eq!(TrustStore::load(&fixture.store()).unwrap(), Some(original));
}

#[test]
fn real_verifier_accepts_backed_up_registration_and_consumes_each_attempt() {
    let fixture = Fixture::new();
    let (trust, _) = trust(&fixture);
    let (mut pending, options) = PendingRegistration::start(&trust, 45081).unwrap();
    let options = serde_json::to_value(options).unwrap();
    assert_eq!(
        options["publicKey"]["authenticatorSelection"]["userVerification"],
        "required"
    );
    let response = registration(&options["publicKey"]["challenge"], "http://localhost:45081");
    let registered = pending.finish(&trust, &response).unwrap();
    assert_ne!(registered.credential().fingerprint().unwrap(), "");
    assert!(pending.finish(&trust, &response).is_err());
    assert_eq!(TrustStore::load(&fixture.store()).unwrap(), Some(trust));
}

#[test]
fn registration_refuses_wrong_origin_challenge_and_stale_snapshot() {
    let fixture = Fixture::new();
    let (trust, _) = trust(&fixture);
    for origin in [
        "http://localhost:45082",
        "https://attacker.example",
        "http://127.0.0.1:45081",
    ] {
        let (mut pending, options) = PendingRegistration::start(&trust, 45081).unwrap();
        let options = serde_json::to_value(options).unwrap();
        assert!(
            pending
                .finish(
                    &trust,
                    &registration(&options["publicKey"]["challenge"], origin)
                )
                .is_err()
        );
        assert!(
            pending
                .finish(
                    &trust,
                    &registration(&options["publicKey"]["challenge"], "http://localhost:45081")
                )
                .is_err()
        );
    }
    let (mut pending, _) = PendingRegistration::start(&trust, 45081).unwrap();
    assert!(
        pending
            .finish(
                &trust,
                &registration(&encoded(vec![1; 32]), "http://localhost:45081")
            )
            .is_err()
    );
    let (mut pending, options) = PendingRegistration::start(&trust, 45081).unwrap();
    let mut changed = trust.clone();
    changed.sequence += 1;
    assert!(
        pending
            .finish(
                &changed,
                &registration(
                    &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
                    "http://localhost:45081"
                )
            )
            .is_err()
    );
    assert_eq!(TrustStore::load(&fixture.store()).unwrap(), Some(trust));
}

#[test]
fn registration_refuses_missing_uv_and_wrong_rp_hash() {
    let fixture = Fixture::new();
    let (trust, _) = trust(&fixture);
    for fault in ["uv", "rp"] {
        let (mut pending, options) = PendingRegistration::start(&trust, 45081).unwrap();
        let mut response = registration(
            &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
            "http://localhost:45081",
        );
        let mut bytes = response.response.attestation_object.as_ref().to_vec();
        let hash = Sha256::digest(b"localhost");
        // Locate the observed authData in this fixed fmt=none fixture, not a
        // production CBOR parser. Keep length/framing and alter one security bit.
        let start = bytes
            .windows(32)
            .position(|window| window == hash.as_slice())
            .unwrap();
        if fault == "uv" {
            bytes[start + 32] &= !4;
        } else {
            bytes[start] ^= 1;
        }
        response.response.attestation_object = bytes.into();
        assert!(pending.finish(&trust, &response).is_err(), "{fault}");
    }
    assert_eq!(TrustStore::load(&fixture.store()).unwrap(), Some(trust));
}

#[test]
fn passkey_cli_refuses_uninstalled_authority_and_never_echoes_unknown_values() {
    let fixture = Fixture::new();
    for command in ["setup", "change", "reset"] {
        let mut process = Command::new(env!("CARGO_BIN_EXE_louiselm-skills"));
        process
            .args(["recovery", command, "--store"])
            .arg(fixture.path("must-not-create"));
        if command == "setup" {
            process.args(["--primary", "unused-primary", "--release", "unused-release"]);
        } else if command == "change" {
            process.args(["--via", "passkey", "--paper", "replace"]);
        }
        let output = process.output().unwrap();
        assert_eq!(output.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&output.stderr).contains("trusted installed tool"));
        assert!(!fixture.path("must-not-create").exists());
    }
    let output = Command::new(env!("CARGO_BIN_EXE_louiselm-skills"))
        .args(["recovery", "change", "--phrase", "private-fixture-input"])
        .output()
        .unwrap();
    assert!(!String::from_utf8_lossy(&output.stderr).contains("private-fixture-input"));
    assert!(!String::from_utf8_lossy(&output.stdout).contains("private-fixture-input"));
}

fn enrolled(fixture: &Fixture) -> (TrustStore, Value, PaperPhrase) {
    let (trust, primary) = trust(fixture);
    let paper = PaperPhrase::generate().unwrap();
    let change = RecoveryChange::new(&trust, vec![], Some(&paper)).unwrap();
    let trust = recovery::apply(
        &fixture.store(),
        &change,
        RecoveryAuthorization::SigningKey {
            role: Role::Primary,
            signature: &primary.sign(recovery::RECOVERY_NAMESPACE, &change.canonical_bytes()),
        },
        &[],
        RecoveryConfirmation {
            paper: Some(&paper),
            registration: None,
        },
        2,
    )
    .unwrap();
    let (mut pending, options) = PendingRegistration::start(&trust, 45081).unwrap();
    let options = serde_json::to_value(options).unwrap();
    let registered = pending
        .finish(
            &trust,
            &registration(&options["publicKey"]["challenge"], "http://localhost:45081"),
        )
        .unwrap();
    let change = RecoveryChange::enroll_passkey(&trust, &registered).unwrap();
    let signature = primary.sign(recovery::RECOVERY_NAMESPACE, &change.canonical_bytes());
    assert!(
        recovery::apply(
            &fixture.store(),
            &change,
            RecoveryAuthorization::SigningKey {
                role: Role::Primary,
                signature: &signature
            },
            &[],
            RecoveryConfirmation::default(),
            3
        )
        .is_err(),
        "registration possession cannot be omitted"
    );
    let enrolled = recovery::apply(
        &fixture.store(),
        &change,
        RecoveryAuthorization::SigningKey {
            role: Role::Primary,
            signature: &signature,
        },
        &[],
        RecoveryConfirmation {
            paper: None,
            registration: Some(&registered),
        },
        3,
    )
    .unwrap();
    assert_eq!(enrolled.paper_verifier, trust.paper_verifier);
    (enrolled, options["publicKey"]["user"]["id"].clone(), paper)
}

fn assertion(challenge: &Value, user: &Value, fault: &str, counter: u32) -> PublicKeyCredential {
    let mut auth_data = Sha256::digest(b"localhost").to_vec();
    auth_data.push(if fault == "uv" { 0x19 } else { 0x1d }); // UP, UV, BE and BS.
    auth_data.extend_from_slice(&counter.to_be_bytes());
    let client = serde_json::to_vec(&json!({"type":"webauthn.get", "challenge": if fault == "challenge" {encoded(vec![1;32])} else {challenge.clone()}, "origin":if fault == "origin" {"http://localhost:45082"} else {"http://localhost:45081"}, "crossOrigin":false})).unwrap();
    let mut payload = auth_data.clone();
    payload.extend_from_slice(&Sha256::digest(&client));
    let key = PKey::private_key_from_pem(PRIVATE_KEY.as_bytes()).unwrap();
    let mut signer = Signer::new(MessageDigest::sha256(), &key).unwrap();
    signer.update(&payload).unwrap();
    let mut signature = signer.sign_to_vec().unwrap();
    if fault == "signature" {
        signature[10] ^= 1;
    }
    serde_json::from_value(json!({"id":if fault=="credential" {"AQID"} else {CREDENTIAL_ID}, "rawId":if fault=="credential" {"AQID"} else {CREDENTIAL_ID}, "type":"public-key", "response":{"authenticatorData":encoded(auth_data), "clientDataJSON":encoded(client), "signature":encoded(signature), "userHandle":if fault=="user" {encoded(vec![0;16])} else {user.clone()}}, "extensions":{}})).unwrap()
}

#[test]
fn replacement_allows_same_authenticator_but_refuses_current_and_retired_credentials() {
    let fixture = Fixture::new();
    let (original, user, _) = enrolled(&fixture);
    for retired in [false, true] {
        let mut trust = original.clone();
        if retired {
            let old = trust.passkey.take().unwrap();
            trust.retired_passkeys.insert(old.fingerprint().unwrap());
        }
        let (mut pending, options) = PendingRegistration::start(&trust, 45081).unwrap();
        let options = serde_json::to_value(options).unwrap();
        // cl1p/C14: excluding the old ID forbids creation on its authenticator,
        // not just reuse of that ID (WebAuthn 6.3.2 step 3). No phone secrets.
        assert!(
            options["publicKey"]["excludeCredentials"].is_null()
                || options["publicKey"]["excludeCredentials"] == json!([])
        );
        assert_ne!(options["publicKey"]["user"]["id"], user);
        assert!(
            pending
                .finish(
                    &trust,
                    &registration(&options["publicKey"]["challenge"], "http://localhost:45081")
                )
                .is_err()
        );
    }
    assert_eq!(TrustStore::load(&fixture.store()).unwrap(), Some(original));
}

#[test]
fn either_old_method_can_replace_passkey_but_candidate_cannot_authorize_itself() {
    for via_paper in [true, false] {
        let fixture = Fixture::new();
        let (trust, user, old_paper) = enrolled(&fixture);
        let next_paper = PaperPhrase::generate().unwrap();
        let (mut registration_state, options) = PendingRegistration::start(&trust, 45081).unwrap();
        let mut response = registration(
            &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
            "http://localhost:45081",
        );
        // Synthetic second credential ID in the observed fmt=none fixture. Key
        // material is disposable; no claim about real Android ceremony ordering.
        let mut attestation = response.response.attestation_object.as_ref().to_vec();
        let id = response.raw_id.as_ref();
        let offset = attestation
            .windows(id.len())
            .position(|bytes| bytes == id)
            .unwrap();
        let mut next_id = id.to_vec();
        next_id[0] ^= 1;
        attestation[offset..offset + next_id.len()].copy_from_slice(&next_id);
        response.raw_id = next_id.clone().into();
        response.id = encoded(next_id).as_str().unwrap().to_owned();
        response.response.attestation_object = attestation.into();
        let registration = registration_state.finish(&trust, &response).unwrap();
        let mut change = RecoveryChange::enroll_passkey(&trust, &registration).unwrap();
        if via_paper {
            change.next_verifier = Some(next_paper.verifier(&trust.trust_domain));
        }
        let (mut pending, options) = PendingAuthentication::start(&trust, &change, 45081).unwrap();
        let mut self_approval = assertion(
            &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
            &user,
            "",
            2,
        );
        self_approval.raw_id = response.raw_id.clone();
        self_approval.id.clone_from(&response.id);
        assert!(pending.finish(&self_approval).is_err());
        let authorization = if via_paper {
            RecoveryAuthorization::Phrase(&old_paper)
        } else {
            let (mut pending, options) =
                PendingAuthentication::start(&trust, &change, 45081).unwrap();
            RecoveryAuthorization::Passkey(
                pending
                    .finish(&assertion(
                        &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
                        &user,
                        "",
                        2,
                    ))
                    .unwrap(),
            )
        };
        let updated = recovery::apply(
            &fixture.store(),
            &change,
            authorization,
            &[],
            RecoveryConfirmation {
                paper: via_paper.then_some(&next_paper),
                registration: Some(&registration),
            },
            4,
        )
        .unwrap();
        assert_eq!(updated.keys, trust.keys);
        assert_eq!(updated.passkey.as_ref(), Some(registration.credential()));
        assert!(
            updated
                .retired_passkeys
                .contains(&trust.passkey.as_ref().unwrap().fingerprint().unwrap())
        );
        assert_eq!(
            updated.paper_verifier,
            if via_paper {
                change.next_verifier
            } else {
                trust.paper_verifier
            }
        );
        let status = louiselm_skills::trust::status::read(&fixture.store()).unwrap();
        assert!(status.paper_enrolled && status.passkey_enrolled && status.passkey_backed_up);
        assert!(
            !status.recovery_ready,
            "complete development fixture remains untrusted"
        );
        let public = serde_json::to_string(&status).unwrap();
        assert!(!public.contains(&old_paper.expose_secret().to_string()));
        assert!(!public.contains(updated.paper_verifier.as_ref().unwrap()));
        assert!(!public.contains(&response.id));
    }
}

#[test]
fn passkey_alone_replaces_signing_key_and_preserves_paper() {
    let fixture = Fixture::new();
    let (trust, user, _) = enrolled(&fixture);
    let replacement = SshKey::generate(&fixture, "replacement");
    let change = RecoveryChange::new(
        &trust,
        vec![ReplacementKey {
            attestation: None,
            role: Role::Primary,
            public_key: replacement.public_key(),
        }],
        None,
    )
    .unwrap();
    let proofs = [ReplacementProof {
        role: Role::Primary,
        signature: replacement.sign(recovery::POSSESSION_NAMESPACE, &change.canonical_bytes()),
    }];
    for fault in [
        "uv",
        "origin",
        "challenge",
        "credential",
        "user",
        "signature",
    ] {
        let (mut pending, options) = PendingAuthentication::start(&trust, &change, 45081).unwrap();
        let options = serde_json::to_value(options).unwrap();
        assert!(
            pending
                .finish(&assertion(
                    &options["publicKey"]["challenge"],
                    &user,
                    fault,
                    2
                ))
                .is_err(),
            "{fault}"
        );
        assert!(
            pending
                .finish(&assertion(&options["publicKey"]["challenge"], &user, "", 2))
                .is_err(),
            "failed attempts are consumed"
        );
        assert_eq!(
            TrustStore::load(&fixture.store()).unwrap(),
            Some(trust.clone())
        );
    }
    let (mut pending, options) = PendingAuthentication::start(&trust, &change, 45081).unwrap();
    let response = assertion(
        &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
        &user,
        "",
        2,
    );
    let approval = pending.finish(&response).unwrap();
    assert!(pending.finish(&response).is_err());
    let recovered = recovery::apply(
        &fixture.store(),
        &change,
        RecoveryAuthorization::Passkey(approval),
        &proofs,
        RecoveryConfirmation::default(),
        4,
    )
    .unwrap();
    assert_eq!(recovered.paper_verifier, trust.paper_verifier);
    assert_eq!(
        recovered.admission_key().unwrap().public_key,
        replacement.public_key()
    );
    assert_ne!(
        recovered.passkey, trust.passkey,
        "counter metadata publishes atomically"
    );
    assert!(PendingAuthentication::start(&recovered, &change, 45081).is_err());
}

#[test]
fn approval_binds_exact_change_and_passkey_remains_reusable() {
    let fixture = Fixture::new();
    let (trust, user, _) = enrolled(&fixture);
    let next = PaperPhrase::generate().unwrap();
    let change = RecoveryChange::new(&trust, vec![], Some(&next)).unwrap();
    let (mut pending, options) = PendingAuthentication::start(&trust, &change, 45081).unwrap();
    let approval = pending
        .finish(&assertion(
            &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
            &user,
            "",
            2,
        ))
        .unwrap();
    let different = PaperPhrase::generate().unwrap();
    let altered = RecoveryChange::new(&trust, vec![], Some(&different)).unwrap();
    assert!(
        recovery::apply(
            &fixture.store(),
            &altered,
            RecoveryAuthorization::Passkey(approval),
            &[],
            RecoveryConfirmation {
                paper: Some(&different),
                registration: None
            },
            4
        )
        .is_err()
    );
    assert_eq!(
        TrustStore::load(&fixture.store()).unwrap(),
        Some(trust.clone())
    );
    let mut current = trust;
    for counter in 2..=3 {
        let next = PaperPhrase::generate().unwrap();
        let change = RecoveryChange::new(&current, vec![], Some(&next)).unwrap();
        let (mut pending, options) =
            PendingAuthentication::start(&current, &change, 45081).unwrap();
        let approval = pending
            .finish(&assertion(
                &serde_json::to_value(options).unwrap()["publicKey"]["challenge"],
                &user,
                "",
                counter,
            ))
            .unwrap();
        let updated = recovery::apply(
            &fixture.store(),
            &change,
            RecoveryAuthorization::Passkey(approval),
            &[],
            RecoveryConfirmation {
                paper: Some(&next),
                registration: None,
            },
            u64::from(counter) + 2,
        )
        .unwrap();
        assert_eq!(updated.keys, current.keys);
        assert_eq!(updated.paper_verifier, change.next_verifier);
        assert!(
            updated
                .retired_paper_verifiers
                .contains(current.paper_verifier.as_ref().unwrap())
        );
        assert_eq!(
            updated.passkey.as_ref().unwrap().fingerprint().unwrap(),
            current.passkey.as_ref().unwrap().fingerprint().unwrap()
        );
        current = updated;
    }
    assert_eq!(TrustStore::load(&fixture.store()).unwrap(), Some(current));
}
