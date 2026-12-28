//! Local controller socket protocol.

use std::{sync::Arc, time::Instant};

use axum::{
    body::{Body, to_bytes},
    http::{Request, StatusCode},
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::UnixStream,
};
use tower::ServiceExt;

use super::super::authority::{Authority, Scope};
use crate::PairingRegistry;

async fn exchange(path: &std::path::Path, message: Value) -> Value {
    let mut stream = UnixStream::connect(path).await.unwrap();
    stream
        .write_all(message.to_string().as_bytes())
        .await
        .unwrap();
    stream.write_all(b"\n").await.unwrap();
    let mut line = String::new();
    BufReader::new(stream).read_line(&mut line).await.unwrap();
    serde_json::from_str(&line).unwrap()
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "One paired phone exercises capture, locked control and local re-approval."
)]
async fn legacy_scope_approval_requires_the_local_operator_and_complete_scope() {
    let root = tempfile::tempdir().unwrap();
    let identity = "01".repeat(32);
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let offer = pairing
        .issue("https://127.0.0.1:7391", &identity, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
    let grants = root.path().join("grants/state");
    let authority = Authority::open(&grants, &identity).unwrap();
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    let now = Instant::now();
    let offer = authority.start(&phone.device_id, now, 1_000).unwrap();
    authority
        .submit(
            &phone.device_id,
            &offer.enrollment_id,
            &offer.matching_code,
            key,
            read_key,
            now,
        )
        .unwrap();
    let scope = Scope {
        projects: vec![root.path().to_str().unwrap().into()],
        agents: vec!["codex".into()],
        groups: vec!["read".into()],
    };
    authority
        .approve(
            &phone.device_id,
            &offer.enrollment_id,
            key,
            read_key,
            scope,
            &[],
            now,
        )
        .unwrap();
    drop(authority);
    let mut persisted: Value = serde_json::from_slice(&std::fs::read(&grants).unwrap()).unwrap();
    let legacy = persisted["grants"][&phone.device_id]
        .as_object_mut()
        .unwrap();
    legacy.remove("project_root_ids");
    legacy.remove("project_roots_sha256");
    legacy.remove("grant_scope_sha256");
    legacy["scope"]["agents"] = json!(["codex", "foreign"]);
    std::fs::write(&grants, serde_json::to_vec(&persisted).unwrap()).unwrap();

    let service = super::super::Service::open(&grants, &identity, pairing.clone()).unwrap();
    let authority = service.authority.clone();
    let captures = crate::Store::new(root.path().join("captures")).unwrap();
    let app = crate::Receiver::new(
        captures.clone(),
        pairing.clone(),
        root.path().join("uploads"),
        &identity,
    )
    .unwrap()
    .with_phone_control(service.router())
    .router();
    let path = root.path().join("operator.sock");
    let capability = root.path().join("operator-capability");
    let server = super::AdminSocket::bind(
        &path,
        &capability,
        authority.clone(),
        pairing.clone(),
        Arc::new(super::ControllerRegistry::test_admin()),
    )
    .await
    .unwrap();
    let token = std::fs::read_to_string(capability).unwrap();
    let task = tokio::spawn(server.serve());
    let inspect =
        json!({"v":2,"type":"inspect_grant","capability":token,"device_id":phone.device_id});
    let review = exchange(&path, inspect).await;
    assert_eq!(review["scope_approved"], false);
    assert_eq!(review["scope"]["agents"], json!(["codex", "foreign"]));
    let challenge = || {
        Request::post("/v1/phone-control/challenge")
            .header("authorization", format!("Bearer {}", phone.credential))
            .header("content-type", "application/json")
            .body(Body::from(
                json!({"v":1,"type":"challenge","grant_id":review["grant_id"],
            "grant_revision":review["grant_revision"]})
                .to_string(),
            ))
            .unwrap()
    };
    let denied = app.clone().oneshot(challenge()).await.unwrap();
    assert_eq!(denied.status(), StatusCode::SERVICE_UNAVAILABLE);
    let body: Value =
        serde_json::from_slice(&to_bytes(denied.into_body(), 1024).await.unwrap()).unwrap();
    assert_eq!(body["code"], "unavailable");
    let capture_id = uuid::Uuid::new_v4().to_string();
    let audio = b"offline capture";
    let digest = crate::hex::lower_hex(&Sha256::digest(audio));
    let upload = Request::put(format!("/v1/captures/{capture_id}"))
        .header("authorization", format!("Bearer {}", phone.credential))
        .header("content-type", "audio/mp4")
        .header("x-louiselm-source", "android")
        .header("x-louiselm-recorded-at-ms", "1765000000000")
        .header("x-louiselm-duration-ms", "4200")
        .header("x-louiselm-sha256", &digest)
        .body(Body::from(audio.as_slice()))
        .unwrap();
    assert_eq!(
        app.clone().oneshot(upload).await.unwrap().status(),
        StatusCode::CREATED
    );
    assert_eq!(captures.capture(&capture_id).unwrap().record.sha256, digest);
    let mut approval = json!({"v":1,"type":"approve_legacy_scope","capability":token,
        "device_id":phone.device_id,"approval":{"grant_id":review["grant_id"],
        "grant_revision":review["grant_revision"],"scope_digest":review["scope_digest"],
        "enrolled_key":key,"scope":{"projects":[root.path().to_str().unwrap()],
        "agents":["codex"],"groups":["read"]}}});
    approval["capability"] = json!("wrong");
    assert_eq!(
        exchange(&path, approval.clone()).await["code"],
        "unauthenticated"
    );
    approval["capability"] = json!(token);
    approval["approval"]["scope"]["unexpected"] = json!(true);
    assert_eq!(exchange(&path, approval.clone()).await["code"], "malformed");
    approval["approval"]["scope"]
        .as_object_mut()
        .unwrap()
        .remove("unexpected");
    let approved = exchange(&path, approval).await;
    assert_eq!(approved["type"], "legacy_scope_approved");
    assert_eq!(approved["scope"]["agents"], json!(["codex"]));
    assert_eq!(approved["project_confirmations_valid"], true);
    assert_eq!(
        app.oneshot(challenge()).await.unwrap().status(),
        StatusCode::OK
    );
    assert_eq!(
        pairing.authenticate_device(&phone.credential).unwrap(),
        Some(phone.device_id)
    );
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
}

async fn assert_project_offer(path: &std::path::Path, folder: &std::path::Path, token: &str) {
    let project = folder.join("project with spaces");
    std::fs::create_dir_all(project.join("not offered")).unwrap();
    let request = |cap: &str, confirm: &str| {
        json!({"v":1,"type":"project_offer",
        "capability":cap,"path":project,"confirm":confirm})
    };
    assert_eq!(
        exchange(path, request("wrong", "")).await["code"],
        "unauthenticated"
    );
    assert_eq!(
        exchange(path, request(token, "bad")).await["code"],
        "malformed"
    );
    for offered in [false, true] {
        let reply = exchange(path, request(token, "")).await;
        let item = &reply["choices"][0];
        assert_eq!(item["folder"], json!(folder));
        assert_eq!(item["offered"], offered);
        let review = item["review"].as_str().unwrap();
        let done = exchange(path, request(token, review)).await;
        assert_eq!(
            done,
            json!({"v":1,"type":"project_offer","path":project,"confirmed":review,"choices":[]})
        );
        assert!(
            exchange(path, request(token, review))
                .await
                .get("code")
                .is_some()
        );
    }
}

async fn assert_project_admin(
    path: &std::path::Path,
    project: &std::path::Path,
    token: &str,
    device: &str,
    approved: &Value,
) {
    let denied = exchange(
        path,
        json!({"v":1,"type":"project_roots","capability":"wrong","after":""}),
    )
    .await;
    assert_eq!(denied["code"], "unauthenticated");
    let roots = exchange(
        path,
        json!({"v":1,"type":"project_roots","capability":token,"after":""}),
    )
    .await;
    assert_eq!(roots["type"], "project_roots");
    assert_eq!(roots["roots"][0]["id"], approved["project_root_ids"][0]);
    let malformed = exchange(
        path,
        json!({"v":1,"type":"project_roots","capability":token,"after":"bad"}),
    )
    .await;
    assert_eq!(malformed["code"], "malformed");
    let foreign = tempfile::tempdir().unwrap();
    let denied = exchange(
        path,
        json!({"v":1,"type":"register_project","capability":token,
        "path":foreign.path().to_str().unwrap(),"root_ids":[roots["roots"][0]["id"]]}),
    )
    .await;
    assert_eq!(denied["code"], "out_of_scope");
    let added_root = exchange(
        path,
        json!({"v":1,"type":"register_root","capability":token,
        "path":foreign.path().to_str().unwrap()}),
    )
    .await;
    assert_eq!(added_root["type"], "root_registered");
    assert_eq!(added_root["root_id"].as_str().unwrap().len(), 32);
    let registered = exchange(
        path,
        json!({"v":1,"type":"register_project","capability":token,
        "path":project.to_str().unwrap(),"root_ids":[roots["roots"][0]["id"]]}),
    )
    .await;
    assert_eq!(registered["type"], "project_registered");
    assert_eq!(registered["project_id"].as_str().unwrap().len(), 32);
    let denied = exchange(
        path,
        json!({"v":1,"type":"projects","capability":"wrong","after":""}),
    )
    .await;
    assert_eq!(denied["code"], "unauthenticated");
    let projects = exchange(
        path,
        json!({"v":1,"type":"projects","capability":token,"after":""}),
    )
    .await;
    assert_eq!(projects["projects"][0]["id"], registered["project_id"]);
    let malformed = exchange(
        path,
        json!({"v":1,"type":"projects","capability":token,"after":"bad"}),
    )
    .await;
    assert_eq!(malformed["code"], "malformed");
    let new_root = exchange(
        path,
        json!({"v":1,"type":"register_root","capability":token,
            "path":project.to_str().unwrap()}),
    )
    .await;
    let denied = exchange(
        path,
        json!({"v":1,"type":"link_project_roots","capability":"wrong",
            "project_id":registered["project_id"],"root_ids":[new_root["root_id"]]}),
    )
    .await;
    assert_eq!(denied["code"], "unauthenticated");
    let linked = exchange(
        path,
        json!({"v":1,"type":"link_project_roots","capability":token,
            "project_id":registered["project_id"],"root_ids":[new_root["root_id"]]}),
    )
    .await;
    assert_eq!(linked["type"], "project_roots_linked");
    let review = exchange(
        path,
        json!({"v":2,"type":"inspect_grant","capability":token,"device_id":device}),
    )
    .await;
    assert_eq!(review["type"], "grant_inspection");
    assert_eq!(review["grant_id"], approved["grant_id"]);
    let confirm = exchange(
        path,
        json!({"v":1,"type":"confirm_legacy_project","capability":token,
        "device_id":device,"grant_id":review["grant_id"],"grant_revision":review["grant_revision"],
        "scope_digest":review["scope_digest"],"project_id":registered["project_id"]}),
    )
    .await;
    assert_eq!(confirm["code"], "unsupported");
}

#[tokio::test]
#[expect(
    clippy::too_many_lines,
    reason = "Exercise exact enrollment approval and revocation over one admin socket."
)]
async fn operator_socket_requires_capability_and_forget_revokes_both() {
    let root = tempfile::tempdir().unwrap();
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let identity = "01".repeat(32);
    let offer = pairing
        .issue("https://192.168.1.2:7391", &identity, 1_000, 10_000)
        .unwrap();
    let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
    let authority =
        Arc::new(Authority::open(&root.path().join("grants/state"), &identity).unwrap());
    let path = root.path().join("operator.sock");
    let capability = root.path().join("operator-capability");
    let server = super::AdminSocket::bind(
        &path,
        &capability,
        authority.clone(),
        pairing.clone(),
        Arc::new(super::ControllerRegistry::test_admin()),
    )
    .await
    .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let wrong = exchange(
        &path,
        json!({"v":2,"type":"start","capability":"wrong","device_id":phone.device_id}),
    )
    .await;
    assert_eq!(wrong["code"], "unauthenticated");
    let started = exchange(
        &path,
        json!({"v":2,"type":"start","capability":token,"device_id":phone.device_id}),
    )
    .await;
    assert_eq!(started["type"], "enrollment_started");
    assert!(started.get("matching_code").is_none());
    let super::EnrollmentStatus::Pending { offer, .. } = authority
        .enrollment(&phone.device_id, None, Instant::now())
        .unwrap()
    else {
        unreachable!()
    };
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-control-v1.json"
    ))
    .unwrap();
    let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
    let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
    authority
        .submit(
            &phone.device_id,
            started["enrollment_id"].as_str().unwrap(),
            &offer.matching_code,
            key,
            read_key,
            Instant::now(),
        )
        .unwrap();
    let old_approval = exchange(&path, json!({"v":1,"type":"approve","capability":token,
        "device_id":phone.device_id,"enrollment_id":started["enrollment_id"],"enrolled_key":key,"read_key":read_key,
        "scope":{"projects":[root.path().to_str().unwrap()],"agents":["codex"],"groups":["read"]},"project_root_ids":[]})).await;
    assert_eq!(old_approval["code"], "unsupported");
    let approved = exchange(&path, json!({"v":2,"type":"approve","capability":token,
        "device_id":phone.device_id,"enrollment_id":started["enrollment_id"],"enrolled_key":key,"read_key":read_key,
        "scope":{"projects":[root.path().to_str().unwrap()],"agents":["codex"],"groups":["read","operate_sessions"]},"project_root_ids":[]})).await;
    assert_eq!(approved["type"], "enrollment_approved");
    assert_eq!(approved["v"], 2);
    assert_project_admin(&path, root.path(), &token, &phone.device_id, &approved).await;
    assert_project_offer(&path, root.path(), &token).await;
    let disabled = exchange(
        &path,
        json!({"v":1,"type":"disable","capability":token,"device_id":phone.device_id}),
    )
    .await;
    assert_eq!(disabled["type"], "disabled");
    assert_eq!(
        pairing.authenticate_device(&phone.credential).unwrap(),
        Some(phone.device_id.clone())
    );
    assert_eq!(
        authority.challenge(
            &phone.device_id,
            approved["grant_id"].as_str().unwrap(),
            approved["grant_revision"].as_u64().unwrap(),
            Instant::now(),
            1_000
        ),
        Err(super::super::authority::Refusal::Revoked)
    );
    let forgotten = exchange(
        &path,
        json!({"v":1,"type":"forget","capability":token,"device_id":phone.device_id}),
    )
    .await;
    assert_eq!(forgotten["type"], "forgotten");
    assert_eq!(
        pairing.authenticate_device(&phone.credential).unwrap(),
        None
    );
    assert_eq!(
        authority.challenge(
            &phone.device_id,
            approved["grant_id"].as_str().unwrap(),
            approved["grant_revision"].as_u64().unwrap(),
            Instant::now(),
            1_000
        ),
        Err(super::super::authority::Refusal::Revoked)
    );
    task.abort();
    let _ = task.await;
}

#[tokio::test]
async fn controller_attach_requires_capability_and_allocates_fresh_identity() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(super::ControllerRegistry::default());
    let server = super::ControllerSocket::bind(&path, &capability, registry.clone())
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let denied = exchange(&path, json!({"v":1,"type":"attach","capability":"wrong"})).await;
    assert_eq!(denied["code"], "unauthenticated");
    let mut stream = UnixStream::connect(&path).await.unwrap();
    stream
        .write_all(format!("{}\n", json!({"v":1,"type":"attach","capability":token})).as_bytes())
        .await
        .unwrap();
    let mut line = String::new();
    BufReader::new(&mut stream)
        .read_line(&mut line)
        .await
        .unwrap();
    let first: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(first["type"], "attached");
    let id = first["controller_id"].as_str().unwrap();
    assert!(registry.contains(id));
    let second = exchange(&path, json!({"v":1,"type":"attach","capability":token})).await;
    assert_eq!(second["type"], "attached");
    assert_ne!(second["controller_id"], id);
    let mut extra = UnixStream::connect(&path).await.unwrap();
    let pipelined = format!(
        "{}\n{{}}\n",
        json!({"v":1,"type":"attach","capability":token})
    );
    extra.write_all(pipelined.as_bytes()).await.unwrap();
    let mut attached = String::new();
    BufReader::new(&mut extra)
        .read_line(&mut attached)
        .await
        .unwrap();
    let pipelined_reply: Value = serde_json::from_str(&attached).unwrap();
    let pipelined_id = pipelined_reply["controller_id"].as_str().unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(2), async {
        while registry.contains(pipelined_id) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    drop(stream);
    task.abort();
    let _ = task.await;
}

#[tokio::test]
async fn attached_controller_receives_one_read_and_returns_its_response() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("controller.sock");
    let capability = root.path().join("operator-capability");
    let registry = Arc::new(super::ControllerRegistry::default());
    let server = super::ControllerSocket::bind(&path, &capability, registry.clone())
        .await
        .unwrap();
    let token = std::fs::read_to_string(&capability).unwrap();
    let task = tokio::spawn(server.serve());
    let mut stream = UnixStream::connect(&path).await.unwrap();
    stream
        .write_all(format!("{}\n", json!({"v":1,"type":"attach","capability":token})).as_bytes())
        .await
        .unwrap();
    let mut line = String::new();
    let mut reader = BufReader::new(&mut stream);
    reader.read_line(&mut line).await.unwrap();
    let attached: Value = serde_json::from_str(&line).unwrap();
    let id = attached["controller_id"].as_str().unwrap().to_owned();
    let dispatcher = registry.clone();
    let controller = id.clone();
    let pending = tokio::spawn(async move {
        dispatcher
            .dispatch(&controller, b"{\"v\":1,\"type\":\"read_session\"}".to_vec())
            .await
    });
    line.clear();
    reader.read_line(&mut line).await.unwrap();
    assert_eq!(line.trim_end(), "{\"v\":1,\"type\":\"read_session\"}");
    drop(reader);
    stream
        .write_all(b"{\"v\":1,\"type\":\"error\",\"code\":\"stale_subject\"}\n")
        .await
        .unwrap();
    assert_eq!(
        pending.await.unwrap().unwrap(),
        b"{\"v\":1,\"type\":\"error\",\"code\":\"stale_subject\"}"
    );
    drop(stream);
    tokio::time::timeout(std::time::Duration::from_secs(2), async {
        while registry.contains(&id) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    assert!(registry.dispatch(&id, b"{}".to_vec()).await.is_err());
    task.abort();
    let _ = task.await;
}

fn assert_settings(page: &Value, request: &super::super::Request) {
    let mut with_settings = page.clone();
    with_settings["settings"] = json!({"model":"Model A","effort":"High","mode":"Full access"});
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&with_settings).unwrap(), request)
            .unwrap(),
        with_settings
    );
    for settings in [
        json!({"model":"A","effort":"High","mode":"Full access","private":"secret"}),
        json!({"model":"x".repeat(257),"effort":"High","mode":"Full access"}),
        json!({"model":"A\nB","effort":"High","mode":"Full access"}),
        json!({"model":"A","effort":true,"mode":"Full access"}),
    ] {
        let mut invalid = page.clone();
        invalid["settings"] = settings;
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&invalid).unwrap(), request),
            Err(super::Refusal::Unavailable)
        );
    }
}

#[test]
fn setting_choices_are_bounded_ordered_and_bound_to_the_reviewed_revision() {
    let request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
        "action":12, "payload":"01", "payload_hash":"07".repeat(32),
        "operation_id":"03".repeat(16), "expected_revision":7, "interaction":1, "signature":"3006020101020101"
    })).unwrap();
    let page = json!({"v":1,"type":"session_settings","controller_id":request.controller_id,
        "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":7,
        "options":[{"category":"model","name":"Model","choices":["A","B"],"selected":1},
            {"category":"thought_level","name":"Effort","choices":["High"],"selected":1}]});
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request),
        Ok(page.clone())
    );
    let mut with_turn = page.clone();
    with_turn["turn"] =
        json!({"id":"ab".repeat(16),"settings":{"model":"A","effort":"High","mode":"Full access"}});
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&with_turn).unwrap(), &request),
        Ok(with_turn.clone())
    );
    with_turn["turn"]["id"] = json!("00".repeat(16));
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&with_turn).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
    for invalid in [
        json!({"revision":8}),
        json!({"options":[{"category":"other","name":"Hidden","choices":["A"],"selected":1}]}),
        json!({"options":[{"category":"model","name":"M","choices":["A","A"],"selected":1}]}),
        json!({"options":[{"category":"model","name":"M","choices":["A"],"selected":2}]}),
        json!({"options":[{"category":"model","name":"M","choices":["x".repeat(257)],"selected":1}]}),
        json!({"options":[{"category":"thought_level","name":"E","choices":["A"],"selected":1},
            {"category":"model","name":"M","choices":["A"],"selected":1}]}),
    ] {
        let mut changed = page.clone();
        for (key, value) in invalid.as_object().unwrap() {
            changed[key] = value.clone();
        }
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&changed).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
    }
}

#[test]
fn setting_requests_require_exact_nonzero_targets_revision_and_indices() {
    use super::super::{PhoneControlError, validate_setting_request_shape};
    let mut request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
        "action":12, "payload":"01", "payload_hash":"07".repeat(32),
        "operation_id":"03".repeat(16), "expected_revision":7, "interaction":0, "signature":"3006020101020101"
    })).unwrap();
    assert_eq!(validate_setting_request_shape(&request), Ok(()));
    request.action = 13;
    request.interaction = 1;
    request.payload = "010132".into();
    assert_eq!(validate_setting_request_shape(&request), Ok(()));
    for payload in ["010000", "01010100", "010133", "010401"] {
        request.payload = payload.into();
        assert_eq!(
            validate_setting_request_shape(&request),
            Err(PhoneControlError::Malformed)
        );
    }
    request.payload = "010101".into();
    request.expected_revision = 0;
    assert_eq!(
        validate_setting_request_shape(&request),
        Err(PhoneControlError::Malformed)
    );
    request.expected_revision = 7;
    request.interaction = 0;
    assert_eq!(
        validate_setting_request_shape(&request),
        Err(PhoneControlError::Malformed)
    );
    request.interaction = 1;
    request.subject_id = "00".repeat(16);
    assert_eq!(
        validate_setting_request_shape(&request),
        Err(PhoneControlError::Malformed)
    );
}

#[test]
fn session_page_accepts_only_a_well_formed_active_stop_target() {
    let request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
        "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
        "operation_id":"03".repeat(16), "expected_revision":0, "interaction":1, "signature":"3006020101020101"
    })).unwrap();
    let mut page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request.controller_id,
        "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"running",
        "stop_turn_id":"aa".repeat(16),"entries":[],"next_before":0,"complete":true,
        "source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
        page
    );
    page["stop_turn_id"] = json!("not-a-turn");
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
    page["stop_turn_id"] = json!("aa".repeat(16));
    page["status"] = json!("ready");
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
}

#[test]
fn queue_view_is_closed_bounded_and_retains_owner_states() {
    let request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
        "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
        "operation_id":"03".repeat(16), "expected_revision":0, "interaction":1, "signature":"3006020101020101"
    })).unwrap();
    let entry = json!({"id":"11".repeat(16),"text":"waiting","truncated":false});
    let queue = json!({"revision":4,"paused":true,"uncertain":false,"entries":[entry.clone()],
        "stop":{"target_turn_id":"44".repeat(16),"status":"unknown"},
        "active":{"entry":{"id":"22".repeat(16),"text":"active","truncated":false},"status":"dispatched"},
        "replacement":{"entry":{"id":"33".repeat(16),"text":"replacement","truncated":false},
            "status":"unsent","cancellation":"unknown","target_turn_id":"44".repeat(16),"phone_operation_id":"55".repeat(16)}});
    let mut page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request.controller_id,
        "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"prompting",
        "entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable",
            "archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
    page["queue"] = queue.clone();
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
        page
    );
    for invalid in [
        json!(null),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[entry.clone(), entry.clone()]}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":vec![entry.clone(); 21]}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[{"id":"11".repeat(16),"text":"x".repeat(513),"truncated":false}]}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[{"id":"11".repeat(16),"text":"visible","truncated":false,"prompt":"secret"}]}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[{"id":"11".repeat(16),"text":"shortened","truncated":true}]}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"active":{"entry":entry.clone(),"status":"completed"}}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"replacement":{"entry":entry.clone(),"status":"unsent","cancellation":"completed?"}}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"replacement":{"entry":entry.clone(),"status":"unsent","cancellation":"unknown","target_turn_id":"44".repeat(16)}}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"stop":{"target_turn_id":"bad","status":"unknown"}}),
        json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"stop":{"target_turn_id":"44".repeat(16),"status":"done"}}),
    ] {
        page["queue"] = invalid;
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
    }
}

#[test]
fn permission_view_is_closed_bounded_and_only_current_while_waiting() {
    let request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
        "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
        "operation_id":"03".repeat(16), "expected_revision":0, "interaction":1, "signature":"3006020101020101"
    })).unwrap();
    let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request.controller_id,
        "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"waiting_permission",
        "entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable",
            "redaction":"unknown","missing":false,"truncated":false},
        "current_permission":{"kind":"other","title":"Edit file","options":["Allow once","Reject"],"incomplete":false}});
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
        page
    );
    for invalid in [
        json!({"kind":"other","title":"Edit file","options":["Allow"],"incomplete":false,"raw_input":{}}),
        json!({"kind":"other","title":"Edit file","options":vec!["x"; 51],"incomplete":false}),
        json!({"kind":"other","title":"x".repeat(8193),"options":["Allow"],"incomplete":false}),
        json!({"kind":"other","title":"Edit file","options":["x".repeat(8192),"y".repeat(8192),"z"],"incomplete":false}),
        json!({"kind":"other","title":"Edit file","options":[],"incomplete":true}),
        json!(null),
    ] {
        let mut bad = page.clone();
        bad["current_permission"] = invalid;
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&bad).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
    }
    let facts: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-session-facts.json"
    ))
    .unwrap();
    let mut live = page.clone();
    live["project_path"] = json!(format!("/{}", "p".repeat(512)));
    live["context"] = facts["context"].clone();
    live["limits"] = facts["limits"].clone();
    live["current_permission"] = facts["permission"].clone();
    let validate =
        |page: &Value| super::validate_read_response(&serde_json::to_vec(page).unwrap(), &request);
    assert_eq!(validate(&live), Ok(live.clone()));
    for (path, value) in [
        ("/v", json!(4)),
        ("/project_path", json!("relative")),
        ("/context/size", json!(0)),
        ("/context/percent", json!(101)),
        ("/context/stale", json!(1)),
        ("/limits/status", json!("unlimited")),
        ("/limits/summary", json!("x".repeat(2049))),
        ("/current_permission/kind", json!("other")),
        ("/current_permission/command", json!("[]")),
        ("/current_permission/command", json!(r#"[" "]"#)),
        ("/current_permission/reason", json!(null)),
    ] {
        let mut bad = live.clone();
        *bad.pointer_mut(path).unwrap() = value;
        assert_eq!(validate(&bad), Err(super::Refusal::Unavailable));
    }
    live["current_permission"]
        .as_object_mut()
        .unwrap()
        .remove("command");
    assert_eq!(validate(&live), Err(super::Refusal::Unavailable));
    live["current_permission"]["incomplete"] = json!(true);
    live["complete"] = json!(false);
    assert_eq!(validate(&live), Ok(live.clone()));
    let mut stale = page;
    stale["status"] = json!("ready");
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&stale).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
}

#[test]
fn denial_requires_both_a_failed_status_and_a_short_reason() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../android/app/src/test/resources/phone-tool-denied.json"
    ))
    .unwrap();
    let valid = |value| {
        serde_json::from_value::<super::ReadEntry>(value)
            .is_ok_and(|entry| entry.valid_sequence() == Some(1))
    };
    assert!(valid(fixture.clone()));
    for (field, value) in [
        ("status", json!("completed")),
        ("status", json!("denied")),
        ("outcome", json!("unknown")),
        ("outcome", Value::Null),
        ("reason", Value::Null),
        ("reason", json!("  ")),
        ("reason", json!("two\nlines")),
        ("reason", json!("a".repeat(74))),
    ] {
        let mut bad = fixture.clone();
        bad[field] = value;
        assert!(!valid(bad));
    }
    for field in ["outcome", "reason"] {
        let mut bad = fixture.clone();
        bad.as_object_mut().unwrap().remove(field);
        assert!(!valid(bad));
    }
    let mut old = fixture;
    old.as_object_mut()
        .unwrap()
        .retain(|key, _| !matches!(key.as_str(), "outcome" | "reason"));
    assert!(valid(old));
}

#[test]
fn cancelled_tool_status_is_valid_in_history() {
    for (status, expected) in [("cancelled", Some(1)), ("bogus", None)] {
        let entry: super::ReadEntry = serde_json::from_value(json!({
            "kind":"tool","seq":1,"id":"t","title":"Read","status":status,
            "content":"","truncated":false
        }))
        .unwrap();
        assert_eq!(entry.valid_sequence(), expected);
    }
}

#[test]
fn current_interactions_are_closed_bounded_and_consistent_with_history() {
    let request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
        "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
        "operation_id":"03".repeat(16), "expected_revision":0, "interaction":1, "signature":"3006020101020101"
    })).unwrap();
    let question = json!({"kind":"question","seq":1,"request_id":"7","question":"Choose?",
        "options":[{"label":"Yes","description":"Proceed","preview":"preview"}],"mode":"plan","multi_select":true,"truncated":false});
    let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request.controller_id,
        "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"prompting",
        "entries":[question.clone()],"next_before":0,"complete":true,"source":{"replay":"not_applicable",
            "archive":"unavailable","redaction":"unknown","missing":false,"truncated":false},
        "current_interactions":{"entries":[question.clone()],"incomplete":false}});
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
        page
    );
    for invalid in [
        json!(null),
        json!({"entries":[question.clone()],"incomplete":false,"respond":"secret"}),
        json!({"entries":[],"incomplete":false}),
        json!({"entries":[question.clone(),question.clone()],"incomplete":false}),
        json!({"entries":[{"kind":"message","seq":2,"role":"assistant","text":"ordinary?","truncated":false}],"incomplete":false}),
        json!({"entries":[{"kind":"plan","seq":1,"request_id":"7","text":"wrong","truncated":false}],"incomplete":false}),
        json!({"entries":[question.clone()],"incomplete":true}),
        json!({"entries":vec![question.clone(); 51],"incomplete":false}),
        json!({"entries":[{"kind":"question","seq":1,"request_id":"7","question":"Choose?","options":[],"mode":"unsupported","multi_select":false,"truncated":false}],"incomplete":false}),
    ] {
        let mut bad = page.clone();
        bad["current_interactions"] = invalid;
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&bad).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
    }
}

#[test]
fn a_page_reset_time_needs_a_usage_limit() {
    let request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
        "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
        "operation_id":"03".repeat(16), "expected_revision":12, "interaction":0, "signature":"3006020101020101"
    })).unwrap();
    let accepts = |failure: &str, resets_at: Value| {
        let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request.controller_id,
            "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":12,"status":"ready",
            "failure":failure,"failure_resets_at":resets_at,"entries":[],"next_before":0,"complete":false,
            "source":{"replay":"not_applicable","archive":"unavailable","redaction":"present","missing":false,"truncated":false}});
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).is_ok()
    };
    assert!(accepts("usage_limit", json!(1_798_300_800)));
    assert!(!accepts("error", json!(1_798_300_800)));
    for bad in [
        json!(0),
        json!("soon"),
        json!(253_402_300_800_u64),
        Value::Null,
    ] {
        assert!(!accepts("usage_limit", bad));
    }
}

#[test]
fn answer_seen_requires_the_current_intact_assistant_and_correlated_ack() {
    use super::Refusal;
    let mut request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
        "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
        "operation_id":"03".repeat(16), "expected_revision":12, "interaction":0, "signature":"3006020101020101"
    })).unwrap();
    let turn = "af".repeat(16);
    let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request.controller_id,
        "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":12,"status":"ready",
        "failure":"usage_limit","unread_turn_id":turn,"answer_seq":4,
        "entries":[{"kind":"message","seq":4,"role":"assistant","text":"A","truncated":false}],
        "next_before":0,"complete":false,"source":{"replay":"not_applicable","archive":"unavailable",
            "redaction":"present","missing":false,"truncated":false}});
    let validate = |value: &Value, req: &super::super::Request| {
        super::validate_read_response(&serde_json::to_vec(value).unwrap(), req)
    };
    assert_eq!(validate(&page, &request), Ok(page.clone()));
    let mut exchange = page.clone();
    exchange["next_before"] = json!(3);
    exchange["exchange_user"] =
        json!({"kind":"message","seq":1,"role":"user","text":"check","truncated":false});
    exchange["entries"].as_array_mut().unwrap().insert(
        0,
        json!({"kind":"thinking","seq":3,"text":"notes","truncated":false}),
    );
    assert_eq!(validate(&exchange, &request), Ok(exchange.clone()));
    for (path, value) in [
        ("/v", json!(3)),
        ("/answer_seq", json!(3)),
        ("/exchange_user/role", json!("assistant")),
        ("/exchange_user/seq", json!(3)),
        ("/entries/0/text", json!("a".repeat(8193))),
        ("/entries/0/truncated", json!(true)),
    ] {
        let mut bad = exchange.clone();
        *bad.pointer_mut(path).unwrap() = value;
        assert_eq!(
            validate(&bad, &request),
            Err(Refusal::Unavailable),
            "{path}"
        );
    }
    exchange["entries"][0]["role"] = json!("assistant");
    assert_eq!(validate(&exchange, &request), Err(Refusal::Unavailable));

    for (path, value) in [
        ("/v", json!(2)),
        ("/v", json!(3)),
        ("/unread_turn_id", json!(null)),
        ("/unread_turn_id", json!("00".repeat(16))),
        ("/failure", json!("limit")),
        ("/answer_seq", json!(3)),
        ("/answer_seq", json!(0)),
        ("/entries/0/role", json!("user")),
        ("/entries/0/truncated", json!(true)),
        ("/entries/0/text", json!("")),
    ] {
        let mut bad = page.clone();
        *bad.pointer_mut(path).unwrap() = value;
        assert_eq!(
            validate(&bad, &request),
            Err(Refusal::Unavailable),
            "{path}"
        );
    }
    // Session-wide source gaps do not make a live answer unreadable.
    let mut resumed = page.clone();
    resumed["source"]["missing"] = json!(true);
    resumed["source"]["replay"] = json!("unverified");
    assert_eq!(validate(&resumed, &request), Ok(resumed.clone()));
    request.payload = "000000000000000a0032".into();
    assert_eq!(validate(&page, &request), Err(Refusal::Unavailable));
    let ack = json!({"v":1,"type":"answer_seen","controller_id":request.controller_id,
        "subject_id":request.subject_id,"operation_id":request.operation_id,"turn_id":turn,"revision":13});
    assert_eq!(validate(&ack, &request), Err(Refusal::Unavailable));
    request.action = 89;
    request.payload = format!("01{turn}");
    assert_eq!(validate(&ack, &request), Ok(ack.clone()));
    for key in [
        "operation_id",
        "subject_id",
        "controller_id",
        "turn_id",
        "extra",
        "revision",
        "v",
    ] {
        let mut bad = ack.clone();
        bad[key] = if matches!(key, "revision" | "v") {
            json!(12)
        } else {
            json!("aa".repeat(16))
        };
        assert_eq!(validate(&bad, &request), Err(Refusal::Unavailable), "{key}");
    }
}

#[test]
fn controller_reply_must_be_closed_bounded_and_match_the_signed_request() {
    let controller = "01".repeat(16);
    let subject = "02".repeat(16);
    let operation = "03".repeat(16);
    let request: super::super::Request = serde_json::from_value(json!({
        "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
        "receiver_identity":"06".repeat(32), "controller_id":controller, "subject_id":subject,
        "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
        "operation_id":operation, "expected_revision":0, "interaction":1, "signature":"3006020101020101"
    })).unwrap();
    let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request.controller_id,
        "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"ready",
        "entries":[{"kind":"message","seq":1,"role":"assistant","text":"hello","truncated":false}],
        "next_before":0,"complete":false,"source":{"replay":"unverified","archive":"unavailable",
            "redaction":"present","missing":true,"truncated":false}});
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
        page
    );
    assert_settings(&page, &request);
    let mut older_request = request.clone();
    older_request.payload = "000000000000000a0032".into();
    older_request.expected_revision = 1;
    let mut skipped = page.clone();
    skipped["entries"] = json!([]);
    skipped["next_before"] = json!(9);
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&skipped).unwrap(), &older_request)
            .unwrap(),
        skipped
    );
    skipped["entries"] =
        json!([{"kind":"message","seq":9,"role":"user","text":"visible","truncated":false}]);
    skipped["next_before"] = json!(8);
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&skipped).unwrap(), &older_request)
            .unwrap(),
        skipped
    );
    skipped["entries"] = json!([]);
    skipped["next_before"] = json!(10);
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&skipped).unwrap(), &older_request),
        Err(super::Refusal::Unavailable)
    );
    let mut wrong = page.clone();
    wrong["subject_id"] = json!("08".repeat(16));
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
    wrong = page.clone();
    wrong["entries"][0]["secret"] = json!("not a field");
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
    wrong = page.clone();
    wrong["source"]["redaction"] = json!("unknown-mode");
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
    wrong = page.clone();
    wrong["source"]["private"] = json!(true);
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
    wrong = page.clone();
    wrong["complete"] = json!(true);
    assert_eq!(
        super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
        Err(super::Refusal::Unavailable)
    );
    let duplicate = page
        .to_string()
        .replace("\"revision\":1", "\"revision\":1,\"revision\":1");
    assert_eq!(
        super::validate_read_response(duplicate.as_bytes(), &request),
        Err(super::Refusal::Unavailable)
    );
    assert_eq!(
        super::validate_read_response(
            br#"{"v":1,"type":"error","code":"stale_subject"}"#,
            &request
        ),
        Err(super::Refusal::StaleSubject)
    );
}

#[test]
fn socket_lock_is_explicitly_released_with_a_cloned_descriptor_open() -> std::io::Result<()> {
    crate::phone_control::isolated_socket_rebind(check_socket_rebind())
}

#[expect(
    clippy::used_underscore_binding,
    reason = "The test retains the socket lock descriptor to prove explicit unlock."
)]
async fn check_socket_rebind() {
    use std::os::fd::AsFd;

    let root = tempfile::tempdir().unwrap();
    let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
    let authority =
        Arc::new(Authority::open(&root.path().join("grants/state"), &"01".repeat(32)).unwrap());
    let path = root.path().join("operator.sock");
    let capability = root.path().join("operator-capability");
    let bind = || {
        super::AdminSocket::bind(
            &path,
            &capability,
            authority.clone(),
            pairing.clone(),
            Arc::new(super::ControllerRegistry::test_admin()),
        )
    };
    let first = bind().await.unwrap();
    let cloned = first.socket._lock.0.try_clone().unwrap();
    // Model the two descriptors inherited by a child before exec.
    let listener = first.socket.listener.as_fd().try_clone_to_owned().unwrap();
    drop(first);
    let error = bind()
        .await
        .err()
        .expect("duplicate keeps the listener live");
    assert_eq!(error.kind(), std::io::ErrorKind::AddrInUse);
    assert_eq!(error.to_string(), "phone-control socket is live");

    drop(listener);
    let second = bind().await.unwrap();
    drop(second);
    drop(cloned);
}
