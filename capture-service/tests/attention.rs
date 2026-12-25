//! Behavioral coverage for attention.
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "Test fixtures abort on setup failure and assert failures directly."
)]

mod support;

use std::{fs, time::Duration};

use louiselm_capture::{
    AttentionCode, AttentionDraft, AttentionKey, AttentionKind, AttentionSnapshot, AttentionSocket,
    AttentionSocketMessage, AttentionStore, AttentionSubjectKind,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    net::UnixStream,
};

const SESSION_ID: &str = "codex/session-1";
const RUN_ID: &str = "11111111-2222-4333-8444-555555555555";
const OPERATION_ID: &str = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";

#[test]
fn stopped_turns_require_exact_exit_records_and_leave_other_conditions_unknown() {
    use std::os::unix::fs::PermissionsExt;
    let temporary = tempfile::tempdir().unwrap();
    let store = AttentionStore::new(temporary.path(), None).unwrap();
    let stopped = draft();
    let mut live = draft();
    live.subject_id = "other-live-session".into();
    live.source_operation_id = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb".into();
    let mut permission = draft();
    permission.kind = AttentionKind::PermissionRequired;
    permission.source_operation_id = "cccccccc-cccc-4ccc-8ccc-cccccccccccc".into();
    store.upsert(stopped.clone()).unwrap();
    store.upsert(live.clone()).unwrap();
    let before = store.upsert(permission).unwrap();

    let records = temporary.path().join("stopped");
    fs::create_dir(&records).unwrap();
    fs::set_permissions(&records, fs::Permissions::from_mode(0o700)).unwrap();
    let record = |item: &AttentionDraft, subject: &str| {
        serde_json::json!({"version":1,"key":{
            "subject_kind":"session","subject_id":subject,"kind":"turn_ready",
            "source_operation_id":item.source_operation_id
        },"agent":"codex","working_dir":"/project"})
    };
    fs::write(
        records.join(format!("{}.json", stopped.source_operation_id)),
        record(&stopped, &stopped.subject_id).to_string(),
    )
    .unwrap();
    fs::write(
        records.join(format!("{}.json", live.source_operation_id)),
        record(&live, "different-session").to_string(),
    )
    .unwrap();
    for item in [&stopped, &live] {
        fs::set_permissions(
            records.join(format!("{}.json", item.source_operation_id)),
            fs::Permissions::from_mode(0o600),
        )
        .unwrap();
    }
    let snapshot = store.snapshot().unwrap();
    assert!(snapshot.generation > before.generation);
    let values = serde_json::to_value(snapshot).unwrap();
    let items = values["items"].as_array().unwrap();
    let stopped = items
        .iter()
        .find(|item| item["kind"] == "turn_ready" && item["subject_id"] == SESSION_ID)
        .unwrap();
    let live = items
        .iter()
        .find(|item| item["subject_id"] == "other-live-session")
        .unwrap();
    let permission = items
        .iter()
        .find(|item| item["kind"] == "permission_required")
        .unwrap();
    assert_eq!(stopped["stopped"], true);
    assert!(live.get("stopped").is_none());
    assert!(permission.get("stopped").is_none());
    assert!(stopped.get("working_dir").is_none());
    assert!(stopped.get("agent").is_none());

    let path = records.join(format!("{OPERATION_ID}.json"));
    let original = fs::read_to_string(&path).unwrap();
    let mut changed: serde_json::Value = serde_json::from_str(&original).unwrap();
    changed["key"]["subject_id"] = "different-session".into();
    fs::write(&path, changed.to_string()).unwrap();
    let invalid = store.snapshot().unwrap();
    assert!(invalid.generation > values["generation"].as_u64().unwrap());
    assert!(
        !invalid
            .items
            .iter()
            .find(|item| item.subject_id == SESSION_ID && item.kind == AttentionKind::TurnReady)
            .unwrap()
            .stopped
    );

    fs::write(&path, original).unwrap();
    let restored = store.snapshot().unwrap();
    assert!(
        restored
            .items
            .iter()
            .find(|item| item.subject_id == SESSION_ID && item.kind == AttentionKind::TurnReady)
            .unwrap()
            .stopped
    );
    fs::remove_file(path).unwrap();
    let without_proof = store.snapshot().unwrap();
    assert!(without_proof.generation > restored.generation);
    let item = without_proof
        .items
        .iter()
        .find(|item| item.subject_id == SESSION_ID && item.kind == AttentionKind::TurnReady)
        .unwrap();
    assert!(!item.stopped);
}

#[test]
fn session_names_survive_persistence_and_update_without_changing_identity() {
    let temporary = tempfile::tempdir().unwrap();
    let store = AttentionStore::new(temporary.path(), None).unwrap();
    let mut value = serde_json::to_value(draft()).unwrap();
    value["session_name"] = "Android inbox polish".into();
    let named: AttentionDraft = serde_json::from_value(value.clone()).unwrap();
    let first = store.upsert(named.clone()).unwrap();
    assert_eq!(
        serde_json::to_value(&first).unwrap()["items"][0]["session_name"],
        "Android inbox polish"
    );
    assert_eq!(store.upsert(named).unwrap().generation, first.generation);
    value["session_name"] = "session-24".into();
    let changed = store
        .upsert(serde_json::from_value(value).unwrap())
        .unwrap();
    assert!(changed.generation > first.generation);
    assert_eq!(changed.items.len(), 1);
    assert_eq!(changed.items[0].subject_id, SESSION_ID);
    let restarted = AttentionStore::new(temporary.path(), None).unwrap();
    assert_eq!(
        serde_json::to_value(restarted.snapshot().unwrap()).unwrap()["items"][0]["session_name"],
        "session-24"
    );
}

#[test]
fn session_name_is_optional_bounded_text_and_only_for_sessions() {
    let temporary = tempfile::tempdir().unwrap();
    let store = AttentionStore::new(temporary.path(), None).unwrap();
    assert!(store.upsert(draft()).is_ok());
    for name in [
        "",
        " ",
        "line\nbreak",
        "tab\tname",
        "bad\u{0085}name",
        "bad\u{2028}name",
        &"x".repeat(257),
    ] {
        let mut value = serde_json::to_value(draft()).unwrap();
        value["session_name"] = name.into();
        let parsed: AttentionDraft = serde_json::from_value(value).unwrap();
        let err = store.upsert(parsed).unwrap_err().to_string();
        assert!(err.contains("session_name"), "{err}");
    }
    let mut value = serde_json::to_value(draft()).unwrap();
    value["session_name"] = serde_json::json!(42);
    assert!(serde_json::from_value::<AttentionDraft>(value.clone()).is_err());
    value["session_name"] = "É".repeat(128).into();
    assert!(
        store
            .upsert(serde_json::from_value(value.clone()).unwrap())
            .is_ok()
    );
    value["subject_kind"] = "run".into();
    value["subject_id"] = RUN_ID.into();
    value["kind"] = "run_parked".into();
    let err = store
        .upsert(serde_json::from_value(value).unwrap())
        .unwrap_err()
        .to_string();
    assert!(err.contains("session_name"), "{err}");
}

#[test]
fn broker_projection_order_survives_clear_and_receiver_restart() {
    use louiselm_capture::{BrokerProjection, ProjectionChange};
    let temporary = tempfile::tempdir().unwrap();
    let store = AttentionStore::new(
        temporary.path(),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .unwrap();
    let item = draft();
    let created = BrokerProjection {
        sequence: 1,
        change: ProjectionChange::Upsert {
            attention: item.clone(),
        },
    };
    let first = store.project(&created).unwrap();
    assert!(first.applied);
    assert!(!store.project(&created).unwrap().applied);
    let mut conflicting = created.clone();
    if let ProjectionChange::Upsert { attention } = &mut conflicting.change {
        attention.created_at_ms += 1;
    }
    assert!(store.project(&conflicting).is_err());
    let cleared = BrokerProjection {
        sequence: 2,
        change: ProjectionChange::Clear {
            key: AttentionKey {
                subject_kind: item.subject_kind,
                subject_id: item.subject_id,
                kind: item.kind,
                source_operation_id: item.source_operation_id,
            },
        },
    };
    store.project(&cleared).unwrap();
    drop(store);
    let restarted = AttentionStore::new(
        temporary.path(),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .unwrap();
    assert!(!restarted.project(&created).unwrap().applied);
    assert_eq!(
        restarted.snapshot().unwrap().items,
        [] as [louiselm_capture::AttentionItem; 0]
    );
    let mut gap = created;
    gap.sequence = 4;
    assert!(restarted.project(&gap).is_err());
    assert_eq!(
        restarted.snapshot().unwrap().items,
        [] as [louiselm_capture::AttentionItem; 0]
    );
}

#[tokio::test]
async fn broker_projection_socket_authenticates_and_consumes_the_shared_wire_fixture() {
    use louiselm_capture::{BrokerAttentionConfig, BrokerAttentionSocket};
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    use support::lower_hex;
    let temporary = tempfile::tempdir().unwrap();
    let store = AttentionStore::new(
        temporary.path().join("attention"),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .unwrap();
    let socket_path = temporary.path().join("attention.sock");
    let capability_path = temporary.path().join("capability");
    fs::set_permissions(temporary.path(), fs::Permissions::from_mode(0o711)).unwrap();
    fs::write(&capability_path, "projection-test-capability").unwrap();
    let config = BrokerAttentionConfig {
        socket: socket_path.clone(),
        broker_uid: fs::metadata(temporary.path()).unwrap().uid(),
        capability_sha256: lower_hex(&Sha256::digest("projection-test-capability")),
    };
    let socket = BrokerAttentionSocket::bind(config, store.clone())
        .await
        .unwrap();
    let server = tokio::spawn(socket.serve());
    let projection: serde_json::Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/broker_attention_projection.json"
    ))
    .unwrap();
    for valid in [false, true] {
        let stream = UnixStream::connect(&socket_path).await.unwrap();
        let mut lines = BufReader::new(stream).lines();
        let capability = if valid {
            fs::read_to_string(&capability_path).unwrap()
        } else {
            "wrong".into()
        };
        let request = serde_json::json!({"type":"project", "request_id":"projection-1", "projection":projection, "capability":capability});
        lines
            .get_mut()
            .write_all(format!("{request}\n").as_bytes())
            .await
            .unwrap();
        let line = tokio::time::timeout(Duration::from_secs(2), lines.next_line())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let reply: AttentionSocketMessage = serde_json::from_str(&line).unwrap();
        if valid {
            let AttentionSocketMessage::ProjectionResult { result, .. } = reply else {
                panic!("projection ACK")
            };
            assert_eq!(
                result.digest,
                lower_hex(&Sha256::digest(projection.to_string().as_bytes()))
            );
            assert!(result.applied);
            let snapshot = store.snapshot().unwrap();
            assert_eq!(snapshot.items.len(), 1);
            assert!(snapshot.items[0].eligible);
        } else {
            assert!(matches!(
                reply,
                AttentionSocketMessage::MutationError { .. }
            ));
            assert_eq!(
                store.snapshot().unwrap().items,
                [] as [louiselm_capture::AttentionItem; 0]
            );
        }
    }
    server.abort();
    assert!(server.await.unwrap_err().is_cancelled());
}

fn draft() -> AttentionDraft {
    AttentionDraft {
        subject_kind: AttentionSubjectKind::Session,
        subject_id: SESSION_ID.to_owned(),
        session_name: None,
        phone_control: None,
        kind: AttentionKind::TurnReady,
        source_operation_id: OPERATION_ID.to_owned(),
        created_at_ms: 100,
        linked_run_id: Some(RUN_ID.to_owned()),
        stage: Some("review/turn-1".to_owned()),
        code: None,
        withdrawal: None,
        result_id: None,
    }
}

#[test]
fn session_navigation_is_bounded_and_preserved_with_the_attention_incarnation() {
    let temporary = tempfile::tempdir().unwrap();
    let store = AttentionStore::new(temporary.path(), None).unwrap();
    let mut value = serde_json::to_value(draft()).unwrap();
    value["phone_control"] =
        serde_json::json!({"controller_id":"01".repeat(16), "subject_id":"02".repeat(16)});
    let input: AttentionDraft = serde_json::from_value(value.clone()).unwrap();
    let saved = store.upsert(input).unwrap();
    assert_eq!(
        serde_json::to_value(&saved.items[0]).unwrap()["phone_control"],
        value["phone_control"]
    );
    assert_eq!(store.snapshot().unwrap(), saved);
    value["phone_control"]["subject_id"] = serde_json::json!("bad");
    let invalid: AttentionDraft = serde_json::from_value(value).unwrap();
    assert!(store.upsert(invalid).is_err());
}

#[test]
fn skill_conditions_have_closed_codes_and_fixed_safe_reasons() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = AttentionStore::new(
        temporary.path(),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .expect("store");
    let approval = AttentionDraft {
        subject_kind: AttentionSubjectKind::Run,
        subject_id: RUN_ID.to_owned(),
        session_name: None,
        phone_control: None,
        kind: AttentionKind::SkillApprovalPending,
        source_operation_id: OPERATION_ID.to_owned(),
        created_at_ms: 100,
        linked_run_id: None,
        stage: None,
        code: Some(AttentionCode::AdmissionRequired),
        withdrawal: None,
        result_id: None,
    };
    let approval_snapshot = store.upsert(approval.clone()).expect("approval pending");
    assert_eq!(
        approval_snapshot.items[0].reason,
        "Skill approval is pending"
    );
    assert_eq!(
        approval_snapshot.items[0].code,
        Some(AttentionCode::AdmissionRequired)
    );

    let unverified = AttentionDraft {
        subject_kind: AttentionSubjectKind::Session,
        subject_id: SESSION_ID.to_owned(),
        session_name: None,
        phone_control: None,
        kind: AttentionKind::SkillUnverified,
        source_operation_id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb".to_owned(),
        created_at_ms: 101,
        linked_run_id: Some(RUN_ID.to_owned()),
        stage: None,
        code: Some(AttentionCode::WitnessMissing),
        withdrawal: None,
        result_id: None,
    };
    let snapshot = store.upsert(unverified.clone()).expect("unverified skill");
    assert_eq!(snapshot.items[1].reason, "Skill supply is unverified");
    assert_eq!(snapshot.items[1].code, Some(AttentionCode::WitnessMissing));
    assert_eq!(
        store.summary().expect("summary").kinds,
        [
            (AttentionKind::SkillApprovalPending, 1),
            (AttentionKind::SkillUnverified, 1),
        ]
        .into_iter()
        .collect()
    );

    let mut missing_code = unverified.clone();
    missing_code.code = None;
    assert!(store.upsert(missing_code).is_err());
    let mut wrong_code = approval;
    wrong_code.code = Some(AttentionCode::WitnessMissing);
    assert!(store.upsert(wrong_code).is_err());
    let mut unrelated_code = draft();
    unrelated_code.code = Some(AttentionCode::WitnessMissing);
    assert!(store.upsert(unrelated_code).is_err());
    let mut text_field = unverified;
    text_field.stage = Some("candidate/summary".to_owned());
    assert!(store.upsert(text_field).is_err());

    let hostile = serde_json::json!({
        "subject_kind": "session",
        "subject_id": SESSION_ID,
        "kind": "skill_unverified",
        "source_operation_id": "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
        "created_at_ms": 102,
        "linked_run_id": RUN_ID,
        "stage": null,
        "code": "/home/operator/.ssh/id_ed25519"
    });
    assert!(serde_json::from_value::<AttentionDraft>(hostile).is_err());
    assert_eq!(store.snapshot().expect("unchanged").generation, 2);
}

#[test]
fn session_kind_clear_preserves_other_unresolved_conditions() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = AttentionStore::new(
        temporary.path(),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .expect("store");
    store.upsert(draft()).expect("turn ready");
    store
        .upsert(AttentionDraft {
            kind: AttentionKind::PermissionRequired,
            source_operation_id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb".to_owned(),
            ..draft()
        })
        .expect("permission");

    let reopened = AttentionStore::new(
        temporary.path(),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .expect("reopen");
    let cleared = reopened
        .clear_session_kind(SESSION_ID, AttentionKind::TurnReady)
        .expect("clear ready kind");
    assert_eq!(cleared.generation, 3);
    assert_eq!(cleared.items.len(), 1);
    assert_eq!(cleared.items[0].kind, AttentionKind::PermissionRequired);
    assert_eq!(
        reopened
            .clear_session_kind(SESSION_ID, AttentionKind::TurnReady)
            .expect("idempotent clear")
            .generation,
        3
    );
}

#[test]
fn quarantined_code_survives_durable_attention_round_trip() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = AttentionStore::new(temporary.path(), None).expect("store");
    let mut value = serde_json::to_value(draft()).expect("draft");
    value["kind"] = serde_json::json!("skill_unverified");
    value["code"] = serde_json::json!("quarantined");
    value["stage"] = serde_json::Value::Null;
    let condition: AttentionDraft = serde_json::from_value(value).expect("quarantine code");
    store.upsert(condition).expect("persist quarantine");
    let reopened = AttentionStore::new(temporary.path(), None).expect("reopen");
    let snapshot = serde_json::to_value(reopened.snapshot().expect("snapshot")).expect("json");
    assert_eq!(snapshot["items"][0]["code"], "quarantined");
}

fn key() -> AttentionKey {
    AttentionKey {
        subject_kind: AttentionSubjectKind::Session,
        subject_id: SESSION_ID.to_owned(),
        kind: AttentionKind::TurnReady,
        source_operation_id: OPERATION_ID.to_owned(),
    }
}

#[test]
fn attention_store_is_idempotent_revisioned_and_restart_safe() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = AttentionStore::new(
        temporary.path(),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .expect("store");
    assert_eq!(store.snapshot().expect("empty").generation, 0);

    let added = store.upsert(draft()).expect("upsert");
    assert_eq!(added.generation, 1);
    assert_eq!(added.items.len(), 1);
    assert!(!added.items[0].eligible);
    assert_eq!(added.items[0].reason, "Agent turn is ready");

    assert_eq!(store.upsert(draft()).expect("replay").generation, 1);
    assert_eq!(
        store
            .set_eligible(&key(), true)
            .expect("eligible")
            .generation,
        2
    );
    assert_eq!(
        store
            .set_eligible(&key(), true)
            .expect("replay eligible")
            .generation,
        2
    );

    let reopened = AttentionStore::new(
        temporary.path(),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .expect("reopen");
    let persisted = reopened.snapshot().expect("persisted");
    assert_eq!(persisted.generation, 2);
    assert!(persisted.items[0].eligible);
    let older = AttentionDraft {
        source_operation_id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb".to_owned(),
        ..draft()
    };
    assert_eq!(
        reopened
            .upsert(older)
            .expect("second condition")
            .items
            .len(),
        2
    );
    assert_eq!(
        reopened
            .clear_session(SESSION_ID)
            .expect("clear session")
            .generation,
        4
    );
    assert_eq!(
        reopened.snapshot().expect("session cleared").items,
        [] as [louiselm_capture::AttentionItem; 0]
    );
    assert_eq!(
        reopened
            .clear_session(SESSION_ID)
            .expect("replay clear session")
            .generation,
        4
    );
    assert_eq!(reopened.clear(&key()).expect("clear").generation, 4);
    assert_eq!(
        reopened.snapshot().expect("cleared").items,
        [] as [louiselm_capture::AttentionItem; 0]
    );
    assert_eq!(reopened.clear(&key()).expect("replay clear").generation, 4);
}

#[test]
fn attention_validation_rejects_untrusted_fields_before_state_changes() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = AttentionStore::new(
        temporary.path(),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .expect("store");
    let mut invalid = draft();
    invalid.stage = Some("arbitrary text".to_owned());
    assert!(store.upsert(invalid).is_err());
    assert_eq!(store.snapshot().expect("unchanged").generation, 0);

    let mut invalid = draft();
    invalid.subject_kind = AttentionSubjectKind::Run;
    assert!(store.upsert(invalid).is_err());
    assert_eq!(store.snapshot().expect("unchanged").generation, 0);

    let persisted = temporary.path().join("attention.json");
    fs::write(
        persisted,
        r#"{"schema_version":1,"generation":0,"items":[],"unknown":"reject"}"#,
    )
    .expect("malformed state");
    assert!(
        AttentionStore::new(
            temporary.path(),
            Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap())
        )
        .is_err()
    );
}

#[tokio::test]
async fn mutation_result_skips_interleaved_attention_changes() {
    let (mut server, client) = UnixStream::pair().expect("socket pair");
    let snapshot = AttentionSnapshot {
        generation: 2,
        items: vec![],
    };
    // louiselm-efhro: the socket multiplexes invalidations with correlated ACKs.
    for message in [
        AttentionSocketMessage::AttentionChanged { generation: 1 },
        AttentionSocketMessage::AttentionChanged { generation: 2 },
        AttentionSocketMessage::MutationResult {
            request_id: "clear".to_owned(),
            snapshot: snapshot.clone(),
        },
    ] {
        server
            .write_all(format!("{}\n", serde_json::to_string(&message).unwrap()).as_bytes())
            .await
            .expect("write frame");
    }
    let mut lines = BufReader::new(client).lines();
    assert_eq!(mutation_result(&mut lines, "clear").await, snapshot);
}

async fn mutation_result(
    lines: &mut Lines<BufReader<UnixStream>>,
    expected_id: &str,
) -> AttentionSnapshot {
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let message: AttentionSocketMessage =
                serde_json::from_str(&lines.next_line().await.expect("read").expect("reply"))
                    .expect("reply JSON");
            match message {
                AttentionSocketMessage::AttentionChanged { .. } => {}
                AttentionSocketMessage::MutationResult {
                    request_id,
                    snapshot,
                } => {
                    assert_eq!(request_id, expected_id);
                    return snapshot;
                }
                _ => panic!("expected mutation result, got {message:?}"),
            }
        }
    })
    .await
    .expect("mutation reply deadline")
}

#[tokio::test]
async fn displayed_results_clear_only_unchanged_turn_ready_items() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = AttentionStore::new(temporary.path().join("attention"), None).expect("store");
    let ready = draft();
    store.upsert(ready.clone()).expect("ready item");
    let permission = AttentionDraft {
        kind: AttentionKind::PermissionRequired,
        source_operation_id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb".to_owned(),
        ..ready.clone()
    };
    let observed = store.upsert(permission.clone()).expect("permission item");

    // A replacement may reuse the operation key after a Session is reloaded.
    let replacement = AttentionDraft {
        created_at_ms: ready.created_at_ms + 1000,
        ..ready
    };
    store.upsert(replacement).expect("replacement item");

    let socket_path = temporary.path().join("attention.sock");
    let capability_path = temporary.path().join("operator-capability");
    let socket = AttentionSocket::bind(&socket_path, &capability_path, store.clone())
        .await
        .expect("bind");
    let capability = fs::read_to_string(&capability_path).expect("capability");
    let server = tokio::spawn(socket.serve());
    let stream = UnixStream::connect(&socket_path).await.expect("connect");
    let mut lines = BufReader::new(stream).lines();
    let initial: AttentionSocketMessage = serde_json::from_str(
        &lines
            .next_line()
            .await
            .expect("read")
            .expect("initial snapshot"),
    )
    .expect("snapshot JSON");
    assert!(matches!(initial, AttentionSocketMessage::Snapshot { .. }));

    let stale = serde_json::json!({
        "type": "clear_seen",
        "request_id": "stale",
        "expected_generation": observed.generation,
        "keys": [key()],
        "capability": capability
    });
    lines
        .get_mut()
        .write_all(format!("{stale}\n").as_bytes())
        .await
        .expect("stale request");
    let refused = mutation_reply(&mut lines, "stale").await;
    assert!(matches!(
        refused,
        AttentionSocketMessage::MutationError { message, .. } if message.contains("changed")
    ));
    assert_eq!(store.snapshot().expect("retained").items.len(), 2);

    let current = store.snapshot().expect("current");
    let clear = serde_json::json!({
        "type": "clear_seen",
        "request_id": "seen",
        "expected_generation": current.generation,
        "keys": [key()],
        "capability": capability
    });
    lines
        .get_mut()
        .write_all(format!("{clear}\n").as_bytes())
        .await
        .expect("clear request");
    let cleared = mutation_result(&mut lines, "seen").await;
    assert_eq!(cleared.items.len(), 1);
    assert_eq!(cleared.items[0].kind, AttentionKind::PermissionRequired);

    let mut permission_key = key();
    permission_key.kind = AttentionKind::PermissionRequired;
    permission_key.source_operation_id = permission.source_operation_id;
    let invalid = serde_json::json!({
        "type": "clear_seen",
        "request_id": "wrong-kind",
        "expected_generation": cleared.generation,
        "keys": [permission_key],
        "capability": capability
    });
    lines
        .get_mut()
        .write_all(format!("{invalid}\n").as_bytes())
        .await
        .expect("wrong-kind request");
    let refused = mutation_reply(&mut lines, "wrong-kind").await;
    assert!(matches!(
        refused,
        AttentionSocketMessage::MutationError { message, .. } if message.contains("turn_ready")
    ));
    assert_eq!(
        store.snapshot().expect("permission retained").items.len(),
        1
    );
    server.abort();
    let _ = tokio::time::timeout(Duration::from_secs(1), server).await;
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "Exercise atomic refusal and dismissal through the socket"
)]
async fn stopped_dismissal_refuses_unknown_and_other_kinds_without_partial_clear() {
    use std::os::unix::fs::PermissionsExt;
    let temporary = tempfile::tempdir().unwrap();
    let root = temporary.path().join("attention");
    let store = AttentionStore::new(&root, None).unwrap();
    let first = draft();
    let mut second = draft();
    second.subject_id = "second-stopped".into();
    second.source_operation_id = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb".into();
    let mut unknown = draft();
    unknown.subject_id = "unknown-or-live".into();
    unknown.source_operation_id = "cccccccc-cccc-4ccc-8ccc-cccccccccccc".into();
    let mut permission = draft();
    permission.kind = AttentionKind::PermissionRequired;
    permission.source_operation_id = "dddddddd-dddd-4ddd-8ddd-dddddddddddd".into();
    for item in [&first, &second, &unknown, &permission] {
        store.upsert(item.clone()).unwrap();
    }
    let records = root.join("stopped");
    fs::create_dir(&records).unwrap();
    fs::set_permissions(&records, fs::Permissions::from_mode(0o700)).unwrap();
    let key_for = |item: &AttentionDraft| AttentionKey {
        subject_kind: item.subject_kind,
        subject_id: item.subject_id.clone(),
        kind: item.kind,
        source_operation_id: item.source_operation_id.clone(),
    };
    for item in [&first, &second] {
        let path = records.join(format!("{}.json", item.source_operation_id));
        fs::write(
            &path,
            serde_json::json!({"version":1,"key":key_for(item),
            "agent":"codex","working_dir":"/project"})
            .to_string(),
        )
        .unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    }
    let current = store.snapshot().unwrap();
    assert_eq!(current.items.iter().filter(|item| item.stopped).count(), 2);
    let socket_path = temporary.path().join("attention.sock");
    let capability_path = temporary.path().join("operator-capability");
    let socket = AttentionSocket::bind(&socket_path, &capability_path, store.clone())
        .await
        .unwrap();
    let capability = fs::read_to_string(&capability_path).unwrap();
    let server = tokio::spawn(socket.serve());
    let mut lines = BufReader::new(UnixStream::connect(&socket_path).await.unwrap()).lines();
    assert!(lines.next_line().await.unwrap().is_some());

    for (id, generation, keys) in [
        (
            "unknown",
            current.generation,
            vec![key_for(&first), key_for(&unknown)],
        ),
        (
            "wrong-kind",
            current.generation,
            vec![key_for(&first), key_for(&permission)],
        ),
        ("stale", current.generation - 1, vec![key_for(&first)]),
    ] {
        let request = serde_json::json!({"type":"clear_stopped","request_id":id,
            "expected_generation":generation,"keys":keys,"capability":capability});
        lines
            .get_mut()
            .write_all(format!("{request}\n").as_bytes())
            .await
            .unwrap();
        assert!(matches!(
            mutation_reply(&mut lines, id).await,
            AttentionSocketMessage::MutationError { .. }
        ));
        assert_eq!(store.snapshot().unwrap().items.len(), 4);
    }
    let request = serde_json::json!({"type":"clear_stopped","request_id":"single",
        "expected_generation":current.generation,"keys":[key_for(&first)],"capability":capability});
    lines
        .get_mut()
        .write_all(format!("{request}\n").as_bytes())
        .await
        .unwrap();
    let after_one = mutation_result(&mut lines, "single").await;
    assert_eq!(after_one.items.len(), 3);
    let request = serde_json::json!({"type":"clear_stopped","request_id":"bulk",
        "expected_generation":after_one.generation,"keys":[key_for(&second)],"capability":capability});
    lines
        .get_mut()
        .write_all(format!("{request}\n").as_bytes())
        .await
        .unwrap();
    let after_bulk = mutation_result(&mut lines, "bulk").await;
    assert_eq!(after_bulk.items.len(), 2);
    assert!(
        after_bulk
            .items
            .iter()
            .any(|item| item.subject_id == unknown.subject_id)
    );
    assert!(
        after_bulk
            .items
            .iter()
            .any(|item| item.kind == AttentionKind::PermissionRequired)
    );
    server.abort();
    let _ = tokio::time::timeout(Duration::from_secs(1), server).await;
}

async fn mutation_reply(
    lines: &mut Lines<BufReader<UnixStream>>,
    expected_id: &str,
) -> AttentionSocketMessage {
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let message: AttentionSocketMessage =
                serde_json::from_str(&lines.next_line().await.expect("read").expect("reply"))
                    .expect("reply JSON");
            match &message {
                AttentionSocketMessage::AttentionChanged { .. } => {}
                AttentionSocketMessage::MutationResult { request_id, .. }
                | AttentionSocketMessage::MutationError { request_id, .. } => {
                    assert_eq!(request_id, expected_id);
                    return message;
                }
                _ => panic!("expected mutation reply, got {message:?}"),
            }
        }
    })
    .await
    .expect("mutation reply deadline")
}

#[tokio::test]
async fn attention_socket_requires_capability_and_retries_without_new_generation() {
    let temporary = tempfile::tempdir().expect("temporary directory");
    let store = AttentionStore::new(
        temporary.path().join("attention"),
        Some(louiselm_capture::RunStore::new(temporary.path().join("runs")).unwrap()),
    )
    .expect("store");
    let socket_path = temporary.path().join("attention.sock");
    let capability_path = temporary.path().join("operator-capability");
    let socket = AttentionSocket::bind(&socket_path, &capability_path, store.clone())
        .await
        .expect("bind");
    let capability = fs::read_to_string(&capability_path).expect("capability");
    let server = tokio::spawn(socket.serve());
    let stream = UnixStream::connect(&socket_path).await.expect("connect");
    let mut lines = BufReader::new(stream).lines();
    let initial: AttentionSocketMessage = serde_json::from_str(
        &lines
            .next_line()
            .await
            .expect("read")
            .expect("initial snapshot"),
    )
    .expect("snapshot JSON");
    assert!(matches!(initial, AttentionSocketMessage::Snapshot { .. }));

    let invalid = serde_json::json!({
        "type": "upsert",
        "request_id": "invalid",
        "attention": draft(),
        "capability": "wrong"
    });
    lines
        .get_mut()
        .write_all(format!("{invalid}\n").as_bytes())
        .await
        .expect("invalid request");
    let error: AttentionSocketMessage =
        serde_json::from_str(&lines.next_line().await.expect("read").expect("error"))
            .expect("error JSON");
    assert!(matches!(
        error,
        AttentionSocketMessage::MutationError { .. }
    ));
    assert_eq!(store.snapshot().expect("unchanged").generation, 0);

    let valid = serde_json::json!({
        "type": "upsert",
        "request_id": "request-1",
        "attention": draft(),
        "capability": capability
    });
    lines
        .get_mut()
        .write_all(format!("{valid}\n").as_bytes())
        .await
        .expect("valid request");
    assert_eq!(mutation_result(&mut lines, "request-1").await.generation, 1);
    assert_eq!(store.snapshot().expect("added").generation, 1);

    let replay = serde_json::json!({
        "type": "upsert",
        "request_id": "request-2",
        "attention": draft(),
        "capability": fs::read_to_string(&capability_path).expect("capability")
    });
    lines
        .get_mut()
        .write_all(format!("{replay}\n").as_bytes())
        .await
        .expect("replay request");
    assert_eq!(mutation_result(&mut lines, "request-2").await.generation, 1);
    assert_eq!(store.snapshot().expect("replay").generation, 1);

    let clear_session_kind = serde_json::json!({
        "type": "clear_session_kind",
        "request_id": "request-3",
        "session_id": SESSION_ID,
        "kind": "turn_ready",
        "capability": capability
    });
    lines
        .get_mut()
        .write_all(format!("{clear_session_kind}\n").as_bytes())
        .await
        .expect("clear session request");
    assert_eq!(
        mutation_result(&mut lines, "request-3").await.items,
        [] as [louiselm_capture::AttentionItem; 0]
    );
    assert_eq!(
        store.snapshot().expect("session cleared").items,
        [] as [louiselm_capture::AttentionItem; 0]
    );
    server.abort();
    let _ = tokio::time::timeout(Duration::from_secs(1), server).await;
}

async fn publish_local_turns(tmp: &tempfile::TempDir, store: &AttentionStore) -> Vec<AttentionKey> {
    let socket_path = tmp.path().join("attention.sock");
    let capability_path = tmp.path().join("capability");
    let socket = AttentionSocket::bind(&socket_path, &capability_path, store.clone())
        .await
        .unwrap();
    let capability = fs::read_to_string(capability_path).unwrap();
    let server = tokio::spawn(socket.serve());
    let mut lines = BufReader::new(UnixStream::connect(&socket_path).await.unwrap()).lines();
    let hello: serde_json::Value =
        serde_json::from_str(&lines.next_line().await.unwrap().unwrap()).unwrap();
    assert_eq!(hello["local_turn"], true);
    let boot = fs::read_to_string("/proc/sys/kernel/random/boot_id").unwrap();
    let old = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    let mut keys = Vec::new();
    let mut turn = draft();
    turn.linked_run_id = None;
    turn.stage = None;
    for index in 1..=5 {
        turn.source_operation_id = uuid::Uuid::from_u128(index).to_string();
        let request = serde_json::json!({"type":"upsert","request_id":"put","capability":capability,
            "attention":turn,"local_turn":{"agent":"codex","working_dir":tmp.path(),"boot":if index == 5 { old } else { boot.trim() }}});
        lines
            .get_mut()
            .write_all(format!("{request}\n").as_bytes())
            .await
            .unwrap();
        let snapshot = mutation_result(&mut lines, "put").await;
        assert!(snapshot.items.iter().all(|item| !item.stopped));
        keys.push(AttentionKey {
            subject_kind: turn.subject_kind,
            subject_id: turn.subject_id.clone(),
            kind: turn.kind,
            source_operation_id: turn.source_operation_id.clone(),
        });
    }
    drop(lines);
    server.abort();
    let _ = server.await;
    keys
}

#[tokio::test]
async fn crash_left_local_turns_require_exact_same_host_reboot_evidence() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("attention");
    let store = AttentionStore::new(&root, None).unwrap();
    let keys = publish_local_turns(&tmp, &store).await;
    let boot = fs::read_to_string("/proc/sys/kernel/random/boot_id").unwrap();
    let old = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
    let before = store.snapshot().unwrap();
    // Simulate a crash without exit handoffs. Move only three exact turns to the prior boot.
    let origin = |index: usize| root.join(format!("{}.origin", keys[index].source_operation_id));
    assert!(
        !origin(4).exists(),
        "a foreign kernel cannot report a local turn"
    );
    let bytes = fs::read(origin(0)).unwrap();
    let mut record: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(record["boot"], boot.trim());
    assert_eq!(
        record["turn"]["key"],
        serde_json::to_value(&keys[0]).unwrap()
    );
    record["boot"] = old.into();
    for field in ["host", "boot", "extra"] {
        let mut bad = record.clone();
        bad[field] = "ab".repeat(32).into();
        fs::write(origin(0), bad.to_string()).unwrap();
        assert_eq!(store.snapshot().unwrap(), before);
    }
    fs::write(origin(1), record.to_string()).unwrap();
    assert_eq!(store.snapshot().unwrap(), before);
    for (index, key) in keys.iter().take(3).enumerate() {
        record["turn"]["key"] = serde_json::to_value(key).unwrap();
        fs::write(origin(index), record.to_string()).unwrap();
    }
    let reopened = AttentionStore::new(&root, None).unwrap();
    let snapshot = reopened.snapshot().unwrap();
    assert_eq!(snapshot.generation, before.generation + 1);
    assert_eq!(snapshot.items.iter().filter(|item| item.stopped).count(), 3);
    assert!(
        reopened
            .clear_stopped(before.generation, &keys[..1])
            .unwrap_err()
            .to_string()
            .contains("Attention changed")
    );
    // A resumed Session publishes another operation after the desktop selected the old ones.
    let mut resumed = draft();
    resumed.source_operation_id = uuid::Uuid::from_u128(6).to_string();
    let refreshed = reopened.upsert(resumed.clone()).unwrap();
    assert!(
        reopened
            .clear_stopped(snapshot.generation, &keys[..3])
            .unwrap_err()
            .to_string()
            .contains("Attention changed")
    );
    assert_eq!(reopened.snapshot().unwrap(), refreshed);
    let one = reopened
        .clear_stopped(refreshed.generation, &keys[..1])
        .unwrap();
    assert_eq!(one.items.len(), 5);
    let remaining = reopened.clear_stopped(one.generation, &keys[1..3]).unwrap();
    assert_eq!(remaining.items.len(), 3);
    assert!(remaining.items.iter().all(|item| !item.stopped));
    assert!(
        remaining
            .items
            .iter()
            .any(|item| item.source_operation_id == resumed.source_operation_id)
    );
    assert_eq!(reopened.snapshot().unwrap(), remaining);
    assert!(!origin(0).exists());
    assert!(origin(3).exists());
}
