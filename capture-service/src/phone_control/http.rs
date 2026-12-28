//! Private HTTP wire boundary for phone-control requests.

use std::{path::PathBuf, sync::Arc, time::Instant};

use axum::{
    Json, Router,
    body::Bytes,
    extract::{DefaultBodyLimit, State, rejection::BytesRejection},
    http::{HeaderMap, StatusCode, Uri, header},
    routing::{post, put},
};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::{
    ActionEvidence, ActionEvidenceError, ActionEvidenceStore, ActionOutcome, MAX_FRAME,
    MAX_INTEGER, Proof, Request, fixed, valid_string,
};
use super::{
    authority::{Authority, EnrollmentStatus, History, Lease, ReadPermit, Refusal},
    socket::{ControllerRegistry, validate_read_response},
};
use crate::{PairingRegistry, hex::lower_hex, time::now_ms};

#[path = "http_send.rs"]
mod send;
#[path = "http_voice_upload.rs"]
mod voice_upload;

#[cfg(test)]
#[path = "http_attention_tests.rs"]
mod attention_tests;
#[cfg(test)]
#[path = "http_cleanup_tests.rs"]
mod cleanup_tests;
#[cfg(test)]
#[path = "http_create_tests.rs"]
mod create_tests;
#[cfg(test)]
#[path = "http_interaction_tests.rs"]
mod interaction_tests;
#[cfg(test)]
#[path = "http_permission_tests.rs"]
mod permission_tests;
#[cfg(test)]
#[path = "http_queue_tests.rs"]
mod queue_tests;
#[cfg(test)]
#[path = "http_roster_tests.rs"]
mod roster_tests;
#[cfg(test)]
#[path = "http_selection_tests.rs"]
mod selection_tests;
#[cfg(test)]
#[path = "http_send_tests.rs"]
mod send_tests;
#[cfg(test)]
#[path = "http_setting_write_tests.rs"]
mod setting_write_tests;
#[cfg(test)]
#[path = "http_settings_tests.rs"]
mod settings_tests;
#[cfg(test)]
#[path = "http_voice_job_tests.rs"]
mod voice_job_tests;
#[cfg(test)]
#[path = "http_voice_tests.rs"]
mod voice_tests;

#[derive(Clone)]
struct HttpState {
    authority: Arc<Authority>,
    pairing: Arc<PairingRegistry>,
    controllers: Arc<ControllerRegistry>,
    evidence: Arc<Result<ActionEvidenceStore, ActionEvidenceError>>,
    attention: Option<crate::AttentionStore>,
    voice_root: Option<PathBuf>,
    voice_transcription_enabled: bool,
}

pub(super) fn router(
    authority: Arc<Authority>,
    pairing: Arc<PairingRegistry>,
    controllers: Arc<ControllerRegistry>,
    evidence: Arc<Result<ActionEvidenceStore, ActionEvidenceError>>,
    attention: Option<crate::AttentionStore>,
    voice_root: Option<PathBuf>,
    voice_transcription_enabled: bool,
) -> Router {
    Router::new()
        .route("/v1/phone-control/enrollment/offer", post(handle))
        .route("/v1/phone-control/enrollment/submit", post(handle))
        .route("/v1/phone-control/enrollment/status", post(handle))
        .route("/v1/phone-control/challenge", post(handle))
        .route("/v1/phone-control/unlock", post(handle))
        .route("/v1/phone-control/end", post(handle))
        .route("/v1/phone-control/request", post(handle))
        .route("/v1/phone-control/voice", put(voice_upload::upload))
        .layer(DefaultBodyLimit::max(MAX_FRAME))
        .with_state(HttpState {
            authority,
            pairing,
            controllers,
            evidence,
            attention,
            voice_root,
            voice_transcription_enabled,
        })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {
    #[serde(rename = "v")]
    _version: u64,
    #[serde(rename = "type")]
    _kind: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Submit {
    #[serde(rename = "v")]
    _version: u64,
    #[serde(rename = "type")]
    _kind: String,
    enrollment_id: String,
    matching_code: String,
    enrolled_key: String,
    read_key: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Status {
    #[serde(rename = "v")]
    _version: u64,
    #[serde(rename = "type")]
    _kind: String,
    enrollment_id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChallengeRequest {
    #[serde(rename = "v")]
    _version: u64,
    #[serde(rename = "type")]
    _kind: String,
    grant_id: String,
    grant_revision: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UnlockRequest {
    #[serde(rename = "v")]
    _version: u64,
    #[serde(rename = "type")]
    _kind: String,
    proof: Proof,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EndPeriodRequest {
    #[serde(rename = "v")]
    _version: u64,
    #[serde(rename = "type")]
    _kind: String,
    grant_id: String,
    grant_revision: u64,
    period_id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SignedRequest {
    #[serde(rename = "v")]
    _version: u64,
    #[serde(rename = "type")]
    _kind: String,
    request: Request,
}

enum Started {
    Response(Value),
    Unlock {
        device: String,
        proof: Box<Proof>,
        lease: Lease,
    },
    Send {
        permit: Box<ReadPermit>,
        request: Box<Request>,
    },
    Read {
        permit: Box<ReadPermit>,
        request: Box<Request>,
    },
}

fn decode<T: DeserializeOwned>(body: &[u8], kind: &str) -> Result<T, Refusal> {
    let value: Value = serde_json::from_slice(body).map_err(|_| Refusal::Malformed)?;
    match value.get("v").and_then(Value::as_u64) {
        Some(version) if version > MAX_INTEGER => return Err(Refusal::Malformed),
        Some(version) if version == if kind == "enrollment_status" { 2 } else { 1 } => {}
        Some(_) => return Err(Refusal::Unsupported),
        None => return Err(Refusal::Malformed),
    }
    match value.get("type").and_then(Value::as_str) {
        Some(actual) if !valid_string(actual) => return Err(Refusal::Malformed),
        Some(actual) if actual == kind => {}
        Some(_) => return Err(Refusal::Unsupported),
        None => return Err(Refusal::Malformed),
    }
    serde_json::from_slice(body).map_err(|_| Refusal::Malformed)
}

async fn handle(
    State(state): State<HttpState>,
    uri: Uri,
    headers: HeaderMap,
    body: Result<Bytes, BytesRejection>,
) -> (StatusCode, Json<Value>) {
    let credential = headers
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.strip_prefix("Bearer "))
        .filter(|value| !value.is_empty())
        .map(str::to_owned);
    let Some(credential) = credential else {
        return outcome(Err(Refusal::Unauthenticated));
    };
    let body = match body {
        Ok(body) if body.len() <= MAX_FRAME => body,
        _ => return outcome(Err(Refusal::Malformed)),
    };
    let path = uri.path().to_owned();
    // Finish or reject an admitted read even if the HTTP peer disconnects.
    let result = tokio::spawn(process_http(state, credential, path, body))
        .await
        .unwrap_or(Err(Refusal::Unavailable));
    outcome(result)
}

async fn process_http(
    state: HttpState,
    credential: String,
    path: String,
    body: Bytes,
) -> Result<Value, Refusal> {
    let initial_state = state.clone();
    let initial_credential = credential.clone();
    let started = tokio::task::spawn_blocking(move || {
        begin_http(&initial_state, &initial_credential, &path, &body)
    })
    .await
    .unwrap_or(Err(Refusal::Unavailable));
    match started {
        Ok(Started::Response(value)) => Ok(value),
        Ok(Started::Unlock {
            device,
            proof,
            lease,
        }) => finish_unlock(state, credential, device, *proof, lease).await,
        Ok(Started::Send { permit, request }) => {
            send::finish_send(state, credential, *permit, *request).await
        }
        Ok(Started::Read { permit, request }) => {
            match request.action {
                84 | 85 => return finish_voice_mutation(state, credential, *permit).await,
                81 | 82 => return finish_voice(state, credential, *permit).await,
                48 => return finish_discovery(state, credential, *permit, *request).await,
                50 => return finish_selection(state, credential, *permit, &request).await,
                _ => {}
            }
            let response = match state
                .controllers
                .dispatch(&request.controller_id, permit.frame.clone())
                .await
            {
                Ok(bytes) if request.action == 89 => {
                    confirm_answer_seen(&state, &credential, &permit, &request, &bytes).await
                }
                Ok(bytes) if request.action == 49 => {
                    super::discovery::validate_session_list(&bytes, &request)
                }
                Ok(bytes) => validate_read_response(&bytes, &request),
                Err(error) => Err(error),
            };
            let success = response.is_ok();
            let controllers = state.controllers.clone();
            let controller_id = request.controller_id.clone();
            let session_page = matches!(request.action, 1 | 49);
            let checked = tokio::task::spawn_blocking(move || {
                // Read authority never depends on write readiness. Advertise only
                // this controller and grant, even when another editor can act.
                let operate = success
                    && session_page
                    && permit.operate_sessions
                    && ensure_send_ready(&state, &controller_id).is_ok();
                state.authority.finish_read_delivery(
                    &permit,
                    success,
                    &state.pairing,
                    &credential,
                    || controllers.contains(&controller_id),
                )?;
                Ok(operate)
            })
            .await
            .unwrap_or(Err(Refusal::Unavailable));
            match (checked, response) {
                (Ok(operate), Ok(mut page)) if session_page => {
                    if request.action == 49 {
                        page["v"] = json!(4);
                    }
                    page["operate_sessions"] = json!(operate);
                    if serde_json::to_vec(&page)
                        .map_err(|_| Refusal::Unavailable)?
                        .len()
                        > MAX_FRAME
                    {
                        return Err(Refusal::Unavailable);
                    }
                    Ok(page)
                }
                (Ok(_), result) => result,
                (Err(Refusal::Unavailable), Err(error)) | (Err(error), _) => Err(error),
            }
        }
        Err(error) => Err(error),
    }
}

async fn confirm_answer_seen(
    state: &HttpState,
    credential: &str,
    permit: &ReadPermit,
    request: &Request,
    prepared: &[u8],
) -> Result<Value, Refusal> {
    super::socket::validate_answer_preparation(prepared, request)?;
    let checked = state.clone();
    let credential = credential.to_owned();
    let permit = permit.clone();
    let controller = request.controller_id.clone();
    tokio::task::spawn_blocking(move || {
        checked
            .authority
            .confirm_answer_seen(&permit, &checked.pairing, &credential, || {
                checked.controllers.contains(&controller)
            })
    })
    .await
    .map_err(|_| Refusal::Unavailable)??;
    let confirm = json!({"v":1,"type":"confirm_answer_seen","controller_id":request.controller_id,
        "operation_id":request.operation_id});
    let bytes = state
        .controllers
        .dispatch(
            &request.controller_id,
            serde_json::to_vec(&confirm).map_err(|_| Refusal::Unavailable)?,
        )
        .await?;
    validate_read_response(&bytes, request)
}

async fn finish_selection(
    state: HttpState,
    credential: String,
    permit: ReadPermit,
    request: &Request,
) -> Result<Value, Refusal> {
    let response = state
        .controllers
        .dispatch(&request.controller_id, permit.frame.clone())
        .await;
    let controller = request.controller_id.clone();
    tokio::task::spawn_blocking(move || {
        let operate = response.is_ok()
            && permit.operate_sessions
            && ensure_send_ready(&state, &controller).is_ok();
        state.authority.finish_selection(
            &permit,
            &state.pairing,
            &credential,
            &state.controllers,
            operate,
            response,
        )
    })
    .await
    .unwrap_or(Err(Refusal::Unavailable))
}

fn begin_unlock(state: &HttpState, device: String, body: &[u8]) -> Result<Started, Refusal> {
    let request: UnlockRequest = decode(body, "unlock")?;
    let (role, _) = state.authority.validate_unlock(&device, &request.proof)?;
    let unlock = || {
        state
            .authority
            .unlock(&device, &request.proof, Instant::now(), now_ms())
    };
    let lease = if role == super::KeyRole::Read {
        // Read renewal must neither fence acting work nor depend on a write gate.
        unlock()?
    } else {
        state.controllers.replace_period_if(
            || {
                state
                    .authority
                    .validate_unlock(&device, &request.proof)
                    .map(|(_, replace)| replace)
            },
            unlock,
        )?
    };
    Ok(Started::Unlock {
        device,
        proof: Box::new(request.proof),
        lease,
    })
}

fn end_period(state: &HttpState, device: &str, body: &[u8]) -> Result<Started, Refusal> {
    let request: EndPeriodRequest = decode(body, "end")?;
    fixed::<16>(&request.grant_id).map_err(|_| Refusal::Malformed)?;
    fixed::<16>(&request.period_id).map_err(|_| Refusal::Malformed)?;
    if request.grant_revision == 0 || request.grant_revision > MAX_INTEGER {
        return Err(Refusal::Malformed);
    }
    // The same exclusion/cutoff used for Act replacement also fences explicit end.
    // The paired device can only relinquish its own exact period, never grant authority.
    let check = || {
        state.authority.validate_end(
            device,
            &request.grant_id,
            request.grant_revision,
            &request.period_id,
        )
    };
    state.controllers.replace_period_if(
        || check().map(|()| true),
        || {
            state.authority.end_act_period(
                device,
                &request.grant_id,
                request.grant_revision,
                &request.period_id,
            )
        },
    )?;
    Ok(Started::Response(
        json!({"v":1,"type":"ended","period_id":request.period_id}),
    ))
}

// begin_read validated the signed variant and reference bytes. Release both
// stores before finish_read_delivery takes authority then pairing.
fn notification_reply(
    state: &HttpState,
    device: &str,
    request: &Request,
) -> Result<Value, Refusal> {
    let references = &request.payload[2..];
    if request.interaction == 0 {
        let snapshot = state
            .attention
            .as_ref()
            .ok_or(Refusal::Unavailable)?
            .snapshot()
            .map_err(|_| Refusal::Unavailable)?;
        let cleared = state
            .pairing
            .cleared_notifications(device, references, &snapshot, now_ms())
            .map_err(|_| Refusal::Unavailable)?;
        return Ok(
            json!({"v":1,"type":"notification_check","request_id":request.operation_id,"cleared":cleared}),
        );
    }
    let target = state
        .pairing
        .notification_target(device, request.expected_revision, references, now_ms())
        .map_err(|_| Refusal::Unavailable)?
        .ok_or(Refusal::StaleSubject)?;
    Ok(json!({"v":1,"type":"notification_target",
        "request_id":request.operation_id,"controller_id":target.controller_id,
        "subject_id":target.subject_id}))
}

fn begin_http(
    state: &HttpState,
    credential: &str,
    path: &str,
    body: &[u8],
) -> Result<Started, Refusal> {
    let device = state
        .pairing
        .authenticate_device(credential)
        .map_err(|_| Refusal::Unavailable)?
        .ok_or(Refusal::Unauthenticated)?;
    if path == "/v1/phone-control/unlock" {
        return begin_unlock(state, device, body);
    }
    if path == "/v1/phone-control/end" {
        return end_period(state, &device, body);
    }
    if path == "/v1/phone-control/request" {
        let signed: SignedRequest = decode(body, "request")?;
        if matches!(signed.request.action, 3..=11 | 13 | 14 | 51) {
            let permit = state
                .authority
                .begin_read(&device, &signed.request, Instant::now())?;
            if let Err(error) = ensure_send_ready(state, &signed.request.controller_id) {
                state.authority.discard_voice_permit(&permit)?;
                return Err(error);
            }
            return Ok(Started::Send {
                permit: Box::new(permit),
                request: Box::new(signed.request),
            });
        }
        if signed.request.action == 2 {
            let store = state
                .evidence
                .as_ref()
                .as_ref()
                .map_err(|_| Refusal::Unavailable)?;
            let mut history =
                state
                    .authority
                    .read_history(store, &device, &signed.request, Instant::now())?;
            send::refresh_history(store, &mut history)?;
            state.authority.confirm_history(
                &device,
                &signed.request,
                &history,
                &state.pairing,
                credential,
            )?;
            return Ok(Started::Response(history_response(
                &history,
                &signed.request.operation_id,
            )));
        }
        if signed.request.action == 85 && !state.voice_transcription_enabled {
            return Err(Refusal::Unsupported);
        }
        if matches!(
            signed.request.action,
            1 | 12 | 48 | 49 | 50 | 81 | 82 | 84 | 85 | 89 | 90
        ) {
            let permit = state
                .authority
                .begin_read(&device, &signed.request, Instant::now())?;
            if signed.request.action == 90 {
                let result = notification_reply(state, &device, &signed.request);
                state.authority.finish_read_delivery(
                    &permit,
                    result.is_ok(),
                    &state.pairing,
                    credential,
                    || !matches!(result, Err(Refusal::StaleSubject)),
                )?;
                return result.map(Started::Response);
            }
            return Ok(Started::Read {
                permit: Box::new(permit),
                request: Box::new(signed.request),
            });
        }
    }
    process(&state.authority, &device, path, body).map(Started::Response)
}

fn ensure_send_ready(state: &HttpState, controller_id: &str) -> Result<(), Refusal> {
    if !state.controllers.write_capable(controller_id) {
        return Err(if state.controllers.contains(controller_id) {
            Refusal::Unsupported
        } else {
            Refusal::StaleSubject
        });
    }
    let store = state
        .evidence
        .as_ref()
        .as_ref()
        .map_err(|_| Refusal::Unavailable)?;
    super::personal_startup::check_archive_health(
        store,
        state.authority.receiver_identity(),
        &state.pairing,
    )
    .map_err(|_| Refusal::Unavailable)
}

async fn finish_unlock(
    state: HttpState,
    credential: String,
    device: String,
    proof: Proof,
    lease: Lease,
) -> Result<Value, Refusal> {
    let initial_state = state.clone();
    let initial_credential = credential.clone();
    let initial_device = device.clone();
    let initial_proof = proof.clone();
    let initial_period = lease.period_id.clone();
    let can_wait = tokio::task::spawn_blocking(move || {
        let allowed = initial_state.authority.send_capable(
            &initial_device,
            &initial_proof.grant_id,
            initial_proof.grant_revision,
            &initial_period,
            &initial_state.pairing,
            &initial_credential,
        )?;
        if !allowed {
            return Ok(false);
        }
        let healthy = initial_state.evidence.as_ref().as_ref().is_ok_and(|store| {
            super::personal_startup::check_archive_health(
                store,
                initial_state.authority.receiver_identity(),
                &initial_state.pairing,
            )
            .is_ok()
        });
        Ok::<_, Refusal>(healthy)
    })
    .await
    .map_err(|_| Refusal::Unavailable)??;
    if can_wait {
        state
            .controllers
            .wait_for_write_capable(std::time::Duration::from_secs(2))
            .await;
    }
    let check_state = state.clone();
    let check_credential = credential.clone();
    let check_device = device.clone();
    let check_proof = proof.clone();
    let check_period = lease.period_id.clone();
    let supported = tokio::task::spawn_blocking(move || {
        let authorized = || {
            check_state.authority.send_capable(
                &check_device,
                &check_proof.grant_id,
                check_proof.grant_revision,
                &check_period,
                &check_state.pairing,
                &check_credential,
            )
        };
        if !authorized()? || !check_state.controllers.any_write_capable() {
            return Ok(false);
        }
        let healthy = check_state.evidence.as_ref().as_ref().is_ok_and(|store| {
            super::personal_startup::check_archive_health(
                store,
                check_state.authority.receiver_identity(),
                &check_state.pairing,
            )
            .is_ok()
        });
        let allowed = authorized()?;
        Ok(healthy && allowed && check_state.controllers.any_write_capable())
    })
    .await
    .map_err(|_| Refusal::Unavailable)??;
    Ok(json!({"v":1,"type":"unlocked","grant_id":proof.grant_id,
        "grant_revision":proof.grant_revision,"period_id":lease.period_id,
        "idle_expires_at_ms":lease.idle_expires_at_ms,
        "absolute_expires_at_ms":lease.absolute_expires_at_ms,"send_supported":supported}))
}

async fn finish_voice_mutation(
    state: HttpState,
    credential: String,
    permit: ReadPermit,
) -> Result<Value, Refusal> {
    tokio::task::spawn_blocking(move || {
        let root = state.voice_root.ok_or(Refusal::Unsupported)?;
        let archive = crate::VoiceArchive::new(root).map_err(|_| Refusal::Unavailable)?;
        state
            .authority
            .finish_voice_mutation(&permit, &state.pairing, &credential, &archive)
    })
    .await
    .unwrap_or(Err(Refusal::Unavailable))
}

async fn finish_voice(
    state: HttpState,
    credential: String,
    permit: ReadPermit,
) -> Result<Value, Refusal> {
    tokio::task::spawn_blocking(move || {
        let root = state.voice_root.ok_or(Refusal::Unsupported)?;
        let archive = crate::VoiceArchive::new(root).map_err(|_| Refusal::Unavailable)?;
        state
            .authority
            .finish_voice_delivery(&permit, &state.pairing, &credential, &archive)
    })
    .await
    .unwrap_or(Err(Refusal::Unavailable))
}

async fn finish_discovery(
    state: HttpState,
    credential: String,
    permit: ReadPermit,
    request: Request,
) -> Result<Value, Refusal> {
    tokio::task::spawn_blocking(move || {
        let page = controller_page(&state.controllers, &request);
        state.authority.finish_read_delivery(
            &permit,
            page.is_ok(),
            &state.pairing,
            &credential,
            || {
                page.as_ref().map_or(true, |value| {
                    state
                        .controllers
                        .snapshot()
                        .is_ok_and(|current| value["roster_stamp"] == current.stamp)
                })
            },
        )?;
        page
    })
    .await
    .unwrap_or(Err(Refusal::Unavailable))
}

fn controller_page(controllers: &ControllerRegistry, request: &Request) -> Result<Value, Refusal> {
    let payload = fixed::<17>(&request.payload).map_err(|_| Refusal::Malformed)?;
    let after = lower_hex(&payload[..16]);
    let limit = usize::from(payload[16]);
    let mut snapshot = controllers.snapshot()?;
    if snapshot.state != "running" {
        snapshot.ids.clear();
    }
    let mut ids: Vec<_> = snapshot
        .ids
        .into_iter()
        .filter(|id| id > &after)
        .take(limit + 1)
        .collect();
    if ids.is_empty() && after != "00".repeat(16) {
        return Err(Refusal::StaleSubject);
    }
    let next = if ids.len() > limit {
        ids.pop();
        ids.last().cloned().ok_or(Refusal::Unavailable)?
    } else {
        String::new()
    };
    Ok(
        json!({"v":2,"type":"controller_list","operation_id":request.operation_id,
        "editor_state":snapshot.state,"roster_stamp":snapshot.stamp,
        "controllers":ids,"next_after":next}),
    )
}

fn pending_reply(id: &str, code: &str, act: &str, read: &str) -> Result<Value, Refusal> {
    let digest = |key| {
        fixed::<65>(key)
            .map(|point| lower_hex(&Sha256::digest(point)))
            .map_err(|_| Refusal::Unavailable)
    };
    Ok(
        json!({"v":2,"type":"enrollment_pending","enrollment_id":id,"matching_code":code,
        "enrolled_key_hash":digest(act)?, "read_key_hash":digest(read)?}),
    )
}

fn process(authority: &Authority, device: &str, path: &str, body: &[u8]) -> Result<Value, Refusal> {
    match path {
        "/v1/phone-control/enrollment/offer" => {
            let _: Empty = decode(body, "enrollment_offer")?;
            let EnrollmentStatus::Pending { offer, .. } =
                authority.enrollment(device, None, Instant::now())?
            else {
                return Err(Refusal::Unauthenticated);
            };
            Ok(
                json!({"v":1, "type":"enrollment_offer", "enrollment_id":offer.enrollment_id,
                "matching_code":offer.matching_code, "receiver_identity":authority.receiver_identity(),
                "expires_at_ms":offer.expires_at_ms}),
            )
        }
        "/v1/phone-control/enrollment/submit" => {
            let request: Submit = decode(body, "enrollment_submit")?;
            fixed::<16>(&request.enrollment_id).map_err(|_| Refusal::Malformed)?;
            authority.submit(
                device,
                &request.enrollment_id,
                &request.matching_code,
                &request.enrolled_key,
                &request.read_key,
                Instant::now(),
            )?;
            pending_reply(
                &request.enrollment_id,
                &request.matching_code,
                &request.enrolled_key,
                &request.read_key,
            )
        }
        "/v1/phone-control/enrollment/status" => {
            let request: Status = decode(body, "enrollment_status")?;
            fixed::<16>(&request.enrollment_id).map_err(|_| Refusal::Malformed)?;
            match authority.enrollment(device, Some(&request.enrollment_id), Instant::now())? {
                EnrollmentStatus::Pending {
                    offer,
                    enrolled_key: Some(act),
                    read_key: Some(read),
                } => pending_reply(&offer.enrollment_id, &offer.matching_code, &act, &read),
                EnrollmentStatus::Pending { .. } => Err(Refusal::Unauthenticated),
                EnrollmentStatus::Ended(reason) => Ok(json!({"v":2,"type":"enrollment_ended",
                    "enrollment_id":request.enrollment_id, "reason":reason})),
                EnrollmentStatus::Granted(grant) => {
                    let key = fixed::<65>(&grant.enrolled_key).map_err(|_| Refusal::Unavailable)?;
                    let read_key =
                        fixed::<65>(&grant.read_key).map_err(|_| Refusal::Unavailable)?;
                    Ok(
                        json!({"v":1,"type":"enrollment_granted", "enrollment_id":grant.enrollment_id,
                        "grant_id":grant.grant_id, "grant_revision":grant.grant_revision,
                        "enrolled_key_hash":lower_hex(&Sha256::digest(key)),
                        "read_key_hash":lower_hex(&Sha256::digest(read_key)), "receiver_identity":grant.receiver_identity}),
                    )
                }
            }
        }
        "/v1/phone-control/challenge" => {
            let request: ChallengeRequest = decode(body, "challenge")?;
            fixed::<16>(&request.grant_id).map_err(|_| Refusal::Malformed)?;
            if request.grant_revision == 0 || request.grant_revision > MAX_INTEGER {
                return Err(Refusal::Malformed);
            }
            let challenge = authority.challenge(
                device,
                &request.grant_id,
                request.grant_revision,
                Instant::now(),
                now_ms(),
            )?;
            Ok(
                json!({"v":1,"type":"challenge", "grant_id":challenge.grant_id,
                "grant_revision":challenge.grant_revision, "receiver_identity":challenge.receiver_identity,
                "challenge_id":challenge.challenge_id, "challenge":challenge.challenge, "expires_at_ms":challenge.expires_at_ms}),
            )
        }
        "/v1/phone-control/request" => {
            let _: SignedRequest = decode(body, "request")?;
            Err(Refusal::Unsupported)
        }
        _ => Err(Refusal::Unsupported),
    }
}

fn history_response(history: &History, request_id: &str) -> Value {
    match history {
        History::Excluded {
            operation_id,
            receiver,
            at_ms,
            evidence,
        } => json!({
            "v":2,"type":"action_excluded","request_id":request_id,
            "receiver_identity":receiver,"operation_id":operation_id,"at_ms":at_ms,"evidence":evidence}),
        History::Record(record) => json!({"v":2,"type":"action_history",
            "request_id":request_id,"record":history_record(record)}),
        History::Page { records, next } => json!({"v":2,"type":"action_history_page",
            "request_id":request_id,"records":records.iter().map(history_record).collect::<Vec<_>>(),
            "next_after":next.as_deref().unwrap_or("")}),
    }
}

pub(super) fn refresh_action_for_cleanup(
    store: &ActionEvidenceStore,
    operation_id: &str,
) -> Result<(), Refusal> {
    let record = store.lookup(operation_id).map_err(|error| match error {
        ActionEvidenceError::Malformed => Refusal::Malformed,
        _ => Refusal::Unavailable,
    })?;
    send::refresh_history(store, &mut History::Record(Box::new(record)))
}

fn history_record(record: &ActionEvidence) -> Value {
    let (accepted, dispatched, completed) = super::evidence::phase_evidence(record);
    let (state, evidence) = match &record.outcome {
        ActionOutcome::Unknown => ("unknown", ""),
        ActionOutcome::Interrupted { evidence } => ("interrupted", evidence.as_str()),
        ActionOutcome::Accepted { evidence } => ("accepted", evidence.as_str()),
        ActionOutcome::Queued { evidence } => ("queued", evidence.as_str()),
        ActionOutcome::Dispatched { evidence } => ("dispatched", evidence.as_str()),
        ActionOutcome::Completed { evidence } => ("completed", evidence.as_str()),
        ActionOutcome::Removed { evidence } => ("removed", evidence.as_str()),
        ActionOutcome::Rejected { evidence } => ("rejected", evidence.as_str()),
        ActionOutcome::FencedNoEffect { evidence } => ("fenced_no_effect", evidence.as_str()),
        ActionOutcome::DetailsRemoved => ("details_removed", ""),
    };
    let identity = &record.identity;
    let mut value = json!({"operation_id":identity.operation_id,
        "receiver_identity":identity.receiver_identity,"controller_id":identity.controller_id,
        "subject_id":identity.subject_id,"action":identity.action,"payload_hash":identity.payload_hash,
        "grant_id":identity.grant_id,"grant_revision":identity.grant_revision,"period_id":identity.period_id,
        "expected_revision":identity.expected_revision,"recorded_at_ms":identity.recorded_at_ms,
        "updated_at_ms":record.updated_at_ms,"state":state,"evidence":evidence,
        "accepted_evidence":accepted,"dispatched_evidence":dispatched,"completed_evidence":completed});
    if let Some(link) = &record.replacement {
        value["replacement"] = json!(link);
    }
    value
}

fn outcome(result: Result<Value, Refusal>) -> (StatusCode, Json<Value>) {
    match result {
        Ok(value) => (StatusCode::OK, Json(value)),
        Err(error) => {
            let (status, code) = match error {
                Refusal::Unauthenticated => (StatusCode::UNAUTHORIZED, "unauthenticated"),
                Refusal::Expired => (StatusCode::GONE, "expired"),
                Refusal::Revoked => (StatusCode::FORBIDDEN, "revoked"),
                Refusal::OutOfScope => (StatusCode::FORBIDDEN, "out_of_scope"),
                Refusal::StaleSubject => (StatusCode::GONE, "stale_subject"),
                Refusal::Malformed => (StatusCode::BAD_REQUEST, "malformed"),
                Refusal::Unsupported => (StatusCode::BAD_REQUEST, "unsupported"),
                Refusal::Unavailable => (StatusCode::SERVICE_UNAVAILABLE, "unavailable"),
            };
            (status, Json(json!({"v":1,"type":"error","code":code})))
        }
    }
}

#[cfg(test)]
#[path = "http_tests.rs"]
#[allow(
    clippy::expect_used,
    clippy::panic,
    clippy::unwrap_used,
    reason = "test fixtures and assertions"
)]
mod tests;
