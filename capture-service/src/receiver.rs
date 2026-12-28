use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
};

use axum::{
    Json, Router,
    body::Body,
    extract::{DefaultBodyLimit, Path as RoutePath, State},
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
    routing::{get, post, put},
};
use http_body_util::BodyExt;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::io::AsyncWriteExt;
use uuid::Uuid;

use crate::fcm::{PushApp, PushApps};
use crate::hex::lower_hex;
use crate::permissions::set_private_permissions;
use crate::time::now_ms;
use crate::{
    CaptureDraft, CaptureSource, IngestOutcome, MAX_CAPTURE_BYTES, PairingRegistry, Store,
    StoreError,
};

#[derive(Clone)]
struct ReceiverState {
    store: Store,
    pairing: Arc<PairingRegistry>,
    uploads: PathBuf,
    receiver_identity_sha256: String,
    push_apps: Arc<PushApps>,
}

/// Authenticated HTTP boundary for pairing devices and ingesting recordings.
pub struct Receiver {
    state: ReceiverState,
    notifications: bool,
    phone_control: Option<Router>,
}

impl Receiver {
    /// Construct a receiver around an existing store and pairing registry.
    ///
    /// # Errors
    ///
    /// Returns an I/O error when the identity is malformed or upload storage cannot be created.
    pub fn new(
        store: Store,
        pairing: Arc<PairingRegistry>,
        uploads: impl AsRef<Path>,
        receiver_identity_sha256: &str,
    ) -> Result<Self, std::io::Error> {
        if receiver_identity_sha256.len() != 64
            || !receiver_identity_sha256
                .bytes()
                .all(|byte| byte.is_ascii_hexdigit())
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "receiver identity fingerprint must be hexadecimal",
            ));
        }
        fs::create_dir_all(uploads.as_ref())?;
        set_private_permissions(uploads.as_ref(), true)?;
        Ok(Self {
            state: ReceiverState {
                store,
                pairing,
                uploads: uploads.as_ref().to_path_buf(),
                receiver_identity_sha256: receiver_identity_sha256.to_ascii_lowercase(),
                push_apps: Arc::default(),
            },
            notifications: false,
            phone_control: None,
        })
    }

    /// Enable paired installation registration and private wake references.
    #[must_use]
    pub fn with_notifications(mut self) -> Self {
        self.notifications = true;
        self
    }

    /// Let paired phones fetch the Firebase client settings of their own package.
    pub(crate) fn with_push_apps(mut self, apps: PushApps) -> Self {
        self.state.push_apps = Arc::new(apps);
        self
    }

    pub(crate) fn with_phone_control(mut self, router: Router) -> Self {
        self.phone_control = Some(router);
        self
    }

    /// Build the receiver routes without binding a socket.
    pub fn router(&self) -> Router {
        let router = Router::new()
            .route("/v1/health", get(health))
            .route("/v1/pair", post(pair))
            .route("/v1/pairing-status", post(pairing_status))
            .route("/v1/captures/{id}", put(upload));
        let router = if self.notifications {
            router
                .route("/v1/attention/wake", post(wake_references))
                .route("/v1/attention/installation", put(register_installation))
                .route("/v1/attention/app/{package}", get(push_app))
        } else {
            router
        };
        // Apply to every route, including optional registration. Streamed audio
        // consumes Body directly and applies its own 20 MiB limit.
        let router = router
            .layer(DefaultBodyLimit::max(8 * 1024))
            .with_state(self.state.clone());
        if let Some(phone_control) = &self.phone_control {
            router.merge(phone_control.clone())
        } else {
            router
        }
    }
}

#[derive(Serialize)]
struct HealthResponse {
    service: crate::compatibility::ServiceMetadata,
    status: &'static str,
    receiver_identity_sha256: String,
}

async fn health(State(state): State<ReceiverState>) -> Json<HealthResponse> {
    Json(HealthResponse {
        service: crate::compatibility::metadata(),
        status: "ok",
        receiver_identity_sha256: state.receiver_identity_sha256,
    })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PairingCheck {
    v: u8,
    device_id: String,
}

// Only a successful, locked lookup can say a pairing is absent. In particular,
// a generic 401 (also used for missing approval offers) is never that signal.
async fn pairing_status(
    State(state): State<ReceiverState>,
    headers: HeaderMap,
    Json(check): Json<PairingCheck>,
) -> Result<&'static str, ApiError> {
    let credential = required_header(&headers, header::AUTHORIZATION.as_str())?
        .strip_prefix("Bearer ")
        .filter(|value| value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit()))
        .ok_or_else(|| ApiError::unauthorized("invalid authorization"))?
        .to_owned();
    if check.v != 1 || Uuid::parse_str(&check.device_id).is_err() {
        return Err(ApiError::bad_request("unsupported pairing check"));
    }
    let paired = tokio::task::spawn_blocking(move || {
        state.pairing.check_pairing(&check.device_id, &credential)
    })
    .await
    .map_err(|_| ApiError::internal("pairing check failed"))?
    .map_err(|_| ApiError::internal("pairing registry unavailable"))?;
    Ok(if paired { "paired" } else { "unknown_pairing" })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WakeRequest {
    v: u8,
    generation: u64,
}

#[derive(Serialize)]
struct WakeResponse {
    v: u8,
    generation: u64,
    references: Vec<crate::pairing::WakeReference>,
}

async fn wake_references(
    State(state): State<ReceiverState>,
    headers: HeaderMap,
    request: Result<Json<WakeRequest>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<WakeResponse>, ApiError> {
    let (device, _) = authenticate(&state, &headers).await?;
    let Json(WakeRequest { v, generation }) =
        request.map_err(|_| ApiError::bad_request("invalid wake"))?;
    if v != 1 || !(1..=9_007_199_254_740_991).contains(&generation) {
        return Err(ApiError::bad_request("invalid wake"));
    }
    let references = tokio::task::spawn_blocking(move || {
        state.pairing.wake_references(&device, generation, now_ms())
    })
    .await
    .map_err(|_| ApiError::internal("wake unavailable"))?
    .map_err(|_| ApiError::internal("wake unavailable"))?;
    Ok(Json(WakeResponse {
        v,
        generation,
        references,
    }))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct NotificationInstallationRequest {
    fid: String,
}

async fn register_installation(
    State(state): State<ReceiverState>,
    headers: HeaderMap,
    request: Result<Json<NotificationInstallationRequest>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, ApiError> {
    let credential = required_header(&headers, header::AUTHORIZATION.as_str())?
        .strip_prefix("Bearer ")
        .ok_or_else(|| ApiError::unauthorized("invalid authorization scheme"))?
        .to_owned();
    let Json(request) =
        request.map_err(|_| ApiError::bad_request("invalid notification registration"))?;
    tokio::task::spawn_blocking(move || {
        state
            .pairing
            .register_notification_installation(&credential, &request.fid)
    })
    .await
    .map_err(|_| ApiError::internal("notification registration is unavailable"))?
    .map_err(|error| match error {
        crate::PairingError::Unauthorized => ApiError::unauthorized("device credential is invalid"),
        crate::PairingError::Rejected(_) => {
            ApiError::bad_request("invalid notification registration")
        }
        _ => ApiError::internal("notification registration is unavailable"),
    })?;
    Ok(StatusCode::NO_CONTENT)
}

async fn push_app(
    State(state): State<ReceiverState>,
    RoutePath(package): RoutePath<String>,
    headers: HeaderMap,
) -> Result<Json<PushApp>, ApiError> {
    authenticate(&state, &headers).await?;
    state
        .push_apps
        .get(&package)
        .cloned()
        .map(Json)
        .ok_or_else(|| ApiError::not_found("push is not configured for this app"))
}

#[derive(Deserialize)]
struct PairRequest {
    token: String,
    device_name: String,
}

async fn pair(
    State(state): State<ReceiverState>,
    Json(request): Json<PairRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let paired = tokio::task::spawn_blocking(move || {
        state
            .pairing
            .consume(&request.token, &request.device_name, now_ms())
    })
    .await
    .map_err(|_| ApiError::internal("pairing registry failed"))?
    .map_err(|error| match error {
        crate::PairingError::Rejected(message) => ApiError::unauthorized(message),
        _ => ApiError::internal("pairing registry failed"),
    })?;
    Ok(Json(paired))
}

async fn upload(
    State(state): State<ReceiverState>,
    RoutePath(id): RoutePath<String>,
    headers: HeaderMap,
    body: Body,
) -> Result<Response, ApiError> {
    let (device_id, credential) = authenticate(&state, &headers).await?;
    let source = match required_header(&headers, "x-louiselm-source")? {
        "android" => CaptureSource::Android,
        "neovim" => CaptureSource::Neovim,
        _ => return Err(ApiError::bad_request("unsupported capture source")),
    };
    let recorded_at_ms = parse_positive_header(&headers, "x-louiselm-recorded-at-ms")?;
    let duration_ms = parse_positive_header(&headers, "x-louiselm-duration-ms")?;
    let mime_type = required_header(&headers, header::CONTENT_TYPE.as_str())?.to_owned();
    let expected_sha256 = required_header(&headers, "x-louiselm-sha256")?.to_ascii_lowercase();
    if expected_sha256.len() != 64 || !expected_sha256.bytes().all(|byte| byte.is_ascii_hexdigit())
    {
        return Err(ApiError::bad_request("invalid SHA-256 header"));
    }
    if headers
        .get(header::CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse::<u64>().ok())
        .is_some_and(|length| length > MAX_CAPTURE_BYTES)
    {
        return Err(ApiError::payload_too_large());
    }

    let temporary = state.uploads.join(format!(".upload-{}", Uuid::new_v4()));
    let streamed = stream_body(body, &temporary).await;
    let (bytes, actual_sha256) = match streamed {
        Ok(value) => value,
        Err(error) => {
            let _ = tokio::fs::remove_file(&temporary).await;
            return Err(error);
        }
    };
    if bytes == 0 {
        let _ = tokio::fs::remove_file(&temporary).await;
        return Err(ApiError::bad_request("audio body is empty"));
    }
    if actual_sha256 != expected_sha256 {
        let _ = tokio::fs::remove_file(&temporary).await;
        return Err(ApiError::bad_request("audio digest does not match header"));
    }

    let draft = CaptureDraft {
        id,
        source,
        recorded_at_ms,
        duration_ms,
        mime_type,
    };
    let ingest_path = temporary.clone();
    let task = tokio::task::spawn_blocking(move || {
        // Keep the pairing lock through local storage, after all network reads.
        let outcome = state
            .pairing
            .with_authenticated_device(&credential, |current| {
                if current != Some(device_id.as_str()) {
                    return Err(ApiError::unauthorized("device credential is invalid"));
                }
                ingest_upload(&state.store, &draft, &ingest_path)
            })
            .map_err(|_| ApiError::internal("pairing registry is unavailable"))??;
        state
            .pairing
            .record_delivery(&device_id, now_ms())
            .map_err(|_| ApiError::internal("delivery state could not be persisted"))?;
        Ok(outcome)
    })
    .await;
    let _ = tokio::fs::remove_file(&temporary).await;
    match task.map_err(|_| ApiError::internal("capture ingestion task failed"))?? {
        IngestOutcome::Created => Ok(StatusCode::CREATED.into_response()),
        IngestOutcome::Existing => Ok(StatusCode::OK.into_response()),
    }
}

fn ingest_upload(
    store: &Store,
    draft: &CaptureDraft,
    path: &Path,
) -> Result<IngestOutcome, ApiError> {
    let audio =
        fs::File::open(path).map_err(|_| ApiError::internal("uploaded audio is unavailable"))?;
    store.ingest(draft, audio).map_err(|error| match error {
        StoreError::TooLarge { .. } => ApiError::payload_too_large(),
        StoreError::InvalidCapture(message) | StoreError::Conflict(message) => {
            ApiError::bad_request(message)
        }
        _ => ApiError::internal("capture ingestion failed"),
    })
}

async fn authenticate(
    state: &ReceiverState,
    headers: &HeaderMap,
) -> Result<(String, String), ApiError> {
    let authorization = required_header(headers, header::AUTHORIZATION.as_str())?;
    let credential = authorization
        .strip_prefix("Bearer ")
        .ok_or_else(|| ApiError::unauthorized("invalid authorization scheme"))?
        .to_owned();
    let pairing = state.pairing.clone();
    tokio::task::spawn_blocking(move || {
        let device = pairing
            .authenticate_device(&credential)
            .map_err(|_| ApiError::internal("pairing registry is unavailable"))?
            .ok_or_else(|| ApiError::unauthorized("device credential is invalid"))?;
        Ok((device, credential))
    })
    .await
    .map_err(|_| ApiError::internal("pairing registry is unavailable"))?
}

fn required_header<'a>(headers: &'a HeaderMap, name: &str) -> Result<&'a str, ApiError> {
    headers
        .get(name)
        .and_then(|value| value.to_str().ok())
        .filter(|value| !value.is_empty())
        .ok_or_else(|| {
            if name == header::AUTHORIZATION.as_str() {
                ApiError::unauthorized("authorization is required")
            } else {
                ApiError::bad_request(format!("required header is missing: {name}"))
            }
        })
}

fn parse_positive_header(headers: &HeaderMap, name: &str) -> Result<u64, ApiError> {
    let value = required_header(headers, name)?
        .parse::<u64>()
        .map_err(|_| ApiError::bad_request(format!("header must be a positive integer: {name}")))?;
    if value == 0 {
        return Err(ApiError::bad_request(format!(
            "header must be a positive integer: {name}"
        )));
    }
    Ok(value)
}

pub(crate) async fn stream_body(mut body: Body, path: &Path) -> Result<(u64, String), ApiError> {
    let mut output = tokio::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(path)
        .await
        .map_err(|error| ApiError::internal(error.to_string()))?;
    set_private_permissions(path, false).map_err(|error| ApiError::internal(error.to_string()))?;
    let mut bytes = 0_u64;
    let mut hasher = Sha256::new();
    while let Some(frame) = body.frame().await {
        let frame = frame.map_err(|_| ApiError::bad_request("audio body could not be read"))?;
        let Ok(data) = frame.into_data() else {
            continue;
        };
        bytes = bytes.saturating_add(data.len() as u64);
        if bytes > MAX_CAPTURE_BYTES {
            return Err(ApiError::payload_too_large());
        }
        output
            .write_all(&data)
            .await
            .map_err(|error| ApiError::internal(error.to_string()))?;
        hasher.update(&data);
    }
    output
        .flush()
        .await
        .map_err(|error| ApiError::internal(error.to_string()))?;
    output
        .sync_all()
        .await
        .map_err(|error| ApiError::internal(error.to_string()))?;
    Ok((bytes, lower_hex(&hasher.finalize())))
}

#[derive(Serialize)]
struct ErrorBody {
    error: String,
}

pub(crate) struct ApiError {
    pub(crate) status: StatusCode,
    message: String,
}

impl ApiError {
    fn bad_request(message: impl Into<String>) -> Self {
        Self {
            status: StatusCode::BAD_REQUEST,
            message: message.into(),
        }
    }

    fn unauthorized(message: impl Into<String>) -> Self {
        Self {
            status: StatusCode::UNAUTHORIZED,
            message: message.into(),
        }
    }

    fn not_found(message: impl Into<String>) -> Self {
        Self {
            status: StatusCode::NOT_FOUND,
            message: message.into(),
        }
    }

    fn payload_too_large() -> Self {
        Self {
            status: StatusCode::PAYLOAD_TOO_LARGE,
            message: format!("capture exceeds {MAX_CAPTURE_BYTES} bytes"),
        }
    }

    fn internal(_message: impl Into<String>) -> Self {
        // External responses do not expose filesystem, registry, or runtime details.
        Self {
            status: StatusCode::INTERNAL_SERVER_ERROR,
            message: "capture service failed".to_owned(),
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (
            self.status,
            Json(ErrorBody {
                error: self.message,
            }),
        )
            .into_response()
    }
}
