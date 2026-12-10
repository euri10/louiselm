//! Signed exact-turn Stop requests.
#![allow(
    clippy::expect_used,
    clippy::panic,
    clippy::unwrap_used,
    reason = "test fixtures"
)]

use aws_lc_rs::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair},
};
use louiselm_capture::{PhoneControlError, verify_phone_control_frame};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

fn unhex(text: &str) -> Vec<u8> {
    text.as_bytes()
        .as_chunks::<2>()
        .0
        .iter()
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect()
}
fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    bytes
        .iter()
        .flat_map(|byte| {
            [
                DIGITS[usize::from(byte >> 4)],
                DIGITS[usize::from(byte & 15)],
            ]
        })
        .map(char::from)
        .collect()
}
fn frame(action: u8, payload: &str) -> (Value, String) {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let mut proof = fixture["proof"].clone();
    let fields = proof.as_object_mut().unwrap();
    let signature = fields.remove("signature_der").unwrap();
    fields.insert("signature".into(), signature);
    fields.remove("signature_raw");
    fields.remove("transcript");
    let receiver = proof["receiver_identity"].as_str().unwrap().to_owned();
    let controller = "22".repeat(16);
    let subject = "33".repeat(16);
    let digest = hex(&Sha256::digest(unhex(payload)));
    let request = &fixture["request"];
    let mut transcript = b"louiselm-phone-control\0\x01\x02".to_vec();
    transcript.extend(unhex(request["grant_id"].as_str().unwrap()));
    transcript.extend(7_u64.to_be_bytes());
    transcript.extend(unhex(request["period_id"].as_str().unwrap()));
    transcript.extend(unhex(&receiver));
    transcript.extend(unhex(&controller));
    transcript.extend(unhex(&subject));
    transcript.push(action);
    transcript.extend(unhex(&digest));
    transcript.extend(unhex(request["operation_id"].as_str().unwrap()));
    transcript.extend(1_u64.to_be_bytes());
    transcript.push(u8::from(action != 11));
    let key = EcdsaKeyPair::from_pkcs8(
        &ECDSA_P256_SHA256_ASN1_SIGNING,
        &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
    )
    .unwrap();
    let signature = key.sign(&SystemRandom::new(), &transcript).unwrap();
    (
        json!({"v":1,"type":match action { 9 => "stop_turn", 10 => "stop_and_send", 11 => "dispatch_replacement", _ => unreachable!() },"controller_id":controller,
        "grant":{"grant_id":proof["grant_id"],"grant_revision":7,"enrolled_key":fixture["keys"]["enrolled"]["sec1"],"read_key":fixture["keys"]["read"]["sec1"],"projects":["/work"],"agents":["codex"],"groups":["operate_sessions"]},
        "period":{"period_id":request["period_id"],"challenge_id":proof["challenge_id"],"idle_expires_at_ms":2000,"absolute_expires_at_ms":3000},"proof":proof,
        "request":{"grant_id":request["grant_id"],"grant_revision":7,"period_id":request["period_id"],"receiver_identity":receiver,"controller_id":controller,"subject_id":subject,"action":action,"payload":payload,"payload_hash":digest,"operation_id":request["operation_id"],"expected_revision":1,"interaction":u8::from(action != 11),"signature":hex(signature.as_ref())}}),
        receiver,
    )
}

#[test]
fn stop_is_signed_for_one_exact_turn_and_revision() {
    let (good, receiver) = frame(9, &format!("01{}", "44".repeat(16)));
    let verify =
        |value: &Value| verify_phone_control_frame(&serde_json::to_vec(value).unwrap(), &receiver);
    assert_eq!(verify(&good), Ok(()));
    let mut changed = good.clone();
    changed["request"]["payload"] = json!(format!("01{}", "55".repeat(16)));
    assert_eq!(verify(&changed), Err(PhoneControlError::Unauthenticated));
    for payload in [
        "01".to_owned(),
        format!("01{}", "00".repeat(16)),
        format!("02{}", "44".repeat(16)),
    ] {
        let mut malformed = good.clone();
        malformed["request"]["payload"] = json!(payload);
        assert_eq!(verify(&malformed), Err(PhoneControlError::Malformed));
    }
    let mut stale = good;
    stale["request"]["expected_revision"] = json!(2);
    assert_eq!(verify(&stale), Err(PhoneControlError::Unauthenticated));
}

#[test]
fn replacement_steps_are_signed_for_the_target_and_reserved_entry() {
    for (action, payload) in [
        (
            10,
            format!("01{}{}", "44".repeat(16), hex(b"reviewed replacement")),
        ),
        (
            11,
            format!(
                "01{}{}{}",
                "44".repeat(16),
                "55".repeat(16),
                "66".repeat(16)
            ),
        ),
    ] {
        let (good, receiver) = frame(action, &payload);
        let verify = |value: &Value| {
            verify_phone_control_frame(&serde_json::to_vec(value).unwrap(), &receiver)
        };
        assert_eq!(verify(&good), Ok(()));
        let mut changed = good.clone();
        let original = changed["request"]["payload"].as_str().unwrap().to_owned();
        changed["request"]["payload"] =
            json!(format!("{}{}", &original[..original.len() - 2], "77"));
        assert_eq!(verify(&changed), Err(PhoneControlError::Unauthenticated));
        let mut malformed = good;
        malformed["request"]["payload"] = json!(format!("01{}", "00".repeat(16)));
        assert_eq!(verify(&malformed), Err(PhoneControlError::Malformed));
    }
}
