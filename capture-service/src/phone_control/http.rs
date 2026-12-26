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
    attention_history_root: Option<PathBuf>,
    voice_root: Option<PathBuf>,
    voice_transcription_enabled: bool,
}

#[expect(
    clippy::too_many_arguments,
    reason = "The router receives its existing service state"
)]
pub(super) fn router(
    authority: Arc<Authority>,
    pairing: Arc<PairingRegistry>,
    controllers: Arc<ControllerRegistry>,
    evidence: Arc<Result<ActionEvidenceStore, ActionEvidenceError>>,
    attention: Option<crate::AttentionStore>,
    attention_history_root: Option<PathBuf>,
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
            attention_history_root,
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
                86 => return finish_attention_dismiss(state, credential, *permit).await,
                87 => return finish_recorded_attention_read(state, credential, *permit).await,
                88 => return finish_recorded_attention_seen(state, credential, *permit).await,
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
            1 | 12 | 48 | 49 | 50 | 81 | 82 | 84 | 85 | 86 | 87 | 88 | 89 | 90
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

async fn finish_attention_dismiss(
    state: HttpState,
    credential: String,
    permit: ReadPermit,
) -> Result<Value, Refusal> {
    tokio::task::spawn_blocking(move || {
        state.authority.dismiss_stopped_attention(
            &permit,
            &state.pairing,
            &credential,
            state.attention.as_ref(),
        )
    })
    .await
    .unwrap_or(Err(Refusal::Unavailable))
}

async fn finish_recorded_attention_read(
    state: HttpState,
    credential: String,
    permit: ReadPermit,
) -> Result<Value, Refusal> {
    tokio::task::spawn_blocking(move || {
        let Some(root) = state.attention_history_root.as_deref() else {
            state.authority.discard_voice_permit(&permit)?;
            return Err(Refusal::Unsupported);
        };
        let (snapshot, agents) = state.authority.prepare_recorded_attention(
            &permit,
            &state.pairing,
            &credential,
            state.attention.as_ref(),
        )?;
        let Ok(records) = super::attention_history::collect(root, &snapshot, &agents) else {
            state.authority.discard_voice_permit(&permit)?;
            return Err(Refusal::Unavailable);
        };
        state.authority.finish_recorded_attention(
            &permit,
            &state.pairing,
            &credential,
            state.attention.as_ref(),
            root,
            records,
        )
    })
    .await
    .unwrap_or(Err(Refusal::Unavailable))
}

async fn finish_recorded_attention_seen(
    state: HttpState,
    credential: String,
    permit: ReadPermit,
) -> Result<Value, Refusal> {
    tokio::task::spawn_blocking(move || {
        let Some(root) = state.attention_history_root.as_deref() else {
            state.authority.discard_voice_permit(&permit)?;
            return Err(Refusal::Unsupported);
        };
        state.authority.mark_recorded_attention_seen(
            &permit,
            &state.pairing,
            &credential,
            state.attention.as_ref(),
            root,
        )
    })
    .await
    .unwrap_or(Err(Refusal::Unavailable))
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
#[allow(
    clippy::expect_used,
    clippy::panic,
    clippy::unwrap_used,
    reason = "test fixtures and assertions"
)]
mod tests {
    use std::{sync::Arc, time::Instant};

    use aws_lc_rs::{
        rand::SystemRandom,
        signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair},
    };
    use axum::{
        body::Body,
        http::{Request, StatusCode},
    };
    use http_body_util::BodyExt;
    use serde_json::{Value, json};
    use sha2::{Digest, Sha256};
    use tower::ServiceExt;

    use super::super::{
        ActionIdentity, ActionOutcome, Service,
        authority::{Authority, Scope, StoredGrant},
        fixed, prefix,
    };
    use crate::{PairingRegistry, hex::lower_hex};

    #[test]
    fn enrollment_final_reason_is_short_lived_and_exact() {
        let root = tempfile::tempdir().unwrap();
        let authority = Authority::open(&root.path().join("grants"), &"01".repeat(32)).unwrap();
        let now = Instant::now();
        let id = authority.start("phone", now, 1000).unwrap().enrollment_id;
        authority.cancel("phone", &id, false).unwrap();
        let status = |device, id: &str| {
            super::process(
                &authority,
                device,
                "/v1/phone-control/enrollment/status",
                &serde_json::to_vec(&json!({"v":2,"type":"enrollment_status","enrollment_id":id}))
                    .unwrap(),
            )
        };
        for _ in 0..2 {
            assert_eq!(
                status("phone", &id),
                Ok(
                    json!({"v":2,"type":"enrollment_ended","enrollment_id":id,"reason":"cancelled"})
                )
            );
        }
        assert_eq!(status("other", &id), Err(super::Refusal::Unauthenticated));
        assert_eq!(
            status("phone", &"ab".repeat(16)),
            Err(super::Refusal::Unauthenticated)
        );
    }

    pub(super) fn unhex(text: &str) -> Vec<u8> {
        text.as_bytes()
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
            .collect()
    }

    pub(super) fn signed_unlock(fixture: &Value, challenge: &Value) -> Value {
        signed_unlock_for_key(fixture, challenge, false)
    }

    fn signed_unlock_for_key(fixture: &Value, challenge: &Value, read: bool) -> Value {
        let field = |name: &str| challenge[name].as_str().unwrap();
        let proof = if read { "read_proof" } else { "proof" };
        let enrolled_hash = fixture[proof]["enrolled_key_hash"].as_str().unwrap();
        let working_key = fixture["keys"]["working"]["sec1"].as_str().unwrap();
        let revision = challenge["grant_revision"].as_u64().unwrap();
        let mut bytes = prefix(1);
        bytes.extend(fixed::<16>(field("grant_id")).unwrap());
        bytes.extend(revision.to_be_bytes());
        bytes.extend(fixed::<32>(enrolled_hash).unwrap());
        bytes.extend(fixed::<32>(field("receiver_identity")).unwrap());
        bytes.extend(fixed::<16>(field("challenge_id")).unwrap());
        bytes.extend(fixed::<32>(field("challenge")).unwrap());
        bytes.extend(fixed::<65>(working_key).unwrap());
        let key = EcdsaKeyPair::from_pkcs8(
            &ECDSA_P256_SHA256_ASN1_SIGNING,
            &unhex(
                fixture["keys"][if read { "read" } else { "enrolled" }]["pkcs8"]
                    .as_str()
                    .unwrap(),
            ),
        )
        .unwrap();
        let signature = key.sign(&SystemRandom::new(), &bytes).unwrap();
        json!({"v":1,"type":"unlock","proof":{
            "grant_id":field("grant_id"),"grant_revision":revision,"enrolled_key_hash":enrolled_hash,
            "receiver_identity":field("receiver_identity"),"challenge_id":field("challenge_id"),
            "challenge":field("challenge"),"working_key":working_key,"signature":lower_hex(signature.as_ref())
        }})
    }

    pub(super) fn signed_read(
        fixture: &Value,
        grant: &StoredGrant,
        period: &str,
        controller: &str,
        subject: &str,
        operation: u128,
    ) -> Value {
        signed_session_read(fixture, grant, period, controller, subject, operation, None)
    }

    fn signed_session_read(
        fixture: &Value,
        grant: &StoredGrant,
        period: &str,
        controller: &str,
        subject: &str,
        operation: u128,
        receipt: Option<(&str, u64)>,
    ) -> Value {
        let (action, payload, revision, interaction) = match receipt {
            None => (1, vec![0, 0, 0, 0, 0, 0, 0, 0, 0, 50], 0, 1),
            Some((turn, revision)) => (89, unhex(&format!("01{turn}")), revision, 0),
        };
        let digest = lower_hex(&Sha256::digest(&payload));
        let operation = format!("{operation:032x}");
        let mut bytes = prefix(2);
        bytes.extend(fixed::<16>(&grant.grant_id).unwrap());
        bytes.extend(grant.grant_revision.to_be_bytes());
        bytes.extend(fixed::<16>(period).unwrap());
        bytes.extend(fixed::<32>(&grant.receiver_identity).unwrap());
        bytes.extend(fixed::<16>(controller).unwrap());
        bytes.extend(fixed::<16>(subject).unwrap());
        bytes.push(action);
        bytes.extend(fixed::<32>(&digest).unwrap());
        bytes.extend(fixed::<16>(&operation).unwrap());
        bytes.extend(revision.to_be_bytes());
        bytes.push(interaction);
        let key = EcdsaKeyPair::from_pkcs8(
            &ECDSA_P256_SHA256_ASN1_SIGNING,
            &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
        )
        .unwrap();
        let signature = key.sign(&SystemRandom::new(), &bytes).unwrap();
        json!({"v":1,"type":"request","request":{
            "grant_id":grant.grant_id,"grant_revision":grant.grant_revision,"period_id":period,
            "receiver_identity":grant.receiver_identity,"controller_id":controller,"subject_id":subject,
            "action":action,"payload":lower_hex(&payload),"payload_hash":digest,"operation_id":operation,
            "expected_revision":revision,"interaction":interaction,"signature":lower_hex(signature.as_ref())
        }})
    }

    #[tokio::test]
    #[expect(
        clippy::too_many_lines,
        reason = "One signed request sequence proves both revocation races."
    )]
    async fn signed_session_read_dispatches_to_the_current_controller_and_rechecks_revocation() {
        use tokio::{
            io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
            net::UnixStream,
        };
        for (pairing_only, receipt) in [(false, false), (true, false), (true, true), (false, true)]
        {
            let root = tempfile::tempdir().unwrap();
            let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
            let receiver = "01".repeat(32);
            let offer = pairing
                .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
                .unwrap();
            let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
            let service = Service::open(
                &root.path().join("phone/grants"),
                &receiver,
                pairing.clone(),
            )
            .unwrap();
            let socket = root.path().join("controller.sock");
            let cap = root.path().join("capability");
            let server = super::super::socket::ControllerSocket::bind(
                &socket,
                &cap,
                service.controllers.clone(),
            )
            .await
            .unwrap();
            let token = std::fs::read_to_string(&cap).unwrap();
            let server_task = tokio::spawn(server.serve());
            let app = service.router();
            let fixture: Value = serde_json::from_str(include_str!(
                "../../../android/app/src/test/resources/phone-control-v1.json"
            ))
            .unwrap();
            let (grant, period) = history_grant(
                &service,
                &app,
                &phone,
                &fixture,
                root.path(),
                vec!["read".into()],
            )
            .await;
            let mut stream = UnixStream::connect(&socket).await.unwrap();
            stream
                .write_all(
                    format!("{}\n", json!({"v":1,"type":"attach","capability":token})).as_bytes(),
                )
                .await
                .unwrap();
            let mut line = String::new();
            BufReader::new(&mut stream)
                .read_line(&mut line)
                .await
                .unwrap();
            let attached: Value = serde_json::from_str(&line).unwrap();
            let controller = attached["controller_id"].as_str().unwrap().to_owned();
            let subject = "02".repeat(16);
            let request = signed_read(&fixture, &grant, &period, &controller, &subject, 1);
            let worker = tokio::spawn(async move {
                let mut reader = BufReader::new(&mut stream);
                let mut line = String::new();
                reader.read_line(&mut line).await.unwrap();
                let frame: Value = serde_json::from_str(&line).unwrap();
                let request = &frame["request"];
                let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request["controller_id"],
                "subject_id":request["subject_id"],"operation_id":request["operation_id"],"revision":1,
                "status":"ready","entries":[{"kind":"message","seq":1,"role":"assistant","text":"dummy","truncated":false}],
                "next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
                drop(reader);
                stream
                    .write_all(format!("{page}\n").as_bytes())
                    .await
                    .unwrap();
                stream
            });
            let (_, page) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &request.to_string(),
            )
            .await;
            assert_eq!(page["entries"][0]["text"], "dummy");
            let mut stream = worker.await.unwrap();
            let (_, replay) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &request.to_string(),
            )
            .await;
            assert_eq!(replay["code"], "unauthenticated");
            let next = if receipt {
                let read = history_period_for_key(&app, &phone, &fixture, &grant, true).await;
                signed_session_read(
                    &fixture,
                    &grant,
                    &read,
                    &controller,
                    &subject,
                    2,
                    Some((&"aa".repeat(16), 1)),
                )
            } else {
                signed_read(&fixture, &grant, &period, &controller, &subject, 2)
            };
            let pending = tokio::spawn({
                let app = app.clone();
                let credential = phone.credential.clone();
                async move {
                    post(
                        app,
                        "/v1/phone-control/request",
                        &credential,
                        &next.to_string(),
                    )
                    .await
                }
            });
            let mut line = String::new();
            BufReader::new(&mut stream)
                .read_line(&mut line)
                .await
                .unwrap();
            if pairing_only {
                pairing.revoke(&phone.device_id).unwrap();
            } else {
                service.authority.disable(&phone.device_id).unwrap();
            }
            let frame: Value = serde_json::from_str(&line).unwrap();
            let request = &frame["request"];
            let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request["controller_id"],"subject_id":request["subject_id"],
            "operation_id":request["operation_id"],"revision":1,"status":"ready","entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
            let page = if receipt {
                json!({"v":1,"type":"answer_seen_prepared","controller_id":controller,"operation_id":request["operation_id"]})
            } else {
                page
            };
            stream
                .write_all(format!("{page}\n").as_bytes())
                .await
                .unwrap();
            let (_, denied) = pending.await.unwrap();
            assert_eq!(denied["code"], "revoked");
            server_task.abort();
        }
    }

    #[tokio::test]
    #[ignore = "requires the built capture binary and a headless Neovim; run the explicit integration gate"]
    #[expect(
        clippy::too_many_lines,
        reason = "One isolated HTTPS and real headless Session sequence proves the controller boundary."
    )]
    async fn https_read_reaches_a_real_headless_session() {
        use std::io::{BufRead, BufReader, Write};
        use std::process::{Command, Stdio};

        struct ChildGuard(std::process::Child);
        impl Drop for ChildGuard {
            fn drop(&mut self) {
                // Test-owned mock children must not survive failed assertions.
                let _ = self.0.kill();
                let _ = self.0.wait();
            }
        }

        async fn stop(mut child: ChildGuard) {
            child.0.stdin.take().unwrap().write_all(b"stop\n").unwrap();
            let status = tokio::task::spawn_blocking(move || child.0.wait().unwrap())
                .await
                .unwrap();
            assert!(status.success());
        }

        async fn target(child: &mut ChildGuard) -> Value {
            let stdout = child.0.stdout.take().unwrap();
            let ready = tokio::task::spawn_blocking(move || {
                let mut line = String::new();
                BufReader::new(stdout).read_line(&mut line).unwrap();
                serde_json::from_str::<Value>(&line).unwrap()
            });
            tokio::time::timeout(std::time::Duration::from_secs(20), ready)
                .await
                .unwrap()
                .unwrap()
        }

        let nvim = std::env::var_os("LOUISELM_TEST_NVIM").unwrap();
        let binary = std::env::var_os("LOUISELM_TEST_CAPTURE").unwrap();
        let project = std::fs::canonicalize(concat!(env!("CARGO_MANIFEST_DIR"), "/..")).unwrap();
        let root = tempfile::tempdir().unwrap();
        let tls =
            crate::TlsIdentity::load_or_create(root.path().join("louiselm/capture/tls")).unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let offer = pairing
            .issue(
                "https://127.0.0.1:7391",
                tls.public_key_sha256(),
                1_000,
                10_000,
            )
            .unwrap();
        let phone = pairing
            .consume(&offer.token, "fixture phone", 1_001)
            .unwrap();
        let service = Service::open(
            &root.path().join("grants/state"),
            tls.public_key_sha256(),
            pairing.clone(),
        )
        .unwrap();
        let workflow = root.path().join("louiselm/workflow");
        let sockets = service
            .bind(
                &workflow.join("admin.sock"),
                &workflow.join("phone-control.sock"),
                &workflow.join("operator-capability"),
            )
            .await
            .unwrap();
        let controller_task = tokio::spawn(sockets.serve());
        let attention = crate::AttentionStore::new(root.path().join("attention")).unwrap();
        let app = crate::Receiver::with_attention(
            crate::Store::new(root.path().join("captures")).unwrap(),
            attention.clone(),
            pairing,
            root.path().join("uploads"),
            tls.public_key_sha256(),
        )
        .unwrap()
        .with_phone_control(service.router())
        .router();
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let grant = approve_scoped_grant(
            &service,
            &phone,
            &fixture,
            Scope {
                projects: vec![project.to_str().unwrap().into()],
                agents: vec!["codex".into()],
                groups: vec!["read".into()],
            },
        );
        let outside = root.path().join("excluded-folder");
        std::fs::create_dir(&outside).unwrap();
        let log = root.path().join("discovery.log");
        let diagnostics = std::fs::File::create(&log).unwrap();
        let spawn_controller = |actions: bool| {
            ChildGuard(
                Command::new(&nvim)
                    .args(["--headless", "--noplugin", "-u", "NONE", "-l"])
                    .arg(project.join("tests/fixtures/phone_control_headless.lua"))
                    .env_clear()
                    .env(
                        "LOUISELM_TEST_PHONE_ACTIONS",
                        if actions { "1" } else { "0" },
                    )
                    .env("PATH", "/usr/bin:/bin")
                    .env("HOME", root.path())
                    .env("LANG", "C.UTF-8")
                    .env("LOUISELM_CAPTURE_STATE_DIR", root.path())
                    .env("LOUISELM_TEST_PROJECT", &project)
                    .env(
                        "LOUISELM_TEST_USAGE",
                        root.path()
                            .join(if actions { "usage" } else { "read-usage" }),
                    )
                    .env("LOUISELM_TEST_HIDDEN", &outside)
                    .env("LOUISELM_TEST_CAPTURE", &binary)
                    .stdin(Stdio::piped())
                    .stdout(Stdio::piped())
                    .stderr(diagnostics.try_clone().unwrap())
                    .spawn()
                    .unwrap(),
            )
        };
        let mut child = spawn_controller(true);
        let advertised = target(&mut child).await;
        let controller = advertised["controller_id"].as_str().unwrap();
        let subject = advertised["subject_id"].as_str().unwrap();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let address = listener.local_addr().unwrap();
        let config = axum_server::tls_rustls::RustlsConfig::from_pem_file(
            tls.certificate_path(),
            tls.private_key_path(),
        )
        .await
        .unwrap();
        let https = tokio::spawn(
            axum_server::from_tcp_rustls(listener, config)
                .unwrap()
                .serve(app.clone().into_make_service()),
        );
        assert_eq!(attention.snapshot().unwrap().items, Vec::new());
        attention
            .upsert(crate::AttentionDraft {
                subject_kind: crate::AttentionSubjectKind::Session,
                subject_id: "fixture-session".into(),
                session_name: Some("Fixture Session".into()),
                phone_control: Some(Box::new(crate::AttentionPhoneControl {
                    controller_id: controller.into(),
                    subject_id: subject.into(),
                })),
                kind: crate::AttentionKind::TurnReady,
                source_operation_id: "11111111-2222-4333-8444-555555555555".into(),
                created_at_ms: 1,
            })
            .unwrap();
        if std::env::var("LOUISELM_TEST_ANDROID").as_deref() == Ok("1") {
            // Same names and prompts, separate owners. Only the first editor enables control.
            let mut reader = spawn_controller(false);
            let read_target = target(&mut reader).await;
            assert_ne!(read_target["controller_id"], controller);
            let android = project.join("android");
            let url = format!("https://localhost:{}", address.port());
            let receiver = tls.public_key_sha256().to_owned();
            let credential = phone.credential.clone();
            let device = phone.device_id.clone();
            let grant_id = grant.grant_id.clone();
            let controller_id = controller.to_owned();
            let subject_id = subject.to_owned();
            let status = tokio::task::spawn_blocking(move || {
                let status = Command::new(android.join("gradlew"))
                .current_dir(&android).args(["--no-daemon", "--max-workers=1", "--rerun-tasks", "-PlouiselmFirebase=false",
                    "testDebugUnitTest", "--tests", "dev.louiselm.capture.PhoneControlEndToEndTest",
                    "--tests", "dev.louiselm.capture.PhoneSendAvailabilityEndToEndTest"])
                .env("LOUISELM_E2E_URL", url).env("LOUISELM_E2E_RECEIVER", receiver)
                .env("LOUISELM_E2E_CREDENTIAL", credential).env("LOUISELM_E2E_DEVICE", device)
                .env("LOUISELM_E2E_GRANT", grant_id).env("LOUISELM_E2E_CONTROLLER", controller_id)
                .env("LOUISELM_E2E_READ_CONTROLLER", read_target["controller_id"].as_str().unwrap())
                .env("LOUISELM_E2E_READ_SUBJECT", read_target["subject_id"].as_str().unwrap())
                .env("LOUISELM_E2E_SUBJECT", subject_id).status().unwrap();
                let report = std::fs::read_to_string(android.join("app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.PhoneControlEndToEndTest.xml")).unwrap();
                assert!(report.contains("tests=\"1\"") && report.contains("skipped=\"0\"")
                    && report.contains("failures=\"0\"") && report.contains("errors=\"0\""));
                let availability = std::fs::read_to_string(android.join("app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.PhoneSendAvailabilityEndToEndTest.xml")).unwrap();
                assert!(availability.contains("tests=\"1\"") && availability.contains("skipped=\"0\"")
                    && availability.contains("failures=\"0\"") && availability.contains("errors=\"0\""));
                status
            }).await.unwrap();
            assert!(status.success(), "Android phone-control integration failed");
            stop(reader).await;
        }
        let period = history_period(&app, &phone, &fixture, &grant).await;
        let request = signed_read(&fixture, &grant, &period, controller, subject, 100);
        let certificate = std::fs::read(tls.certificate_path()).unwrap();
        let credential = phone.credential.clone();
        let response = tokio::task::spawn_blocking(move || {
            let trusted = reqwest::Certificate::from_pem(&certificate).unwrap();
            let client = reqwest::blocking::Client::builder()
                .tls_certs_only([trusted])
                .build()
                .unwrap();
            client
                .post(format!(
                    "https://localhost:{}/v1/phone-control/request",
                    address.port()
                ))
                .bearer_auth(credential)
                .json(&request)
                .send()
                .unwrap()
                .json::<Value>()
                .unwrap()
        })
        .await
        .unwrap();
        assert_eq!(response["type"], "session_page");
        assert_eq!(response["controller_id"], controller);
        assert_eq!(response["subject_id"], subject);
        assert!(
            response["entries"]
                .as_array()
                .unwrap()
                .iter()
                .any(|entry| entry["text"] == "fixture request")
        );
        stop(child).await;
        // Finish the receiver-side cutoff before starting a genuinely new owner.
        service.controllers.cut_all().unwrap();
        let mut replacement = spawn_controller(false);
        let replacement_target = target(&mut replacement).await;
        let replacement_controller = replacement_target["controller_id"].as_str().unwrap();
        let replacement_subject = replacement_target["subject_id"].as_str().unwrap();
        assert_ne!(replacement_controller, controller);
        assert_ne!(replacement_subject, subject);
        if std::env::var("LOUISELM_TEST_ANDROID").as_deref() == Ok("1") {
            let android = project.join("android");
            let url = format!("https://localhost:{}", address.port());
            let receiver = tls.public_key_sha256().to_owned();
            let credential = phone.credential.clone();
            let device = phone.device_id.clone();
            let grant_id = grant.grant_id.clone();
            let status = tokio::task::spawn_blocking(move || {
                let status = Command::new(android.join("gradlew"))
                    .current_dir(&android)
                    .args(["--no-daemon", "--max-workers=1", "--rerun-tasks", "-PlouiselmFirebase=false",
                        "testDebugUnitTest", "--tests", "dev.louiselm.capture.PhoneControlEndToEndTest"])
                    .env("LOUISELM_E2E_URL", url).env("LOUISELM_E2E_RECEIVER", receiver)
                    .env("LOUISELM_E2E_CREDENTIAL", credential).env("LOUISELM_E2E_DEVICE", device)
                    .env("LOUISELM_E2E_GRANT", grant_id).env("LOUISELM_E2E_STALE", "1").status().unwrap();
                let report = std::fs::read_to_string(android.join("app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.PhoneControlEndToEndTest.xml")).unwrap();
                assert!(report.contains("tests=\"1\"") && report.contains("skipped=\"0\"")
                    && report.contains("failures=\"0\"") && report.contains("errors=\"0\""));
                status
            }).await.unwrap();
            assert!(
                status.success(),
                "Android stale Attention integration failed"
            );
        }
        attention.clear_session("fixture-session").unwrap();
        assert_eq!(attention.snapshot().unwrap().items, Vec::new());
        if std::env::var("LOUISELM_TEST_ANDROID").as_deref() == Ok("1") {
            let android = project.join("android");
            let url = format!("https://localhost:{}", address.port());
            let receiver = tls.public_key_sha256().to_owned();
            let credential = phone.credential.clone();
            let device = phone.device_id.clone();
            let grant_id = grant.grant_id.clone();
            let other = replacement_target["other_subject_id"]
                .as_str()
                .unwrap()
                .to_owned();
            let status = tokio::task::spawn_blocking(move || {
                let status = Command::new(android.join("gradlew"))
                    .current_dir(&android)
                    .args(["--no-daemon", "--max-workers=1", "--rerun-tasks", "-PlouiselmFirebase=false",
                        "testDebugUnitTest", "--tests", "dev.louiselm.capture.PhoneControlBrowseEndToEndTest"])
                    .env("LOUISELM_E2E_URL", url).env("LOUISELM_E2E_RECEIVER", receiver)
                    .env("LOUISELM_E2E_CREDENTIAL", credential).env("LOUISELM_E2E_DEVICE", device)
                    .env("LOUISELM_E2E_GRANT", grant_id).env("LOUISELM_E2E_OTHER_SUBJECT", other)
                    .status().unwrap();
                let report = std::fs::read_to_string(android.join("app/build/test-results/testDebugUnitTest/TEST-dev.louiselm.capture.PhoneControlBrowseEndToEndTest.xml")).unwrap();
                assert!(report.contains("tests=\"1\"") && report.contains("skipped=\"0\"")
                    && report.contains("failures=\"0\"") && report.contains("errors=\"0\""));
                status
            }).await.unwrap();
            assert!(
                status.success(),
                "Android Session discovery integration failed"
            );
        }
        let last_period = history_period(&app, &phone, &fixture, &grant).await;
        let old = signed_read(&fixture, &grant, &last_period, controller, subject, 101);
        let (_, stale) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &old.to_string(),
        )
        .await;
        assert_eq!(stale["code"], "stale_subject");
        let old_list = signed_discovery(&fixture, &grant, &last_period, controller, 49, 102);
        let (_, stale) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &old_list.to_string(),
        )
        .await;
        assert_eq!(stale["code"], "stale_subject");
        let cross = signed_read(
            &fixture,
            &grant,
            &last_period,
            replacement_controller,
            subject,
            103,
        );
        let (_, stale) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &cross.to_string(),
        )
        .await;
        assert_eq!(stale["code"], "stale_subject");
        let read = history_period_for_key(&app, &phone, &fixture, &grant, true).await;
        let list = signed_discovery(&fixture, &grant, &read, replacement_controller, 49, 105);
        let (_, listed) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &list.to_string(),
        )
        .await;
        assert!(
            listed["sessions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["subject_id"] == replacement_subject)
        );
        let reply = listed.to_string();
        let diagnostics = std::fs::read_to_string(&log).unwrap();
        let records = std::fs::read_to_string(root.path().join("grants/state")).unwrap();
        for secret in [
            "excluded-title",
            "excluded-folder",
            "private_agent",
            "excluded-acp-id",
            replacement_target["hidden_subject_id"].as_str().unwrap(),
        ] {
            assert!(!reply.contains(secret));
            assert!(!diagnostics.contains(secret));
            assert!(!records.contains(secret));
        }
        assert_eq!(listed["hidden_count"], 1);
        let current = signed_read(
            &fixture,
            &grant,
            &read,
            replacement_controller,
            replacement_subject,
            104,
        );
        let (_, page) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &current.to_string(),
        )
        .await;
        assert_eq!(page["type"], "session_page");
        assert_eq!(page["controller_id"], replacement_controller);
        assert_eq!(page["subject_id"], replacement_subject);
        assert_eq!(page["operate_sessions"], false);
        assert_eq!(page["v"], 5);
        let turn = page["unread_turn_id"].as_str().unwrap();
        let revision = page["revision"].as_u64().unwrap();
        assert!(page["answer_seq"].as_u64().is_some());
        let receipt = |owner: &str, target: &str, op, rev| {
            signed_session_read(
                &fixture,
                &grant,
                &read,
                owner,
                target,
                op,
                Some((turn, rev)),
            )
        };
        for stale in [
            receipt(controller, subject, 106, revision),
            receipt(replacement_controller, subject, 107, revision),
            receipt(
                replacement_controller,
                replacement_subject,
                108,
                revision + 1,
            ),
        ] {
            let (_, denied) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &stale.to_string(),
            )
            .await;
            assert_eq!(denied["code"], "stale_subject");
        }
        let seen = receipt(replacement_controller, replacement_subject, 109, revision);
        let (_, ack) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &seen.to_string(),
        )
        .await;
        assert_eq!(
            ack,
            json!({"v":1,"type":"answer_seen","controller_id":replacement_controller,
            "subject_id":replacement_subject,"operation_id":seen["request"]["operation_id"],"turn_id":turn,"revision":revision+1})
        );
        for (retry, code) in [
            (seen, "unauthenticated"),
            (
                receipt(replacement_controller, replacement_subject, 110, revision),
                "stale_subject",
            ),
        ] {
            let (_, denied) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &retry.to_string(),
            )
            .await;
            assert_eq!(denied["code"], code);
        }
        let fresh = signed_read(
            &fixture,
            &grant,
            &read,
            replacement_controller,
            replacement_subject,
            111,
        );
        let (_, updated) = post(
            app,
            "/v1/phone-control/request",
            &phone.credential,
            &fresh.to_string(),
        )
        .await;
        assert_eq!(updated["revision"], revision + 1);
        assert!(updated.get("unread_turn_id").is_none() && updated.get("answer_seq").is_none());
        stop(replacement).await;
        https.abort();
        controller_task.abort();
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "the signed fixture spells out each wire field"
    )]
    pub(super) fn signed_owner_request(
        fixture: &Value,
        grant: &StoredGrant,
        period: &str,
        action: u8,
        subject: &str,
        payload: &[u8],
        revision: u64,
        operation: u128,
    ) -> Value {
        let zero = "00".repeat(16);
        let hash = lower_hex(&Sha256::digest(payload));
        let operation = format!("{operation:032x}");
        let mut bytes = prefix(2);
        bytes.extend(fixed::<16>(&grant.grant_id).unwrap());
        bytes.extend(grant.grant_revision.to_be_bytes());
        bytes.extend(fixed::<16>(period).unwrap());
        bytes.extend(fixed::<32>(&grant.receiver_identity).unwrap());
        bytes.extend(fixed::<16>(&zero).unwrap());
        bytes.extend(fixed::<16>(subject).unwrap());
        bytes.push(action);
        bytes.extend(fixed::<32>(&hash).unwrap());
        bytes.extend(fixed::<16>(&operation).unwrap());
        bytes.extend(revision.to_be_bytes());
        bytes.push(1);
        let key = EcdsaKeyPair::from_pkcs8(
            &ECDSA_P256_SHA256_ASN1_SIGNING,
            &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
        )
        .unwrap();
        let signature = key.sign(&SystemRandom::new(), &bytes).unwrap();
        json!({"v":1,"type":"request","request":{
            "grant_id":grant.grant_id,"grant_revision":grant.grant_revision,"period_id":period,
            "receiver_identity":grant.receiver_identity,"controller_id":zero,"subject_id":subject,
            "action":action,"payload":lower_hex(payload),"payload_hash":hash,"operation_id":operation,
            "expected_revision":revision,"interaction":1,"signature":lower_hex(signature.as_ref())
        }})
    }

    pub(super) fn signed_history(
        fixture: &Value,
        grant: &StoredGrant,
        period: &str,
        original: &ActionIdentity,
        lookup: u128,
    ) -> Value {
        let mut payload = vec![0];
        payload.extend(fixed::<16>(&original.operation_id).unwrap());
        sign_history_payload(
            fixture,
            grant,
            period,
            (&original.controller_id, &original.subject_id),
            &payload,
            lookup,
        )
    }

    pub(super) fn signed_history_page(
        fixture: &Value,
        grant: &StoredGrant,
        period: &str,
        after: Option<&str>,
        limit: u8,
        lookup: u128,
    ) -> Value {
        let mut payload = vec![if after.is_some() { 2 } else { 1 }];
        if let Some(after) = after {
            payload.extend(fixed::<16>(after).unwrap());
        }
        payload.push(limit);
        let zero = "00".repeat(16);
        sign_history_payload(fixture, grant, period, (&zero, &zero), &payload, lookup)
    }

    fn sign_history_payload(
        fixture: &Value,
        grant: &StoredGrant,
        period: &str,
        owner: (&str, &str),
        payload: &[u8],
        lookup: u128,
    ) -> Value {
        let operation = format!("{lookup:032x}");
        let hash = lower_hex(&Sha256::digest(payload));
        let mut bytes = prefix(2);
        bytes.extend(fixed::<16>(&grant.grant_id).unwrap());
        bytes.extend(grant.grant_revision.to_be_bytes());
        bytes.extend(fixed::<16>(period).unwrap());
        bytes.extend(fixed::<32>(&grant.receiver_identity).unwrap());
        bytes.extend(fixed::<16>(owner.0).unwrap());
        bytes.extend(fixed::<16>(owner.1).unwrap());
        bytes.push(2);
        bytes.extend(fixed::<32>(&hash).unwrap());
        bytes.extend(fixed::<16>(&operation).unwrap());
        bytes.extend(0_u64.to_be_bytes());
        bytes.push(0);
        let key = EcdsaKeyPair::from_pkcs8(
            &ECDSA_P256_SHA256_ASN1_SIGNING,
            &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
        )
        .unwrap();
        let signature = key.sign(&SystemRandom::new(), &bytes).unwrap();
        json!({"v":1,"type":"request","request":{
            "grant_id":grant.grant_id,"grant_revision":grant.grant_revision,"period_id":period,
            "receiver_identity":grant.receiver_identity,"controller_id":owner.0,
            "subject_id":owner.1,"action":2,"payload":lower_hex(payload),
            "payload_hash":hash,"operation_id":operation,"expected_revision":0,"interaction":0,
            "signature":lower_hex(signature.as_ref())
        }})
    }

    pub(super) async fn history_grant(
        service: &Service,
        app: &axum::Router,
        phone: &crate::DeviceCredential,
        fixture: &Value,
        project: &std::path::Path,
        groups: Vec<String>,
    ) -> (StoredGrant, String) {
        scoped_grant(
            service,
            app,
            phone,
            fixture,
            Scope {
                projects: vec![project.to_str().unwrap().into()],
                agents: vec!["codex".into()],
                groups,
            },
        )
        .await
    }

    pub(super) async fn scoped_grant(
        service: &Service,
        app: &axum::Router,
        phone: &crate::DeviceCredential,
        fixture: &Value,
        scope: Scope,
    ) -> (StoredGrant, String) {
        let grant = approve_scoped_grant(service, phone, fixture, scope);
        let period = history_period(app, phone, fixture, &grant).await;
        (grant, period)
    }

    pub(super) fn approve_scoped_grant(
        service: &Service,
        phone: &crate::DeviceCredential,
        fixture: &Value,
        scope: Scope,
    ) -> StoredGrant {
        let now = Instant::now();
        let offer = service
            .authority
            .start(&phone.device_id, now, crate::time::now_ms())
            .unwrap();
        let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
        let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
        service
            .authority
            .submit(
                &phone.device_id,
                &offer.enrollment_id,
                &offer.matching_code,
                key,
                read_key,
                now,
            )
            .unwrap();
        service
            .authority
            .approve(
                &phone.device_id,
                &offer.enrollment_id,
                key,
                read_key,
                scope,
                &[],
                now,
            )
            .unwrap()
    }

    pub(super) async fn history_period(
        app: &axum::Router,
        phone: &crate::DeviceCredential,
        fixture: &Value,
        grant: &StoredGrant,
    ) -> String {
        history_period_for_key(app, phone, fixture, grant, false).await
    }

    pub(super) async fn history_period_for_key(
        app: &axum::Router,
        phone: &crate::DeviceCredential,
        fixture: &Value,
        grant: &StoredGrant,
        read: bool,
    ) -> String {
        let body = json!({"v":1,"type":"challenge","grant_id":grant.grant_id,"grant_revision":grant.grant_revision});
        let (_, challenge) = post(
            app.clone(),
            "/v1/phone-control/challenge",
            &phone.credential,
            &body.to_string(),
        )
        .await;
        let (_, unlocked) = post(
            app.clone(),
            "/v1/phone-control/unlock",
            &phone.credential,
            &signed_unlock_for_key(fixture, &challenge, read).to_string(),
        )
        .await;
        if read {
            assert_eq!(unlocked["send_supported"], false);
        }
        unlocked["period_id"].as_str().unwrap().to_owned()
    }

    pub(super) async fn read_grant(
        service: &Service,
        app: &axum::Router,
        phone: &crate::DeviceCredential,
        fixture: &Value,
        project: &std::path::Path,
    ) -> (StoredGrant, String) {
        let grant = approve_scoped_grant(
            service,
            phone,
            fixture,
            Scope {
                projects: vec![project.to_str().unwrap().into()],
                agents: vec!["codex".into()],
                groups: vec!["read".into()],
            },
        );
        let period = history_period_for_key(app, phone, fixture, &grant, true).await;
        (grant, period)
    }

    pub(super) async fn post(
        router: axum::Router,
        path: &str,
        credential: &str,
        body: &str,
    ) -> (StatusCode, Value) {
        let response = router
            .oneshot(
                Request::post(path)
                    .header("authorization", format!("Bearer {credential}"))
                    .header("content-type", "application/json")
                    .body(Body::from(body.to_owned()))
                    .unwrap(),
            )
            .await
            .unwrap();
        let status = response.status();
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        (status, serde_json::from_slice(&bytes).unwrap())
    }

    pub(super) fn signed_discovery(
        fixture: &Value,
        grant: &StoredGrant,
        period: &str,
        controller: &str,
        action: u8,
        operation: u128,
    ) -> Value {
        let mut payload = [0_u8; 17];
        payload[16] = 50;
        signed_discovery_payload(
            fixture, grant, period, controller, action, operation, payload,
        )
    }

    pub(super) fn signed_discovery_payload(
        fixture: &Value,
        grant: &StoredGrant,
        period: &str,
        controller: &str,
        action: u8,
        operation: u128,
        payload: [u8; 17],
    ) -> Value {
        let digest = lower_hex(&Sha256::digest(payload));
        let operation = format!("{operation:032x}");
        let subject = "00".repeat(16);
        let mut bytes = prefix(2);
        bytes.extend(fixed::<16>(&grant.grant_id).unwrap());
        bytes.extend(grant.grant_revision.to_be_bytes());
        bytes.extend(fixed::<16>(period).unwrap());
        bytes.extend(fixed::<32>(&grant.receiver_identity).unwrap());
        bytes.extend(fixed::<16>(controller).unwrap());
        bytes.extend(fixed::<16>(&subject).unwrap());
        bytes.push(action);
        bytes.extend(fixed::<32>(&digest).unwrap());
        bytes.extend(fixed::<16>(&operation).unwrap());
        bytes.extend(0_u64.to_be_bytes());
        bytes.push(1);
        let key = EcdsaKeyPair::from_pkcs8(
            &ECDSA_P256_SHA256_ASN1_SIGNING,
            &unhex(fixture["keys"]["working"]["pkcs8"].as_str().unwrap()),
        )
        .unwrap();
        let signature = key.sign(&SystemRandom::new(), &bytes).unwrap();
        json!({"v":1,"type":"request","request":{
            "grant_id":grant.grant_id,"grant_revision":grant.grant_revision,"period_id":period,
            "receiver_identity":grant.receiver_identity,"controller_id":controller,"subject_id":subject,
            "action":action,"payload":lower_hex(&payload),"payload_hash":digest,"operation_id":operation,
            "expected_revision":0,"interaction":1,"signature":lower_hex(signature.as_ref())
        }})
    }

    #[tokio::test]
    #[expect(
        clippy::too_many_lines,
        reason = "The complete signed route proves authority and delivery together."
    )]
    async fn discovery_requires_read_and_dispatches_to_the_exact_live_controller() {
        use tokio::{
            io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
            net::UnixStream,
        };

        let root = tempfile::tempdir().unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let receiver = "01".repeat(32);
        let offer = pairing
            .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
        let service = Service::open(
            &root.path().join("phone/grants"),
            &receiver,
            pairing.clone(),
        )
        .unwrap();
        let socket = root.path().join("controller.sock");
        let cap = root.path().join("capability");
        let server = super::super::socket::ControllerSocket::bind(
            &socket,
            &cap,
            service.controllers.clone(),
        )
        .await
        .unwrap();
        let token = std::fs::read_to_string(&cap).unwrap();
        let server_task = tokio::spawn(server.serve());
        let app = service.router();
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let (grant, period) = history_grant(
            &service,
            &app,
            &phone,
            &fixture,
            root.path(),
            vec!["read".into()],
        )
        .await;
        let zero = "00".repeat(16);
        for action in [52, 53, 54, 55, 56, 57, 80] {
            let old = signed_owner_request(
                &fixture,
                &grant,
                &period,
                action,
                &zero,
                &[0; 17],
                0,
                u128::from(action),
            );
            let (code, reply) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &old.to_string(),
            )
            .await;
            assert_eq!(reply["code"], "unsupported");
            assert_eq!(code, axum::http::StatusCode::BAD_REQUEST);
        }
        let missing = signed_discovery(&fixture, &grant, &period, &zero, 48, 1);
        let (_, result) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &missing.to_string(),
        )
        .await;
        assert_eq!(result["editor_state"], "unknown");

        #[cfg(target_os = "linux")]
        let _marker = super::roster_tests::marker(&socket);
        let mut stream = UnixStream::connect(&socket).await.unwrap();
        stream
            .write_all(
                format!("{}\n", json!({"v":1,"type":"attach","capability":token})).as_bytes(),
            )
            .await
            .unwrap();
        let mut line = String::new();
        BufReader::new(&mut stream)
            .read_line(&mut line)
            .await
            .unwrap();
        let controller = serde_json::from_str::<Value>(&line).unwrap()["controller_id"]
            .as_str()
            .unwrap()
            .to_owned();
        let list = signed_discovery(&fixture, &grant, &period, &zero, 48, 2);
        let (_, result) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &list.to_string(),
        )
        .await;
        assert_eq!(result["controllers"], json!([controller]));
        let history = signed_history_page(&fixture, &grant, &period, None, 1, 200);
        let (_, result) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &history.to_string(),
        )
        .await;
        assert_eq!(result["code"], "unavailable");
        let discovery = signed_discovery(&fixture, &grant, &period, &zero, 48, 201);
        let (_, result) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &discovery.to_string(),
        )
        .await;
        assert_eq!(result["controllers"], json!([controller]));
        let offer = pairing
            .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let capture_only = pairing
            .consume(&offer.token, "capture only", 1_001)
            .unwrap();
        let (_, denied) = post(
            app.clone(),
            "/v1/phone-control/request",
            &capture_only.credential,
            &list.to_string(),
        )
        .await;
        assert_eq!(denied["code"], "revoked");
        let (_, replay) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &list.to_string(),
        )
        .await;
        assert_eq!(replay["code"], "unauthenticated");

        let request = signed_discovery(&fixture, &grant, &period, &controller, 49, 3);
        let pending = tokio::spawn({
            let app = app.clone();
            let credential = phone.credential.clone();
            async move {
                post(
                    app,
                    "/v1/phone-control/request",
                    &credential,
                    &request.to_string(),
                )
                .await
            }
        });
        let mut line = String::new();
        BufReader::new(&mut stream)
            .read_line(&mut line)
            .await
            .unwrap();
        assert!(
            super::super::verify_phone_control_frame(line.trim_end().as_bytes(), &receiver).is_ok()
        );
        let frame: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(frame["type"], "list_sessions");
        let mut response: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/session-list-v3.json"
        ))
        .unwrap();
        response["controller_id"] = json!(controller);
        response["operation_id"] = frame["request"]["operation_id"].clone();
        stream
            .write_all(format!("{response}\n").as_bytes())
            .await
            .unwrap();
        let (_, result) = pending.await.unwrap();
        response["v"] = json!(4);
        response["operate_sessions"] = json!(false);
        assert_eq!(result, response);

        let request = signed_discovery(&fixture, &grant, &period, &controller, 49, 4);
        let pending = tokio::spawn({
            let app = app.clone();
            let credential = phone.credential.clone();
            async move {
                post(
                    app,
                    "/v1/phone-control/request",
                    &credential,
                    &request.to_string(),
                )
                .await
            }
        });
        let mut line = String::new();
        BufReader::new(&mut stream)
            .read_line(&mut line)
            .await
            .unwrap();
        let frame: Value = serde_json::from_str(&line).unwrap();
        service.authority.disable(&phone.device_id).unwrap();
        let response = json!({"v":3,"type":"session_list","hidden_count":7,"unchecked":false,"list_revision":2,"controller_id":controller,
            "operation_id":frame["request"]["operation_id"],"sessions":[],"next_after":""});
        stream
            .write_all(format!("{response}\n").as_bytes())
            .await
            .unwrap();
        let (_, result) = pending.await.unwrap();
        assert_eq!(result["code"], "revoked");

        assert!(result.get("hidden_count").is_none());
        let (no_read, period) = history_grant(
            &service,
            &app,
            &phone,
            &fixture,
            root.path(),
            vec!["operate_sessions".into()],
        )
        .await;
        for (target, action) in [(&zero, 48), (&controller, 49)] {
            let denied = signed_discovery(
                &fixture,
                &no_read,
                &period,
                target,
                action,
                u128::from(action),
            );
            let (_, result) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &denied.to_string(),
            )
            .await;
            assert_eq!(result["code"], "out_of_scope");
            assert!(result.get("hidden_count").is_none());
        }
        server_task.abort();
    }

    #[tokio::test]
    async fn pairing_alone_cannot_grant_a_challenge_and_enrollment_is_bounded() {
        let root = tempfile::tempdir().unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let receiver = "01".repeat(32);
        let offer = pairing
            .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing
            .consume(&offer.token, "fixture phone", 1_001)
            .unwrap();
        let authority =
            Arc::new(Authority::open(&root.path().join("phone/grants"), &receiver).unwrap());
        let evidence =
            super::super::ActionEvidenceStore::create_fixture(root.path().join("evidence"));
        let app = super::router(
            authority.clone(),
            pairing,
            Arc::default(),
            Arc::new(evidence),
            None,
            None,
            None,
            false,
        );
        let (_, denied) = post(
            app.clone(),
            "/v1/phone-control/challenge",
            &phone.credential,
            &json!({"v":1,"type":"challenge","grant_id":"00".repeat(16),"grant_revision":1})
                .to_string(),
        )
        .await;
        assert_eq!(denied, json!({"v":1,"type":"error","code":"revoked"}));
        let local = authority
            .start(&phone.device_id, Instant::now(), 1_000)
            .unwrap();
        let (_, offered) = post(
            app.clone(),
            "/v1/phone-control/enrollment/offer",
            &phone.credential,
            &json!({"v":1,"type":"enrollment_offer"}).to_string(),
        )
        .await;
        assert_eq!(offered["matching_code"], local.matching_code);
        assert_eq!(offered["enrollment_id"], local.enrollment_id);
        let (_, duplicate) = post(
            app.clone(),
            "/v1/phone-control/enrollment/offer",
            &phone.credential,
            "{\"v\":1,\"type\":\"enrollment_offer\",\"v\":1}",
        )
        .await;
        assert_eq!(duplicate, json!({"v":1,"type":"error","code":"malformed"}));
        let (_, denied) = post(app, "/v1/phone-control/enrollment/offer", "wrong", "{}").await;
        assert_eq!(
            denied,
            json!({"v":1,"type":"error","code":"unauthenticated"})
        );
    }

    #[tokio::test]
    #[expect(
        clippy::too_many_lines,
        reason = "Exercise the full two-key enrollment, challenge, proof and replay sequence."
    )]
    async fn paired_phone_enrolls_only_after_operator_approval_and_unlock_proof_is_single_use() {
        let root = tempfile::tempdir().unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let receiver = "01".repeat(32);
        let paired = pairing
            .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing
            .consume(&paired.token, "fixture phone", 1_001)
            .unwrap();
        let authority =
            Arc::new(Authority::open(&root.path().join("phone/grants"), &receiver).unwrap());
        let evidence =
            super::super::ActionEvidenceStore::create_fixture(root.path().join("evidence"));
        let app = super::router(
            authority.clone(),
            pairing,
            Arc::default(),
            Arc::new(evidence),
            None,
            None,
            None,
            false,
        );
        let now = Instant::now();
        let offer = authority
            .start(&phone.device_id, now, crate::time::now_ms())
            .unwrap();
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
        let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
        let submit = json!({"v":1,"type":"enrollment_submit","enrollment_id":offer.enrollment_id,
            "matching_code":offer.matching_code,"enrolled_key":key,"read_key":read_key});
        let mut one_key = submit.clone();
        one_key.as_object_mut().unwrap().remove("read_key");
        let (_, refused) = post(
            app.clone(),
            "/v1/phone-control/enrollment/submit",
            &phone.credential,
            &one_key.to_string(),
        )
        .await;
        assert_eq!(refused["code"], "malformed");
        let (_, pending) = post(
            app.clone(),
            "/v1/phone-control/enrollment/submit",
            &phone.credential,
            &submit.to_string(),
        )
        .await;
        assert_eq!(pending["v"], 2);
        assert_eq!(pending["type"], "enrollment_pending");
        let (_, recovered) = post(
            app.clone(),
            "/v1/phone-control/enrollment/status",
            &phone.credential,
            &json!({"v":2,"type":"enrollment_status","enrollment_id":offer.enrollment_id})
                .to_string(),
        )
        .await;
        assert!(pending.eq(&recovered)); // Never print comparison material on failure.
        let grant = authority
            .approve(
                &phone.device_id,
                &offer.enrollment_id,
                key,
                read_key,
                Scope {
                    projects: vec![root.path().to_str().unwrap().to_owned()],
                    agents: vec!["codex".into()],
                    groups: vec!["read".into()],
                },
                &[],
                now,
            )
            .unwrap();
        let status = json!({"v":2,"type":"enrollment_status","enrollment_id":offer.enrollment_id});
        let (_, granted) = post(
            app.clone(),
            "/v1/phone-control/enrollment/status",
            &phone.credential,
            &status.to_string(),
        )
        .await;
        assert_eq!(granted["type"], "enrollment_granted");
        assert_eq!(granted["grant_id"], grant.grant_id);
        assert_eq!(
            granted["enrolled_key_hash"],
            fixture["proof"]["enrolled_key_hash"]
        );
        assert_eq!(
            granted["read_key_hash"],
            fixture["read_proof"]["enrolled_key_hash"]
        );
        let request = json!({"v":1,"type":"challenge","grant_id":grant.grant_id,"grant_revision":grant.grant_revision});
        let (_, challenge) = post(
            app.clone(),
            "/v1/phone-control/challenge",
            &phone.credential,
            &request.to_string(),
        )
        .await;
        assert_eq!(challenge["type"], "challenge");
        let proof = signed_unlock_for_key(&fixture, &challenge, true);
        let (_, unlocked) = post(
            app.clone(),
            "/v1/phone-control/unlock",
            &phone.credential,
            &proof.to_string(),
        )
        .await;
        assert_eq!(unlocked["type"], "unlocked");
        assert_eq!(unlocked["grant_id"], grant.grant_id);
        assert_eq!(unlocked["send_supported"], false);
        let (_, replay) = post(
            app,
            "/v1/phone-control/unlock",
            &phone.credential,
            &proof.to_string(),
        )
        .await;
        assert_eq!(
            replay,
            json!({"v":1,"type":"error","code":"unauthenticated"})
        );
    }

    #[tokio::test]
    #[expect(
        clippy::too_many_lines,
        reason = "One paired-device sequence checks malformed, foreign, read, ended and successor periods."
    )]
    async fn end_act_period_refuses_old_requests_but_keeps_read_authority() {
        let root = tempfile::tempdir().unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let receiver = "02".repeat(32);
        let offer = pairing
            .issue("https://192.0.2.1:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
        let service = Service::open(
            &root.path().join("phone/grants"),
            &receiver,
            pairing.clone(),
        )
        .unwrap();
        let app = service.router();
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let (grant, act) = history_grant(
            &service,
            &app,
            &phone,
            &fixture,
            root.path(),
            vec!["read".into(), "operate_sessions".into()],
        )
        .await;
        let read = history_period_for_key(&app, &phone, &fixture, &grant, true).await;
        let end = |period: &str| {
            json!({"v":1,"type":"end","grant_id":grant.grant_id,
            "grant_revision":grant.grant_revision,"period_id":period})
            .to_string()
        };
        let (_, refused) = post(
            app.clone(),
            "/v1/phone-control/end",
            &phone.credential,
            &end(&read),
        )
        .await;
        assert_eq!(refused["code"], "unauthenticated");
        let (_, malformed) = post(
            app.clone(), "/v1/phone-control/end", &phone.credential,
            &json!({"v":1,"type":"end","grant_id":grant.grant_id,"grant_revision":0,"period_id":act}).to_string(),
        ).await;
        assert_eq!(malformed["code"], "malformed");
        let (_, foreign) = post(
            app.clone(),
            "/v1/phone-control/end",
            "not-the-paired-credential",
            &end(&act),
        )
        .await;
        assert_eq!(foreign["code"], "unauthenticated");
        let (status, ended) = post(
            app.clone(),
            "/v1/phone-control/end",
            &phone.credential,
            &end(&act),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(ended, json!({"v":1,"type":"ended","period_id":act}));
        let discovery = |period: &str, operation| {
            signed_discovery(&fixture, &grant, period, &"00".repeat(16), 48, operation).to_string()
        };
        let (_, refused) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &discovery(&act, 701),
        )
        .await;
        assert_eq!(refused["code"], "unauthenticated");
        let acting = json!({"v":1,"type":"request","request":
            super::send_tests::signed_send_to(&fixture, &grant, &act, 703, &"03".repeat(16), &"04".repeat(16))});
        let (_, refused) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &acting.to_string(),
        )
        .await;
        assert_eq!(refused["code"], "unauthenticated");
        let (_, still_read) = post(
            app.clone(),
            "/v1/phone-control/request",
            &phone.credential,
            &discovery(&read, 702),
        )
        .await;
        // Ending Act leaves the read period authorized to see a cold roster.
        assert_eq!(still_read["type"], "controller_list");
        assert_eq!(still_read["editor_state"], "unknown");

        let next = history_period(&app, &phone, &fixture, &grant).await;
        let (_, stale) = post(
            app.clone(),
            "/v1/phone-control/end",
            &phone.credential,
            &end(&act),
        )
        .await;
        assert_eq!(stale["code"], "unauthenticated");
        let (status, ended) =
            post(app, "/v1/phone-control/end", &phone.credential, &end(&next)).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(ended["period_id"], next);
    }

    #[tokio::test]
    #[expect(
        clippy::too_many_lines,
        reason = "One real socket sequence checks first unlock, period replacement and controller replacement."
    )]
    async fn unlock_preserves_the_read_controller_and_invalidates_the_old_period() {
        use tokio::{
            io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
            net::UnixStream,
        };

        for with_barrier in [true, false] {
            let root = tempfile::tempdir().unwrap();
            let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
            let receiver = "02".repeat(32);
            let offer = pairing
                .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
                .unwrap();
            let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
            let mut service = Service::open(
                &root.path().join("phone/grants"),
                &receiver,
                pairing.clone(),
            )
            .unwrap();
            let registration = if with_barrier {
                let tls = root.path().join("tls");
                std::fs::create_dir_all(&tls).unwrap();
                let (_, generation, barrier) = super::super::barrier::receiver_fixture(&tls);
                Some((generation, barrier))
            } else {
                None
            };
            // Unlike Default's test-only fallback, this is the production no-barrier path.
            service.controllers =
                Arc::new(super::super::socket::ControllerRegistry::new(registration));
            let app = service.router();
            let fixture: Value = serde_json::from_str(include_str!(
                "../../../android/app/src/test/resources/phone-control-v1.json"
            ))
            .unwrap();
            let now = Instant::now();
            let offer = service
                .authority
                .start(&phone.device_id, now, crate::time::now_ms())
                .unwrap();
            let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
            let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
            service
                .authority
                .submit(
                    &phone.device_id,
                    &offer.enrollment_id,
                    &offer.matching_code,
                    key,
                    read_key,
                    now,
                )
                .unwrap();
            let grant = service
                .authority
                .approve(
                    &phone.device_id,
                    &offer.enrollment_id,
                    key,
                    read_key,
                    Scope {
                        projects: vec![root.path().to_str().unwrap().into()],
                        agents: vec!["codex".into()],
                        groups: vec!["read".into(), "operate_sessions".into()],
                    },
                    &[],
                    now,
                )
                .unwrap();
            let socket = root.path().join("controller.sock");
            let capability = root.path().join("capability");
            let server = super::super::socket::ControllerSocket::bind(
                &socket,
                &capability,
                service.controllers.clone(),
            )
            .await
            .unwrap();
            let token = std::fs::read_to_string(&capability).unwrap();
            let server_task = tokio::spawn(server.serve());
            #[cfg(target_os = "linux")]
            let _marker = super::roster_tests::marker(&socket);
            let mut stream = UnixStream::connect(&socket).await.unwrap();
            stream
                .write_all(
                    format!("{}\n", json!({"v":1,"type":"attach","capability":token})).as_bytes(),
                )
                .await
                .unwrap();
            let mut line = String::new();
            BufReader::new(&mut stream)
                .read_line(&mut line)
                .await
                .unwrap();
            let attached: Value = serde_json::from_str(&line).unwrap();
            let controller = attached["controller_id"].as_str().unwrap();
            let subject = "03".repeat(16);

            let body = json!({"v":1,"type":"challenge","grant_id":grant.grant_id,"grant_revision":grant.grant_revision});
            let (_, challenge) = post(
                app.clone(),
                "/v1/phone-control/challenge",
                &phone.credential,
                &body.to_string(),
            )
            .await;
            let (_, unlocked) = post(
                app.clone(),
                "/v1/phone-control/unlock",
                &phone.credential,
                &signed_unlock(&fixture, &challenge).to_string(),
            )
            .await;
            assert_eq!(
                unlocked["type"], "unlocked",
                "with_barrier={with_barrier}: {unlocked}"
            );
            let first_period = unlocked["period_id"].as_str().unwrap();
            assert!(service.controllers.contains(controller));
            let read_period = history_period_for_key(&app, &phone, &fixture, &grant, true).await;
            assert_ne!(first_period, read_period);
            // Reopening read authority does not replace the existing Act period.
            let request = signed_read(&fixture, &grant, first_period, controller, &subject, 101);
            let pending = tokio::spawn({
                let app = app.clone();
                let credential = phone.credential.clone();
                async move {
                    post(
                        app,
                        "/v1/phone-control/request",
                        &credential,
                        &request.to_string(),
                    )
                    .await
                }
            });
            line.clear();
            BufReader::new(&mut stream)
                .read_line(&mut line)
                .await
                .unwrap();
            let frame: Value = serde_json::from_str(&line).unwrap();
            let second_period = history_period(&app, &phone, &fixture, &grant).await;
            assert_ne!(first_period, second_period);
            assert!(service.controllers.contains(controller));
            let request = &frame["request"];
            let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request["controller_id"],"subject_id":request["subject_id"],
                "operation_id":request["operation_id"],"revision":1,"status":"ready","entries":[],"next_before":0,"complete":true,
                "source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
            stream
                .write_all(format!("{page}\n").as_bytes())
                .await
                .unwrap();
            assert_eq!(pending.await.unwrap().1["code"], "revoked");
            let old = signed_read(&fixture, &grant, first_period, controller, &subject, 102);
            let (_, denied) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &old.to_string(),
            )
            .await;
            assert_eq!(denied["code"], "unauthenticated");
            let discovery =
                signed_discovery(&fixture, &grant, &read_period, &"00".repeat(16), 48, 199);
            let (_, list) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &discovery.to_string(),
            )
            .await;
            assert_eq!(list["type"], "controller_list");
            let discovery =
                signed_discovery(&fixture, &grant, &second_period, &"00".repeat(16), 48, 103);
            let (_, list) = post(
                app.clone(),
                "/v1/phone-control/request",
                &phone.credential,
                &discovery.to_string(),
            )
            .await;
            assert!(
                list["controllers"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|id| id == controller)
            );

            let current = signed_read(&fixture, &grant, &second_period, controller, &subject, 104);
            let pending = tokio::spawn({
                let app = app.clone();
                let credential = phone.credential.clone();
                async move {
                    post(
                        app,
                        "/v1/phone-control/request",
                        &credential,
                        &current.to_string(),
                    )
                    .await
                }
            });
            line.clear();
            BufReader::new(&mut stream)
                .read_line(&mut line)
                .await
                .unwrap();
            let frame: Value = serde_json::from_str(&line).unwrap();
            let request = &frame["request"];
            let page = json!({"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":request["controller_id"],"subject_id":request["subject_id"],
                "operation_id":request["operation_id"],"revision":1,"status":"ready","entries":[],"next_before":0,"complete":true,
                "source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
            stream
                .write_all(format!("{page}\n").as_bytes())
                .await
                .unwrap();
            let (_, page) = pending.await.unwrap();
            assert_eq!(page["type"], "session_page");
            assert_eq!(page["controller_id"], controller);
            assert_eq!(page["subject_id"], subject);
            assert_eq!(page["operate_sessions"], false);

            for request in super::send_tests::signed_writes(
                &fixture,
                &grant,
                &second_period,
                controller,
                &subject,
            ) {
                let body = json!({"v":1,"type":"request","request":request});
                let (_, denied) = post(
                    app.clone(),
                    "/v1/phone-control/request",
                    &phone.credential,
                    &body.to_string(),
                )
                .await;
                assert_eq!(denied["code"], "unsupported", "action {}", request.action);
            }

            service.controllers.cut_all().unwrap();
            let mut replacement = UnixStream::connect(&socket).await.unwrap();
            replacement
                .write_all(
                    format!("{}\n", json!({"v":1,"type":"attach","capability":token})).as_bytes(),
                )
                .await
                .unwrap();
            let mut line = String::new();
            BufReader::new(&mut replacement)
                .read_line(&mut line)
                .await
                .unwrap();
            let replacement: Value = serde_json::from_str(&line).unwrap();
            assert_ne!(replacement["controller_id"], controller);
            let old_target =
                signed_read(&fixture, &grant, &second_period, controller, &subject, 106);
            let (_, stale) = post(
                app,
                "/v1/phone-control/request",
                &phone.credential,
                &old_target.to_string(),
            )
            .await;
            assert_eq!(stale["code"], "stale_subject");
            server_task.abort();
            let _ = server_task.await;
        }
    }

    #[tokio::test]
    async fn lost_archive_and_lock_are_unavailable_after_receiver_restart() {
        let root = tempfile::tempdir().unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let receiver = "01".repeat(32);
        let offer = pairing
            .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
        let archive = root.path().join("phone/action-evidence");
        super::super::evidence::initialize_receiver_fixture(
            &archive,
            &root.path().join("tls/phone-action-evidence.json"),
            &receiver,
        );
        let service = Service::open(
            &root.path().join("phone/grants"),
            &receiver,
            pairing.clone(),
        )
        .unwrap();
        let app = service.router();
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let (grant, period) = history_grant(
            &service,
            &app,
            &phone,
            &fixture,
            root.path(),
            vec!["read".into()],
        )
        .await;
        let original = ActionIdentity {
            operation_id: "10".repeat(16),
            receiver_identity: receiver.clone(),
            controller_id: "11".repeat(16),
            subject_id: "12".repeat(16),
            action: 3,
            payload_hash: "13".repeat(32),
            grant_id: grant.grant_id.clone(),
            grant_revision: grant.grant_revision,
            period_id: period,
            expected_revision: 9,
            project: std::fs::canonicalize(root.path())
                .unwrap()
                .to_str()
                .unwrap()
                .into(),
            agent: "codex".into(),
            recorded_at_ms: 1_000,
        };
        service
            .evidence
            .as_ref()
            .as_ref()
            .unwrap()
            .reserve_fixture(&original)
            .unwrap();
        drop(app);
        drop(service);
        std::fs::remove_dir_all(&archive).unwrap();
        std::fs::remove_file(archive.with_extension("lock")).unwrap();

        let service = Service::open(&root.path().join("phone/grants"), &receiver, pairing).unwrap();
        let app = service.router();
        let period = history_period(&app, &phone, &fixture, &grant).await;
        let page = signed_history_page(&fixture, &grant, &period, None, 10, 400);
        let (_, response) = post(
            app,
            "/v1/phone-control/request",
            &phone.credential,
            &page.to_string(),
        )
        .await;
        assert_eq!(response["code"], "unavailable");
        assert!(!archive.exists());
    }

    #[tokio::test]
    #[expect(
        clippy::too_many_lines,
        reason = "one history scenario follows replacement, revocation, and receiver restart"
    )]
    async fn history_uses_current_read_scope_without_a_controller_or_old_grant() {
        let root = tempfile::tempdir().unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let receiver = "01".repeat(32);
        let create_phone = |name: &str| {
            let offer = pairing
                .issue("https://192.168.1.2:7391", &receiver, 1_000, 10_000)
                .unwrap();
            pairing.consume(&offer.token, name, 1_001).unwrap()
        };
        let old = create_phone("old phone");
        let replacement = create_phone("replacement phone");
        super::super::evidence::initialize_receiver_fixture(
            &root.path().join("phone/action-evidence"),
            &root.path().join("tls/phone-action-evidence.json"),
            &receiver,
        );
        let service = Service::open(
            &root.path().join("phone/grants"),
            &receiver,
            pairing.clone(),
        )
        .unwrap();
        let app = service.router();
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let (old_grant, old_period) = history_grant(
            &service,
            &app,
            &old,
            &fixture,
            root.path(),
            vec!["read".into()],
        )
        .await;
        let original = ActionIdentity {
            operation_id: "10".repeat(16),
            receiver_identity: receiver.clone(),
            controller_id: "11".repeat(16),
            subject_id: "12".repeat(16),
            action: 3,
            payload_hash: "13".repeat(32),
            grant_id: old_grant.grant_id.clone(),
            grant_revision: old_grant.grant_revision,
            period_id: old_period.clone(),
            expected_revision: 9,
            project: std::fs::canonicalize(root.path())
                .unwrap()
                .to_str()
                .unwrap()
                .into(),
            agent: "codex".into(),
            recorded_at_ms: 1_000,
        };
        let store = service.evidence.as_ref().as_ref().unwrap();
        store.reserve_fixture(&original).unwrap();
        store
            .report_fixture(
                &original,
                &ActionOutcome::Accepted {
                    evidence: "14".repeat(32),
                },
                2_000,
            )
            .unwrap();
        let mut hidden = original.clone();
        hidden.operation_id = "15".repeat(16);
        hidden.agent = "other".into();
        store.reserve_fixture(&hidden).unwrap();
        let mut second = original.clone();
        second.operation_id = "20".repeat(16);
        store.reserve_fixture(&second).unwrap();
        let (grant, period) = history_grant(
            &service,
            &app,
            &replacement,
            &fixture,
            root.path(),
            vec!["read".into()],
        )
        .await;
        let lookup = signed_history(&fixture, &grant, &period, &original, 100);
        let (status, history) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &lookup.to_string(),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(history["type"], "action_history");
        assert_eq!(history["v"], 2);
        assert_eq!(history["request_id"], format!("{:032x}", 100));
        assert_eq!(history["record"]["operation_id"], original.operation_id);
        assert_eq!(history["record"]["state"], "accepted");
        assert_eq!(history["record"]["evidence"], "14".repeat(32));
        assert_eq!(history["record"]["accepted_evidence"], "14".repeat(32));
        assert_eq!(history["record"]["dispatched_evidence"], "");
        assert_eq!(history["record"]["completed_evidence"], "");
        assert!(history["record"].get("payload").is_none());

        for (operation, phase, evidence, time) in [
            (111, "dispatched", "16", 2500),
            (112, "completed", "17", 3000),
        ] {
            let outcome = if phase == "dispatched" {
                ActionOutcome::Dispatched {
                    evidence: evidence.repeat(32),
                }
            } else {
                ActionOutcome::Completed {
                    evidence: evidence.repeat(32),
                }
            };
            store.report_fixture(&original, &outcome, time).unwrap();
            let request = signed_history(&fixture, &grant, &period, &original, operation);
            let (status, history) = post(
                app.clone(),
                "/v1/phone-control/request",
                &replacement.credential,
                &request.to_string(),
            )
            .await;
            assert_eq!(status, StatusCode::OK);
            assert_eq!(history["record"]["state"], phase);
            assert_eq!(history["record"]["evidence"], evidence.repeat(32));
        }

        let page = signed_history_page(&fixture, &grant, &period, None, 1, 108);
        let (_, first) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &page.to_string(),
        )
        .await;
        assert_eq!(first["type"], "action_history_page");
        assert_eq!(first["records"].as_array().unwrap().len(), 1);
        assert_eq!(first["records"][0]["operation_id"], original.operation_id);
        assert_eq!(first["next_after"], original.operation_id);
        let page = signed_history_page(
            &fixture,
            &grant,
            &period,
            Some(&original.operation_id),
            1,
            109,
        );
        let (_, next) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &page.to_string(),
        )
        .await;
        assert_eq!(next["records"].as_array().unwrap().len(), 1);
        assert_eq!(next["records"][0]["operation_id"], second.operation_id);
        assert_eq!(next["records"][0]["state"], "unknown");
        assert_eq!(next["next_after"], "");
        let invalid_page = signed_history_page(&fixture, &grant, &period, None, 0, 110);
        let (_, denied) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &invalid_page.to_string(),
        )
        .await;
        assert_eq!(denied["code"], "malformed");
        let (_, replay) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &lookup.to_string(),
        )
        .await;
        assert_eq!(replay["code"], "unauthenticated");

        let mut tampered = signed_history(&fixture, &grant, &period, &original, 103);
        tampered["request"]["payload"] = json!(format!("00{}", "99".repeat(16)));
        let (_, denied) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &tampered.to_string(),
        )
        .await;
        assert_eq!(denied["code"], "unauthenticated");
        let mut absent = original.clone();
        absent.operation_id = "98".repeat(16);
        let missing = signed_history(&fixture, &grant, &period, &absent, 104);
        let (_, denied) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &missing.to_string(),
        )
        .await;
        assert_eq!(denied["code"], "unavailable");
        let mut forged_interaction = signed_history(&fixture, &grant, &period, &original, 105);
        forged_interaction["request"]["interaction"] = json!(1);
        let (_, denied) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &forged_interaction.to_string(),
        )
        .await;
        assert_eq!(denied["code"], "malformed");

        service.authority.disable(&old.device_id).unwrap();
        let old_lookup = signed_history(&fixture, &old_grant, &old_period, &original, 101);
        let (_, denied) = post(
            app.clone(),
            "/v1/phone-control/request",
            &old.credential,
            &old_lookup.to_string(),
        )
        .await;
        assert_eq!(denied["code"], "revoked");
        drop(app);
        drop(service);
        let service = Service::open(&root.path().join("phone/grants"), &receiver, pairing).unwrap();
        let app = service.router();
        let period = history_period(&app, &replacement, &fixture, &grant).await;
        let resumed = signed_history(&fixture, &grant, &period, &original, 106);
        let (_, history) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &resumed.to_string(),
        )
        .await;
        assert_eq!(history["record"]["state"], "completed");
        assert_eq!(history["record"]["accepted_evidence"], "14".repeat(32));
        assert_eq!(history["record"]["dispatched_evidence"], "16".repeat(32));
        assert_eq!(history["record"]["completed_evidence"], "17".repeat(32));
        let other_root = tempfile::tempdir().unwrap();
        let (out_of_scope, next_period) = history_grant(
            &service,
            &app,
            &replacement,
            &fixture,
            other_root.path(),
            vec!["read".into()],
        )
        .await;
        let request = signed_history(&fixture, &out_of_scope, &next_period, &original, 102);
        let (_, denied) = post(
            app.clone(),
            "/v1/phone-control/request",
            &replacement.credential,
            &request.to_string(),
        )
        .await;
        assert_eq!(denied["code"], "out_of_scope");
        let (no_read, next_period) = history_grant(
            &service,
            &app,
            &replacement,
            &fixture,
            root.path(),
            vec!["operate_sessions".into()],
        )
        .await;
        let request = signed_history(&fixture, &no_read, &next_period, &original, 107);
        let (_, denied) = post(
            app,
            "/v1/phone-control/request",
            &replacement.credential,
            &request.to_string(),
        )
        .await;
        assert_eq!(denied["code"], "out_of_scope");
    }
}
