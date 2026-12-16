//! Bounded local operator inspection and skill decisions, authenticated before lookup.

pub mod consumed_recovery;
mod launch_inputs;
mod lifecycle;
mod wire;
pub use launch_inputs::{LaunchInputBinding, LaunchInputsRequest, stage_launch_inputs};
pub use lifecycle::{lifecycle, validate_lifecycle_request};

use super::conformance_inspection::{ConformanceInspection, MAX_INSPECTION_BYTES};
use crate::Digest;
use crate::beads_mutation::{
    BeadFailureRequest, BeadsControlDecision, BeadsInspection, BeadsInspectionDetail,
    BeadsMutationStatus,
};
use crate::broker::verification::{VerificationRecord, VerificationStatus};
use crate::broker::{
    GrantRequest,
    run_envelope::{ChildAuthorization, RunAuthorization, RunDispatch, RunDraft, RunEnvelope},
};
use crate::launch_protocol::SessionStatus;
use crate::launch_protocol::{LifecycleRequest, VerificationRequest};
use crate::skill_request::{
    PendingProfile, ProfileCandidate, SkillRequestOutcome, SkillRequestStatus,
};
use serde::{Deserialize, Serialize};
use std::{
    fs, io,
    os::unix::{
        fs::{FileTypeExt, MetadataExt, PermissionsExt},
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

/// Fixed installed operator endpoint, distinct from the supervisor rendezvous.
pub const SOCKET: &str = "/run/louiselm-operator/inspect.sock";
/// Direct operator-to-producer stream for reviewed workspace promotion.
pub const PROMOTION_SOCKET: &str = "/run/louiselm-operator/promotion.sock";
/// Total budget for one authenticated inspection exchange.
pub const TIMEOUT: Duration = Duration::from_secs(35);
/// Upper bound for an exact installed verification exchange.
pub const VERIFICATION_TIMEOUT: Duration = Duration::from_mins(10);
const READY: &[u8] = b"louiselm.operator/1";

/// Stable, redacted operator failures; no OS paths or external prose are included.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InspectError {
    /// Invalid command or request fields.
    InvalidRequest,
    /// No trusted broker endpoint could be reached.
    BrokerUnavailable,
    /// The client or server kernel UID is not the installed identity.
    AuthenticationRefused,
    /// The authenticated operator named no known Session.
    UnknownSession,
    /// Current status cannot be obtained without guessing from durable history.
    StatusUnavailable,
    /// Private launch or verification staging ran out of space (ENOSPC).
    StagingEnospc,
}

impl InspectError {
    /// Stable CLI exit status; zero is reserved for canonical success.
    #[must_use]
    pub const fn exit_code(self) -> u8 {
        match self {
            Self::InvalidRequest => 2,
            Self::BrokerUnavailable => 3,
            Self::AuthenticationRefused => 4,
            Self::UnknownSession => 5,
            Self::StatusUnavailable => 6,
            Self::StagingEnospc => 7,
        }
    }

    /// Canonical typed diagnostic with a fixed safe next action.
    #[must_use]
    pub fn canonical_bytes(self) -> Vec<u8> {
        let (code, action) = match self {
            Self::InvalidRequest => ("invalid_request", "check_request"),
            Self::BrokerUnavailable => ("broker_unavailable", "check_broker_service"),
            Self::AuthenticationRefused => ("authentication_refused", "use_configured_operator"),
            Self::UnknownSession => ("unknown_session", "check_session_id"),
            Self::StatusUnavailable => ("status_unavailable", "retry_inspection"),
            Self::StagingEnospc => ("staging_enospc", "check_input_space"),
        };
        format!("{{\"schema\":\"louiselm.operator-error/1\",\"error\":\"{code}\",\"next_action\":\"{action}\"}}").into_bytes()
    }

    fn parse(bytes: &[u8]) -> Option<Self> {
        [
            Self::InvalidRequest,
            Self::BrokerUnavailable,
            Self::AuthenticationRefused,
            Self::UnknownSession,
            Self::StatusUnavailable,
            Self::StagingEnospc,
        ]
        .into_iter()
        .find(|error| error.canonical_bytes() == bytes)
    }
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "schema", deny_unknown_fields)]
enum Request {
    #[serde(rename = "louiselm.operator-lifecycle/1")]
    Lifecycle { request: Box<LifecycleRequest> },
    #[serde(rename = "louiselm.operator-launch-inputs/1")]
    LaunchInputs { request: Box<LaunchInputsRequest> },
    #[serde(rename = "louiselm.operator-promotion/1")]
    Promotion { result_id: String },
    #[serde(rename = "louiselm.operator-verification/1")]
    Verification {
        request: Box<VerificationControlRequest>,
    },
    #[serde(rename = "louiselm.operator-authorization/1")]
    Authorization {
        authorization: Box<AuthorizationRequest>,
    },
    #[serde(rename = "louiselm.operator-conformance-waiver/1")]
    Waiver {
        session_id: String,
        request: super::waiver::Request,
    },
    #[serde(rename = "louiselm.operator-provider-extension/1")]
    ProviderExtension {
        session_id: String,
        request: super::provider_extension::ExtensionRequest,
    },
    #[serde(rename = "louiselm.operator-dependencies/1")]
    Dependencies {
        session_id: String,
        approve: Option<Vec<String>>,
    },
    #[serde(rename = "louiselm.operator-workspace-retention/1")]
    WorkspaceRetention {
        session_id: String,
        pin: Option<bool>,
    },
    #[serde(rename = "louiselm.operator-beads/1")]
    Beads {
        operation_id: String,
        decision: Option<BeadsControlDecision>,
    },
    #[serde(rename = "louiselm.operator-inspect/1")]
    Inspect { session_id: String },
    #[serde(rename = "louiselm.operator-conformance/1")]
    Conformance { session_id: String },
    #[serde(rename = "louiselm.operator-skill-request/1")]
    Skill {
        operation_id: String,
        outcome: Option<SkillRequestOutcome>,
    },
    #[serde(rename = "louiselm.operator-skill-profile/1")]
    Profile { operation_id: String },
    #[serde(rename = "louiselm.operator-skill-signing/1")]
    SkillSigning {
        operation_id: String,
        sources: Vec<String>,
        inspect: bool,
    },
}

/// Opens an authenticated stream for one durable saved result.
/// The caller then uses `PromotionClient` on this same stream; no Agent handles it.
/// # Errors
/// Refuses an untrusted endpoint, invalid result ID or unavailable broker.
pub fn promotion_stream(
    path: &Path,
    broker_uid: u32,
    result_id: &str,
) -> Result<UnixStream, InspectError> {
    validate_subject(result_id)?;
    let deadline = Instant::now() + TIMEOUT;
    let mut stream = wire::connect(path).map_err(|_| InspectError::BrokerUnavailable)?;
    if peer_uid(&stream)? != broker_uid {
        return Err(InspectError::AuthenticationRefused);
    }
    if wire::read(&mut stream, deadline).map_err(|_| InspectError::BrokerUnavailable)? != READY {
        return Err(InspectError::BrokerUnavailable);
    }
    let request = Request::Promotion {
        result_id: result_id.to_owned(),
    };
    let bytes = serde_json::to_vec(&request).map_err(|_| InspectError::InvalidRequest)?;
    wire::write(&mut stream, &bytes, deadline).map_err(|_| InspectError::BrokerUnavailable)?;
    Ok(stream)
}

/// Operator-owned verification operations. Session channel operations are routed
/// to the one broker worker that owns that channel.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum VerificationControlRequest {
    /// Prepare saved bytes on an explicit new baseline; executes nothing.
    StageRefresh {
        /// Exact current revision and selected new inputs.
        selection: Box<super::promotion::RefreshSelection>,
    },
    /// Publish exact verified bytes before disposing the original producer.
    SaveResult {
        /// Exact publication selection, never permission to apply.
        request: super::promotion::PromotionRequest,
        /// Reopenable operator context, not authority.
        selection: Box<super::promotion::SavedSelection>,
    },
    /// Confirm complete exact application and the operator-owned Git commit.
    AcceptSavedResult {
        /// Exact saved decision.
        result_id: String,
        /// Authenticated operator attestation; never a broker checkout write.
        accepted: super::promotion::SavedAcceptance,
    },
    /// Inspect or explicitly discard a saved result without a live Session.
    SavedResult {
        /// Saved publication identity.
        result_id: String,
        /// Explicit operator discard; false is read-only inspection.
        discard: bool,
    },
    /// Read one bounded page of an exact retained saved result.
    SavedReviewPage {
        /// Saved publication identity.
        result_id: String,
        /// Exact originating Run identity.
        run_id: String,
        /// Prior page's revision, or none for the first page.
        revision: Option<String>,
        /// Position within the retained result.
        cursor: super::promotion::SavedReviewCursor,
        /// Maximum UTF-8 bytes of content in this page.
        limit: usize,
    },
    /// Copy the selected baseline and exact plan into private broker storage.
    Stage {
        /// Identifier of the private staged input.
        input_id: String,
        /// Trusted baseline snapshot directory.
        snapshot: PathBuf,
        /// Exact baseline snapshot digest.
        snapshot_digest: String,
        /// When set, the snapshot must derive from this exact Run branch HEAD.
        expected_base_commit: Option<String>,
        /// Selected fixed plan file.
        plan: PathBuf,
        /// Exact plan digest approved in the Run envelope.
        plan_digest: String,
    },
    /// Park the producer through its authenticated supervisor.
    Park {
        /// Exact lifecycle CAS request.
        request: LifecycleRequest,
    },
    /// Export the producer's actual frozen workspace.
    Export {
        /// Exact export request.
        request: VerificationRequest,
    },
    /// Execute the exact job in a distinct verifier Session.
    Run {
        /// Exact job request.
        request: VerificationRequest,
    },
    /// Inspect the durable result, including an unknown spent intent.
    Status {
        /// Verifier Session identifier.
        session_id: String,
    },
}

/// Redacted result of one verification control operation.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum VerificationControlResponse {
    /// Exact new combined job, still awaiting separate bounded verifier authority.
    RefreshPrepared {
        /// Immutable preparation with no authority to execute or apply.
        input: Box<super::promotion::RefreshInput>,
        /// Exact preparation identity consumed by the supervisor.
        input_digest: String,
    },
    /// Exact durable publication and explicit discard state.
    SavedResult {
        /// Historical verification and remeasured changes, no source payloads.
        result: Box<super::promotion::SavedResult>,
    },
    /// One bounded, read-only page from the retained saved-result owner.
    SavedReviewPage {
        /// Exact historical evidence and one before/after file page.
        page: Box<super::promotion::SavedReviewPage>,
    },
    /// Bounded decision or application state, without retained review content.
    SavedReviewStatus {
        /// Exact native status and the identity required for scope checks.
        status: Box<super::promotion::SavedReviewStatus>,
    },
    /// Exact private input digest.
    Staged {
        /// Digest of staged snapshot and plan.
        input_digest: String,
    },
    /// Signed producer Park receipt head.
    Parked {
        /// Broker-acknowledged head.
        head: crate::launch_receipt::ReceiptHead,
    },
    /// Actual producer export evidence.
    Exported {
        /// Broker-validated export.
        evidence: Box<crate::launch_protocol::VerificationExport>,
        /// Canonical identity of the export evidence.
        export_digest: String,
    },
    /// Actual command outcomes and cleanup evidence.
    Executed {
        /// Completed record.
        record: Box<VerificationRecord>,
        /// Whether every required command actually passed.
        commands_passed: bool,
    },
    /// Current durable applicability.
    Status {
        /// Verification status.
        status: VerificationStatus,
        /// Whether the completed record has a fully passing plan.
        commands_passed: bool,
    },
}

/// Submit one exact verification operation through the authenticated operator socket.
/// # Errors
/// Refuses malformed input, untrusted broker replies, or unavailable ownership.
#[expect(
    clippy::too_many_lines,
    reason = "One closed response matcher preserves request-specific correlation for every operation."
)]
pub fn verification(
    path: &Path,
    broker_uid: u32,
    request: &VerificationControlRequest,
    timeout: Duration,
) -> Result<VerificationControlResponse, InspectError> {
    let bytes = exchange(
        path,
        broker_uid,
        &Request::Verification {
            request: Box::new(request.clone()),
        },
        timeout,
    )?;
    let response: VerificationControlResponse =
        serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if serde_json::to_vec(&response).map_err(|_| InspectError::StatusUnavailable)? != bytes {
        return Err(InspectError::StatusUnavailable);
    }
    let valid = match (request, &response) {
        (
            VerificationControlRequest::StageRefresh { selection },
            VerificationControlResponse::RefreshPrepared {
                input,
                input_digest,
            },
        ) => {
            input.selection == **selection
                && Digest::of(
                    &serde_json::to_vec(&input).map_err(|_| InspectError::StatusUnavailable)?,
                )
                .to_string()
                    == *input_digest
        }
        (
            VerificationControlRequest::SaveResult { request, selection },
            VerificationControlResponse::SavedResult { result },
        ) => result.request == *request && result.selection == **selection && !result.discarded,
        (
            VerificationControlRequest::AcceptSavedResult {
                result_id,
                accepted,
            },
            VerificationControlResponse::SavedResult { result },
        ) => result.request.request_id == *result_id && result.accepted.as_ref() == Some(accepted),
        (
            VerificationControlRequest::SavedResult { result_id, discard },
            VerificationControlResponse::SavedResult { result },
        ) => result.request.request_id == *result_id && (!discard || result.discarded),
        (
            VerificationControlRequest::SavedReviewPage {
                result_id,
                run_id,
                revision,
                limit,
                ..
            },
            VerificationControlResponse::SavedReviewPage { page },
        ) => {
            page.schema == "louiselm.saved-review-page/1"
                && page.result_id == *result_id
                && page.run_id == *run_id
                && Digest::parse(&page.revision).is_ok()
                && revision
                    .as_ref()
                    .is_none_or(|expected| expected == &page.revision)
                && page
                    .file
                    .as_ref()
                    .is_none_or(|file| file.text.len() <= *limit)
        }
        (
            VerificationControlRequest::SavedReviewPage {
                result_id,
                run_id,
                revision,
                cursor,
                limit,
            },
            VerificationControlResponse::SavedReviewStatus { status },
        ) => {
            status.schema == "louiselm.saved-review-status/1"
                && status.result_id == *result_id
                && status.run_id == *run_id
                && revision.is_none()
                && cursor.file == 0
                && cursor.side == super::promotion::SavedReviewSide::Before
                && cursor.offset == 0
                && (4..=4096).contains(limit)
        }
        (
            VerificationControlRequest::Stage { plan_digest, .. },
            VerificationControlResponse::Staged { input_digest },
        ) => Digest::parse(plan_digest).is_ok() && Digest::parse(input_digest).is_ok(),
        (
            VerificationControlRequest::Park { request },
            VerificationControlResponse::Parked { head },
        ) => request
            .expected_receipt_sequence
            .and_then(|sequence| sequence.checked_add(1))
            .is_some_and(|sequence| head.sequence == sequence),
        (
            VerificationControlRequest::Export { request },
            VerificationControlResponse::Exported {
                evidence,
                export_digest,
            },
        ) => {
            evidence.request == *request
                && evidence
                    .digest()
                    .is_ok_and(|digest| digest.to_string() == *export_digest)
        }
        (
            VerificationControlRequest::Run { request },
            VerificationControlResponse::Executed {
                record,
                commands_passed,
            },
        ) => {
            record.execution.request == *request
                && record.execution.validate().is_ok()
                && record.execution.commands_passed() == *commands_passed
        }
        (
            VerificationControlRequest::Status { session_id },
            VerificationControlResponse::Status {
                status,
                commands_passed,
            },
        ) => {
            let valid_record = match status {
                VerificationStatus::Completed(record) => {
                    record.execution.request.launch.session_id == *session_id
                        && record.execution.validate().is_ok()
                }
                _ => true,
            };
            valid_record
                && matches!(status, VerificationStatus::Completed(record) if record.execution.commands_passed())
                    == *commands_passed
        }
        _ => false,
    };
    if !valid {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(response)
}

/// One operator-approved Run or one controller-requested child launch.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum AuthorizationRequest {
    /// Independent startup-only Run and exact paid-dispatch prerequisite.
    Rehearsal {
        /// Closed rehearsal operation, authenticated as the operator.
        request: Box<super::rehearsal::Operation>,
    },
    /// Activate reviewed draft intent once, after current readiness checks.
    Dispatch {
        /// Non-executing policy and reviewed execution limit.
        draft: Box<RunDraft>,
    },
    /// Read the Provider hold without changing the exact approved Run.
    ProviderStatus {
        /// Approved Run identity.
        run_id: String,
        /// Digest returned by the operator's Run approval.
        expected_envelope_digest: String,
    },
    /// Persist the exact Run policy as the authenticated operator.
    Run {
        /// Exact policy the operator approves.
        envelope: Box<RunEnvelope>,
    },
    /// Persist a child grant under the exact previously returned Run digest.
    Session {
        /// Exact single-use child launch authority.
        grant: Box<GrantRequest>,
        /// Digest returned by the Run approval the controller selected.
        expected_envelope_digest: String,
    },
    /// Report one failed Bead under the approved Run's exact comment authority.
    BeadFailure {
        /// Bounded identifiers; the broker constructs the canonical comment.
        report: BeadFailureRequest,
    },
}

/// The distinct Run and Session digests a controller must retain.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum AuthorizationResponse {
    /// Exact rehearsal bindings and cryptographically checked disposition.
    Rehearsal {
        /// A ready plan grants no paid Run authority; only passed satisfies the prerequisite.
        report: Box<super::rehearsal::Report>,
    },
    /// A failed Begin or Check has no plan, receipt or authority.
    RehearsalRefused {
        /// Check that failed before startup or during readback.
        check: super::rehearsal::Check,
        /// Redacted cause, never a path or process diagnostic.
        code: super::rehearsal::Code,
    },
    /// Exact activated policy and its one-time approval.
    Dispatch {
        /// Broker-time activation of the reviewed intent.
        receipt: Box<RunDispatch>,
    },
    /// Authenticated observation of the exact Run's durable Provider hold.
    ProviderStatus {
        /// Inspected Run identity.
        run_id: String,
        /// Exact approved envelope being inspected.
        envelope_digest: String,
        /// Unlifted hold, or null when none is recorded.
        hold: Option<super::provider_requests::ProviderHold>,
    },
    /// No child was authorized because the Run is held.
    Held {
        /// Exact approved envelope of the refused child.
        envelope_digest: String,
        /// Durable cause; this response conveys no launch authority.
        hold: super::provider_requests::ProviderHold,
    },
    /// The immutable approved Run record.
    Run {
        /// Durable Run approval.
        receipt: RunAuthorization,
    },
    /// The exact child Session launch record.
    Session {
        /// Durable child Session authorization.
        receipt: ChildAuthorization,
    },
    /// At-most-once canonical Beads comment outcome.
    BeadFailure {
        /// Durable broker mutation status.
        receipt: BeadsMutationStatus,
    },
}

/// Sends one authenticated authorization request to the installed broker.
/// The caller may run this blocking exchange on a Lua `vim.system` worker.
/// Begin and Check can return an explicit refusal, including a local transport
/// timeout with unknown broker outcome. Only a matching report can advance them.
/// # Errors
/// Refuses a foreign broker, malformed response, mismatched digest or policy denial.
pub fn authorization(
    path: &Path,
    broker_uid: u32,
    authorization: &AuthorizationRequest,
    timeout: Duration,
) -> Result<AuthorizationResponse, InspectError> {
    let bytes = match exchange_document(
        path,
        broker_uid,
        &Request::Authorization {
            authorization: Box::new(authorization.clone()),
        },
        timeout,
        crate::launch_protocol::MAX_PROTOCOL_MESSAGE_BYTES,
    ) {
        Ok(bytes) => bytes,
        // A connected, blocking Unix stream can report SO_RCVTIMEO/SO_SNDTIMEO
        // as EAGAIN. A connect refusal (including backlog EAGAIN) is separate.
        Err(ExchangeError::Frame(error))
            if prepares_rehearsal(authorization)
                && matches!(
                    error.kind(),
                    io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock
                ) =>
        {
            return Ok(AuthorizationResponse::RehearsalRefused {
                check: super::rehearsal::Check::Transport,
                code: super::rehearsal::Code::Timeout,
            });
        }
        Err(error) => return Err(error.into()),
    };
    authorization_response(authorization, &bytes)
}

fn prepares_rehearsal(request: &AuthorizationRequest) -> bool {
    use super::rehearsal::Operation;
    matches!(request, AuthorizationRequest::Rehearsal { request }
        if matches!(request.as_ref(), Operation::Begin { .. } | Operation::Check { .. }))
}

fn authorization_response(
    authorization: &AuthorizationRequest,
    bytes: &[u8],
) -> Result<AuthorizationResponse, InspectError> {
    let response: AuthorizationResponse =
        serde_json::from_slice(bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if serde_json::to_vec(&response).map_err(|_| InspectError::StatusUnavailable)? != bytes {
        return Err(InspectError::StatusUnavailable);
    }
    let matches = match (authorization, &response) {
        (_, AuthorizationResponse::RehearsalRefused { check, .. }) => {
            prepares_rehearsal(authorization)
                && !matches!(check, super::rehearsal::Check::Transport)
        }
        (AuthorizationRequest::Rehearsal { .. }, AuthorizationResponse::Rehearsal { report }) => {
            report.schema == "louiselm.run-rehearsal/1"
        }
        (
            AuthorizationRequest::ProviderStatus {
                run_id,
                expected_envelope_digest,
            },
            AuthorizationResponse::ProviderStatus {
                run_id: observed,
                envelope_digest,
                hold,
            },
        ) => {
            run_id == observed
                && expected_envelope_digest == envelope_digest
                && hold.as_ref().is_none_or(|hold| hold.run_id == *run_id)
        }
        (
            AuthorizationRequest::Session {
                grant,
                expected_envelope_digest,
            },
            AuthorizationResponse::Held {
                envelope_digest,
                hold,
            },
        ) => grant.request.run_id == hold.run_id && expected_envelope_digest == envelope_digest,
        (AuthorizationRequest::Dispatch { draft }, AuthorizationResponse::Dispatch { receipt }) => {
            receipt.schema == "louiselm.broker.run-dispatch/1"
                && draft
                    .digest()
                    .is_ok_and(|digest| digest.to_string() == receipt.draft_digest)
                && draft
                    .activate(receipt.dispatched_at_ms)
                    .is_ok_and(|envelope| envelope == receipt.envelope)
                && receipt.authorization.schema == "louiselm.broker.run-authorization/1"
                && receipt.authorization.run_id == draft.envelope.run_id
                && receipt.authorization.envelope_revision == draft.envelope.envelope_revision
                && receipt.authorization.envelope_digest
                    == Digest::of(&receipt.envelope.canonical_bytes()).to_string()
        }
        (AuthorizationRequest::Run { envelope }, AuthorizationResponse::Run { receipt }) => {
            receipt.schema == "louiselm.broker.run-authorization/1"
                && receipt.run_id == envelope.run_id
                && receipt.envelope_revision == envelope.envelope_revision
                && receipt.envelope_digest
                    == crate::Digest::of(&envelope.canonical_bytes()).to_string()
        }
        (
            AuthorizationRequest::Session {
                grant,
                expected_envelope_digest,
            },
            AuthorizationResponse::Session { receipt },
        ) => {
            receipt.schema == "louiselm.broker.child-authorization/1"
                && receipt.run_id == grant.request.run_id
                && receipt.session_id == grant.request.session_id
                && receipt.authorization_id == grant.request.authorization_id
                && receipt.envelope_revision == grant.request.envelope_revision
                && receipt.request_digest == grant.request.digest().to_string()
                && receipt.envelope_digest == *expected_envelope_digest
        }
        (
            AuthorizationRequest::BeadFailure { report },
            AuthorizationResponse::BeadFailure { receipt },
        ) => report.valid() && receipt.valid() && receipt.request_id == report.request_id,
        _ => false,
    };
    if !matches {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(response)
}

/// A bounded authenticated Provider budget extension exchange.
///
/// # Errors
/// Transport errors are distinct from typed broker policy refusals in the result.
pub fn provider_extension(
    path: &Path,
    broker_uid: u32,
    session_id: &str,
    request: &super::provider_extension::ExtensionRequest,
    timeout: Duration,
) -> Result<
    Result<super::provider_extension::ExtensionOutcome, super::provider_extension::ExtensionError>,
    InspectError,
> {
    validate_subject(session_id)?;
    let bytes = exchange(
        path,
        broker_uid,
        &Request::ProviderExtension {
            session_id: session_id.into(),
            request: request.clone(),
        },
        timeout,
    )?;
    let reply: Result<
        super::provider_extension::ExtensionOutcome,
        super::provider_extension::ExtensionError,
    > = serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if serde_json::to_vec(&reply).map_err(|_| InspectError::StatusUnavailable)? != bytes {
        return Err(InspectError::StatusUnavailable);
    }
    if let Ok(outcome) = &reply
        && (outcome.schema != super::provider_extension::OUTCOME_SCHEMA
            || outcome.session_id != session_id
            || outcome.extension.request != *request)
    {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(reply)
}

/// A bounded authenticated conformance-waiver exchange.
/// # Errors
/// Transport errors are distinct from typed broker policy refusals in the result.
pub fn conformance_waiver(
    path: &Path,
    broker_uid: u32,
    session_id: &str,
    request: &super::waiver::Request,
    timeout: Duration,
) -> Result<Result<super::waiver::Outcome, super::waiver::WaiverError>, InspectError> {
    validate_subject(session_id)?;
    let bytes = exchange(
        path,
        broker_uid,
        &Request::Waiver {
            session_id: session_id.into(),
            request: request.clone(),
        },
        timeout,
    )?;
    let reply: Result<super::waiver::Outcome, super::waiver::WaiverError> =
        serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if serde_json::to_vec(&reply).map_err(|_| InspectError::StatusUnavailable)? != bytes {
        return Err(InspectError::StatusUnavailable);
    }
    if let Ok(outcome) = &reply {
        if outcome.schema != "louiselm.conformance-waiver-outcome/1"
            || outcome.session_id != session_id
            || outcome
                .plan
                .as_ref()
                .is_some_and(|plan| plan.session_id != session_id)
            || outcome
                .receipt
                .as_ref()
                .is_some_and(|receipt| receipt.plan.session_id != session_id)
            || outcome.active && outcome.receipt.is_none()
        {
            return Err(InspectError::StatusUnavailable);
        }
        if let Some(receipt) = &outcome.receipt {
            let bytes = serde_json::to_vec(&(&receipt.plan, receipt.approved_at_ms))
                .map_err(|_| InspectError::StatusUnavailable)?;
            if outcome.plan.as_ref() != Some(&receipt.plan)
                || receipt.digest != crate::Digest::of(&bytes).to_string()
                || receipt.approved_at_ms >= receipt.plan.proposal.expires_at_ms
            {
                return Err(InspectError::StatusUnavailable);
            }
        }
        let matches = match request {
            super::waiver::Request::Inspect => true,
            super::waiver::Request::Plan { proposal } => outcome
                .plan
                .as_ref()
                .is_some_and(|plan| plan.proposal == *proposal),
            super::waiver::Request::Apply { plan_digest } => {
                outcome.receipt.is_some()
                    && outcome
                        .plan
                        .as_ref()
                        .is_some_and(|plan| plan.digest == *plan_digest)
            }
            super::waiver::Request::Result { plan_digest } => outcome
                .plan
                .as_ref()
                .is_some_and(|plan| plan.digest == *plan_digest),
            super::waiver::Request::Revoke { receipt_digest } => {
                !outcome.active
                    && outcome
                        .receipt
                        .as_ref()
                        .is_some_and(|receipt| receipt.digest == *receipt_digest)
            }
        };
        if !matches {
            return Err(InspectError::StatusUnavailable);
        }
    }
    Ok(reply)
}

/// Inspects retained workspace evidence or changes its explicit pin. Available
/// after supervisor exit; blocking and authenticated as the installed operator.
/// # Errors
/// Refuses malformed requests, foreign peers, corrupt state or pins after deletion.
pub fn workspace_retention(
    path: &Path,
    broker_uid: u32,
    session_id: &str,
    pin: Option<bool>,
    timeout: Duration,
) -> Result<crate::workspace::retention::RetentionInspection, InspectError> {
    validate_subject(session_id)?;
    let bytes = exchange(
        path,
        broker_uid,
        &Request::WorkspaceRetention {
            session_id: session_id.into(),
            pin,
        },
        timeout,
    )?;
    let inspection: crate::workspace::retention::RetentionInspection =
        serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    inspection
        .record
        .validate()
        .map_err(|_| InspectError::StatusUnavailable)?;
    if inspection.record.launch.session_id != session_id
        || pin.is_some_and(|pin| inspection.record.pinned != pin)
        || serde_json::to_vec(&inspection).map_err(|_| InspectError::StatusUnavailable)? != bytes
    {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(inspection)
}

/// Inspects or reconciles an existing Beads operation as the authenticated operator.
/// Blocks for one bounded exchange; no decision invokes `br`, grants authority,
/// refunds budget or changes the original outcome. Evidence digests identify
/// independently retained operator evidence, not machine-verified proof of effect.
/// # Errors
/// Refuses malformed identity/evidence, foreign peers, unavailable state or conflicting decisions.
pub fn beads_mutation(
    path: &Path,
    broker_uid: u32,
    operation_id: &str,
    decision: Option<&BeadsControlDecision>,
    timeout: Duration,
) -> Result<BeadsInspection, InspectError> {
    if !super::attention::canonical_uuid(operation_id)
        || decision.as_ref().is_some_and(|value| !value.valid())
    {
        return Err(InspectError::InvalidRequest);
    }
    let bytes = exchange(
        path,
        broker_uid,
        &Request::Beads {
            operation_id: operation_id.into(),
            decision: decision.cloned(),
        },
        timeout,
    )?;
    let result: BeadsInspection =
        serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    let confirmed = match (&decision, &result.detail) {
        (None, _)
        | (
            Some(BeadsControlDecision::Dismiss),
            BeadsInspectionDetail::Escalation {
                dismissed: true, ..
            },
        ) => true,
        (
            Some(BeadsControlDecision::Reconcile {
                outcome,
                evidence_digest,
            }),
            BeadsInspectionDetail::Mutation {
                resolution: Some(value),
                ..
            },
        ) => value.outcome == *outcome && value.evidence_digest == *evidence_digest,
        _ => false,
    };
    if result.operation_id != operation_id || !result.valid() || !confirmed {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(result)
}

/// Checks the same bounded Session identifier accepted by durable broker records.
///
/// # Errors
/// Returns `InvalidRequest` without connecting or reading installed authority.
pub fn validate_subject(session_id: &str) -> Result<(), InspectError> {
    if super::is_record_identifier(session_id) {
        Ok(())
    } else {
        Err(InspectError::InvalidRequest)
    }
}

fn validate_dependency_approval(
    session_id: &str,
    approve: Option<&[String]>,
) -> Result<(), InspectError> {
    validate_subject(session_id)?;
    if approve.is_some_and(|ids| {
        ids.is_empty()
            || ids.len() > 32
            || ids.iter().collect::<std::collections::BTreeSet<_>>().len() != ids.len()
            || ids
                .iter()
                .any(|id| !crate::Digest::parse(id).is_ok_and(|digest| digest.to_string() == *id))
    }) {
        return Err(InspectError::InvalidRequest);
    }
    Ok(())
}

/// Inspects or approves a bounded batch of exact dependency candidates locally.
/// No fetch is started; unattended Runs reject approval requests.
/// # Errors
/// Refuses invalid input, unauthenticated peers, unknown subjects or malformed replies.
pub fn dependencies(
    path: &Path,
    broker_uid: u32,
    session_id: &str,
    approve: Option<Vec<String>>,
    timeout: Duration,
) -> Result<super::DependencyInspection, InspectError> {
    validate_dependency_approval(session_id, approve.as_deref())?;
    let expected = approve.clone().unwrap_or_default();
    let bytes = exchange(
        path,
        broker_uid,
        &Request::Dependencies {
            session_id: session_id.into(),
            approve,
        },
        timeout,
    )?;
    let view: super::DependencyInspection =
        serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if view.session_id != session_id
        || view.envelope_revision == 0
        || view.pending.len() > 32
        || view.approved != expected
        || view.pending.iter().any(|entry| {
            !entry
                .candidate
                .id()
                .is_ok_and(|id| id == entry.candidate_id)
        })
    {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(view)
}

/// Performs one blocking, bounded read-only query as the current operator.
/// Authenticates the broker kernel UID and validates exact canonical output.
///
/// # Errors
/// Returns a typed identity, request, availability or broker refusal.
pub fn inspect(
    path: &Path,
    broker_uid: u32,
    session_id: &str,
    timeout: Duration,
) -> Result<SessionStatus, InspectError> {
    validate_subject(session_id)?;
    let bytes = exchange(
        path,
        broker_uid,
        &Request::Inspect {
            session_id: session_id.into(),
        },
        timeout,
    )?;
    let status =
        SessionStatus::parse_canonical(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if status.session_id != session_id {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(status)
}

/// Read exact historical conformance evidence as the authenticated operator.
/// This blocking bounded exchange runs no probes and grants no authority.
/// # Errors
/// Returns typed authentication, subject, transport or evidence refusal.
pub fn inspect_conformance(
    path: &Path,
    broker_uid: u32,
    session_id: &str,
    timeout: Duration,
) -> Result<ConformanceInspection, InspectError> {
    validate_subject(session_id)?;
    let bytes = exchange(
        path,
        broker_uid,
        &Request::Conformance {
            session_id: session_id.into(),
        },
        timeout,
    )?;
    let evidence = ConformanceInspection::parse_canonical(&bytes)
        .map_err(|_| InspectError::StatusUnavailable)?;
    if evidence.session_id != session_id {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(evidence)
}

/// Authenticated action dispatched only after validating the closed wire record.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SkillAction {
    /// Metadata lookup or explicit negative decision.
    Control(Option<SkillRequestOutcome>),
    /// Request the pending private candidate.
    Profile,
    /// Order signing before later decisions.
    Reserve,
    /// Check the exact reservation without changing it.
    InspectSigning,
}

/// Separate private reply from metadata, including on the operator channel.
pub enum SkillReply {
    /// Ordinary requests carry only status.
    Status(SkillRequestStatus),
    /// Returned only for an explicit candidate request.
    Profile(PendingProfile),
}

impl SkillReply {
    fn status_bytes(self) -> Result<Vec<u8>, InspectError> {
        let Self::Status(status) = self else {
            return Err(InspectError::StatusUnavailable);
        };
        serde_json::to_vec(&status).map_err(|_| InspectError::StatusUnavailable)
    }
}

/// Fetches a pending Operator profile from the authenticated local broker.
/// # Errors
/// Refuses a foreign broker, wrong operation, missing or changed content.
pub fn skill_profile(
    path: &Path,
    broker_uid: u32,
    operation_id: &str,
    digest: &Digest,
) -> Result<ProfileCandidate, InspectError> {
    if !super::attention::canonical_uuid(operation_id) {
        return Err(InspectError::InvalidRequest);
    }
    let bytes = exchange(
        path,
        broker_uid,
        &Request::Profile {
            operation_id: operation_id.into(),
        },
        TIMEOUT,
    )?;
    let PendingProfile { status, profile } =
        serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if !status.valid()
        || status.operation_id != operation_id
        || status.outcome != SkillRequestOutcome::Pending
        || status.subject != crate::skill_request::SkillSubject::Supply
        || !status.packages.contains(&digest.to_string())
        || profile.package().as_ref() != Some(digest)
    {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(profile)
}

/// Inspects, rejects or cancels one durable request through the operator endpoint.
/// Retries name the same operation; no decision grants Admission or Resume.
/// # Errors
/// Returns typed authentication, request, storage or transport refusal.
pub fn skill_request(
    path: &Path,
    broker_uid: u32,
    operation_id: &str,
    outcome: Option<SkillRequestOutcome>,
    timeout: Duration,
) -> Result<SkillRequestStatus, InspectError> {
    if !super::attention::canonical_uuid(operation_id)
        || outcome.is_some_and(|value| {
            !matches!(
                value,
                SkillRequestOutcome::Rejected | SkillRequestOutcome::Cancelled
            )
        })
    {
        return Err(InspectError::InvalidRequest);
    }
    let bytes = exchange(
        path,
        broker_uid,
        &Request::Skill {
            operation_id: operation_id.into(),
            outcome,
        },
        timeout,
    )?;
    let status: SkillRequestStatus =
        serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if !status.valid()
        || status.operation_id != operation_id
        || outcome.is_some_and(|expected| {
            status.outcome != expected
                && !matches!(
                    status.outcome,
                    SkillRequestOutcome::Pending
                        | SkillRequestOutcome::Approved
                        | SkillRequestOutcome::Superseded
                )
        })
    {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(status)
}

/// Reserves a single linked signing attempt through the authenticated broker.
/// A lost reply or failed signing leaves the request pending for reconciliation;
/// retrying the reservation cannot authorize another signature.
/// # Errors
/// Refuses ended, already reserved, unauthenticated or unavailable requests.
pub fn reserve_skill_signing(
    path: &Path,
    broker_uid: u32,
    operation_id: &str,
    sources: &[String],
    timeout: Duration,
) -> Result<SkillRequestStatus, InspectError> {
    signing_request(path, broker_uid, operation_id, sources, false, timeout)
}

/// Confirms the source set of an existing linked signing reservation.
/// # Errors
/// Refuses absent, mismatched, unauthenticated or unavailable reservations.
pub fn inspect_skill_signing(
    path: &Path,
    broker_uid: u32,
    operation_id: &str,
    sources: &[String],
    timeout: Duration,
) -> Result<SkillRequestStatus, InspectError> {
    signing_request(path, broker_uid, operation_id, sources, true, timeout)
}

fn signing_request(
    path: &Path,
    broker_uid: u32,
    operation_id: &str,
    sources: &[String],
    inspect: bool,
    timeout: Duration,
) -> Result<SkillRequestStatus, InspectError> {
    if !valid_signing_sources(operation_id, sources) {
        return Err(InspectError::InvalidRequest);
    }
    let bytes = exchange(
        path,
        broker_uid,
        &Request::SkillSigning {
            operation_id: operation_id.into(),
            sources: sources.to_vec(),
            inspect,
        },
        timeout,
    )?;
    let status: SkillRequestStatus =
        serde_json::from_slice(&bytes).map_err(|_| InspectError::StatusUnavailable)?;
    if !status.valid()
        || status.operation_id != operation_id
        || (!inspect && status.outcome != SkillRequestOutcome::Pending)
    {
        return Err(InspectError::StatusUnavailable);
    }
    Ok(status)
}

fn valid_signing_sources(operation_id: &str, sources: &[String]) -> bool {
    super::attention::canonical_uuid(operation_id)
        && sources.len() <= 32
        && sources.windows(2).all(|pair| pair[0] < pair[1])
        && sources
            .iter()
            .all(|source| source != operation_id && super::attention::canonical_uuid(source))
}

fn exchange(
    path: &Path,
    broker_uid: u32,
    request: &Request,
    timeout: Duration,
) -> Result<Vec<u8>, InspectError> {
    let max = if matches!(request, Request::Conformance { .. }) {
        MAX_INSPECTION_BYTES
    } else {
        crate::launch_protocol::MAX_PROTOCOL_MESSAGE_BYTES
    };
    exchange_document(path, broker_uid, request, timeout, max).map_err(Into::into)
}

enum ExchangeError {
    Operator(InspectError),
    Frame(io::Error),
}

impl From<InspectError> for ExchangeError {
    fn from(error: InspectError) -> Self {
        Self::Operator(error)
    }
}

impl From<ExchangeError> for InspectError {
    fn from(error: ExchangeError) -> Self {
        match error {
            ExchangeError::Operator(error) => error,
            ExchangeError::Frame(_) => Self::BrokerUnavailable,
        }
    }
}

fn exchange_document(
    path: &Path,
    broker_uid: u32,
    request: &impl Serialize,
    timeout: Duration,
    max: usize,
) -> Result<Vec<u8>, ExchangeError> {
    let deadline = Instant::now()
        .checked_add(timeout)
        .ok_or(InspectError::InvalidRequest)?;
    let mut stream = wire::connect(path).map_err(|error| {
        if error.kind() == io::ErrorKind::PermissionDenied {
            InspectError::AuthenticationRefused
        } else {
            InspectError::BrokerUnavailable
        }
    })?;
    if peer_uid(&stream)? != broker_uid {
        return Err(InspectError::AuthenticationRefused.into());
    }
    let ready = wire::read(&mut stream, deadline).map_err(ExchangeError::Frame)?;
    if let Some(error) = InspectError::parse(&ready) {
        return Err(error.into());
    }
    if ready != READY {
        return Err(InspectError::BrokerUnavailable.into());
    }
    let bytes = serde_json::to_vec(&request).map_err(|_| InspectError::InvalidRequest)?;
    wire::write(&mut stream, &bytes, deadline).map_err(ExchangeError::Frame)?;
    let bytes = wire::read_bounded(&mut stream, deadline, max).map_err(ExchangeError::Frame)?;
    if let Some(error) = InspectError::parse(&bytes) {
        return Err(error.into());
    }
    Ok(bytes)
}

fn peer_uid(stream: &UnixStream) -> Result<u32, InspectError> {
    rustix::net::sockopt::socket_peercred(stream)
        .map(|peer| peer.uid.as_raw())
        .map_err(|_| InspectError::AuthenticationRefused)
}

/// Owns the daemon-created operator listener. The caller owns its serving thread.
/// The installed caller must hold the broker state lock, validate trusted path
/// ancestors and use the fixed endpoint. No Session is read during construction.
pub struct OperatorServer {
    listener: UnixListener,
    operator_uid: u32,
    path: PathBuf,
    inode: u64,
}

impl OperatorServer {
    /// Hands one kernel-authenticated operator stream to the saved-result service.
    /// The service owns the stream and its complete preview/commit transaction.
    /// # Errors
    /// Returns listener failure; malformed or disconnected clients are isolated.
    pub fn serve_promotion_once(
        &self,
        handoff: impl FnOnce(&str, UnixStream) -> Result<(), InspectError>,
    ) -> io::Result<()> {
        let (mut stream, _) = self.listener.accept()?;
        let deadline = Instant::now() + TIMEOUT;
        let result = (|| {
            if peer_uid(&stream)? != self.operator_uid {
                return Err(InspectError::AuthenticationRefused);
            }
            wire::write(&mut stream, READY, deadline).map_err(|_| InspectError::InvalidRequest)?;
            let bytes =
                wire::read(&mut stream, deadline).map_err(|_| InspectError::InvalidRequest)?;
            let Request::Promotion { result_id } =
                serde_json::from_slice(&bytes).map_err(|_| InspectError::InvalidRequest)?
            else {
                return Err(InspectError::InvalidRequest);
            };
            validate_subject(&result_id)?;
            handoff(
                &result_id,
                stream
                    .try_clone()
                    .map_err(|_| InspectError::StatusUnavailable)?,
            )
        })();
        if let Err(error) = result {
            let _ = wire::write(&mut stream, &error.canonical_bytes(), deadline);
        }
        Ok(())
    }
    /// Binds below an existing directory owned by this broker and not writable
    /// by other identities. Under the caller's singleton state lock, a refused
    /// stale socket may be removed; live listeners and foreign paths are preserved.
    ///
    /// # Errors
    /// Refuses foreign/linked paths, insecure directories or unavailable sockets.
    pub fn bind(path: &Path, operator_uid: u32) -> io::Result<Self> {
        let parent = path
            .parent()
            .ok_or_else(|| io::Error::other("missing endpoint parent"))?;
        let uid = rustix::process::geteuid().as_raw();
        let metadata = fs::symlink_metadata(parent)?;
        if !metadata.is_dir() || metadata.uid() != uid || metadata.mode() & 0o022 != 0 {
            return Err(io::Error::other("untrusted endpoint directory"));
        }
        match fs::symlink_metadata(path) {
            Ok(metadata) => {
                if !metadata.file_type().is_socket() || metadata.uid() != uid {
                    return Err(io::Error::other("untrusted endpoint path"));
                }
                match wire::connect(path) {
                    Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {
                        fs::remove_file(path)?;
                    }
                    _ => return Err(io::Error::other("endpoint already in use")),
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        let listener = UnixListener::bind(path)?;
        // Anyone may connect to receive a typed refusal; only the kernel-pinned
        // operator reaches a request read or Session lookup.
        fs::set_permissions(path, fs::Permissions::from_mode(0o666))?;
        let inode = fs::symlink_metadata(path)?.ino();
        Ok(Self {
            listener,
            operator_uid,
            path: path.to_owned(),
            inode,
        })
    }

    /// Serves one peer synchronously, authenticating before reading its request.
    /// Client failures do not terminate the listener. The handler must finish
    /// within the supplied absolute deadline and serialize with the Session owner.
    ///
    /// # Errors
    /// Returns listener failure; refused or disconnected clients are isolated.
    #[expect(
        clippy::too_many_arguments,
        clippy::too_many_lines,
        reason = "One bounded authenticated exchange explicitly routes each typed operation; keep the security boundary together without a mutable handler registry."
    )]
    pub fn serve_once(
        &self,
        lifecycle: impl FnOnce(
            &LifecycleRequest,
            Instant,
        ) -> Result<
            Result<crate::launch_receipt::SignedReceipt, crate::launch_protocol::ProtocolError>,
            InspectError,
        >,
        launch_inputs: impl FnOnce(&LaunchInputsRequest) -> Result<LaunchInputBinding, InspectError>,
        verification: impl FnOnce(
            &VerificationControlRequest,
            Instant,
        ) -> Result<VerificationControlResponse, InspectError>,
        authorization: impl FnOnce(&AuthorizationRequest) -> Result<AuthorizationResponse, InspectError>,
        dependencies: impl FnOnce(
            &str,
            Option<&[String]>,
        ) -> Result<super::DependencyInspection, InspectError>,
        lookup: impl FnOnce(&str, Instant) -> Result<SessionStatus, InspectError>,
        conformance: impl FnOnce(&str) -> Result<ConformanceInspection, InspectError>,
        skill: impl FnOnce(&str, SkillAction, &[String]) -> Result<SkillReply, InspectError>,
        beads: impl FnOnce(&str, Option<&BeadsControlDecision>) -> Result<BeadsInspection, InspectError>,
        retention: impl FnOnce(
            &str,
            Option<bool>,
        )
            -> Result<crate::workspace::retention::RetentionInspection, InspectError>,
        waiver: impl FnOnce(
            &str,
            &super::waiver::Request,
            Instant,
        ) -> Result<super::waiver::Outcome, super::waiver::WaiverError>,
        extension: impl FnOnce(
            &str,
            &super::provider_extension::ExtensionRequest,
            Instant,
        ) -> Result<
            super::provider_extension::ExtensionOutcome,
            super::provider_extension::ExtensionError,
        >,
    ) -> io::Result<()> {
        let (mut stream, _) = self.listener.accept()?;
        let mut deadline = Instant::now() + TIMEOUT;
        let result = (|| {
            if peer_uid(&stream)? != self.operator_uid {
                return Err(InspectError::AuthenticationRefused);
            }
            wire::write(&mut stream, READY, deadline).map_err(|_| InspectError::InvalidRequest)?;
            let bytes =
                wire::read(&mut stream, deadline).map_err(|_| InspectError::InvalidRequest)?;
            let request: Request =
                serde_json::from_slice(&bytes).map_err(|_| InspectError::InvalidRequest)?;
            if matches!(request, Request::Verification { .. }) {
                deadline = Instant::now() + VERIFICATION_TIMEOUT;
            }
            if Instant::now() >= deadline {
                return Err(InspectError::StatusUnavailable);
            }
            match request {
                Request::Lifecycle { request } => {
                    validate_lifecycle_request(&request)?;
                    serde_json::to_vec(&lifecycle(&request, deadline)?)
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::LaunchInputs { request } => {
                    request.validate()?;
                    serde_json::to_vec(&launch_inputs(&request)?)
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::Promotion { .. } => Err(InspectError::InvalidRequest),
                Request::Verification { request } => {
                    serde_json::to_vec(&verification(&request, deadline)?)
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::Authorization {
                    authorization: request,
                } => serde_json::to_vec(&authorization(&request)?)
                    .map_err(|_| InspectError::StatusUnavailable),
                Request::Waiver {
                    session_id,
                    request,
                } => {
                    validate_subject(&session_id)?;
                    serde_json::to_vec(&waiver(&session_id, &request, deadline))
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::ProviderExtension {
                    session_id,
                    request,
                } => {
                    validate_subject(&session_id)?;
                    serde_json::to_vec(&extension(&session_id, &request, deadline))
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::Dependencies {
                    session_id,
                    approve,
                } => {
                    validate_dependency_approval(&session_id, approve.as_deref())?;
                    serde_json::to_vec(&dependencies(&session_id, approve.as_deref())?)
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::WorkspaceRetention { session_id, pin } => {
                    validate_subject(&session_id)?;
                    serde_json::to_vec(&retention(&session_id, pin)?)
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::Beads {
                    operation_id,
                    decision,
                } => {
                    if !super::attention::canonical_uuid(&operation_id)
                        || decision.as_ref().is_some_and(|value| !value.valid())
                    {
                        return Err(InspectError::InvalidRequest);
                    }
                    serde_json::to_vec(&beads(&operation_id, decision.as_ref())?)
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::Inspect { session_id } => {
                    validate_subject(&session_id)?;
                    Ok(lookup(&session_id, deadline)?.canonical_bytes())
                }
                Request::Conformance { session_id } => {
                    validate_subject(&session_id)?;
                    conformance(&session_id)?
                        .canonical_bytes()
                        .map_err(|_| InspectError::StatusUnavailable)
                }
                Request::Skill {
                    operation_id,
                    outcome,
                } => {
                    if !super::attention::canonical_uuid(&operation_id)
                        || outcome.is_some_and(|value| {
                            !matches!(
                                value,
                                SkillRequestOutcome::Rejected | SkillRequestOutcome::Cancelled
                            )
                        })
                    {
                        return Err(InspectError::InvalidRequest);
                    }
                    skill(&operation_id, SkillAction::Control(outcome), &[])?.status_bytes()
                }
                Request::Profile { operation_id } => {
                    if !super::attention::canonical_uuid(&operation_id) {
                        return Err(InspectError::InvalidRequest);
                    }
                    let SkillReply::Profile(pending) =
                        skill(&operation_id, SkillAction::Profile, &[])?
                    else {
                        return Err(InspectError::StatusUnavailable);
                    };
                    serde_json::to_vec(&pending).map_err(|_| InspectError::StatusUnavailable)
                }
                Request::SkillSigning {
                    operation_id,
                    sources,
                    inspect,
                } => {
                    if !valid_signing_sources(&operation_id, &sources) {
                        return Err(InspectError::InvalidRequest);
                    }
                    let action = if inspect {
                        SkillAction::InspectSigning
                    } else {
                        SkillAction::Reserve
                    };
                    skill(&operation_id, action, &sources)?.status_bytes()
                }
            }
        })();
        let bytes = result.unwrap_or_else(InspectError::canonical_bytes);
        // A vanished reader never rolls back a durable decision. Retrying names
        // the same operation and cannot reopen a terminal request.
        let _ = wire::write(&mut stream, &bytes, deadline);
        Ok(())
    }
}

impl Drop for OperatorServer {
    fn drop(&mut self) {
        if let Ok(metadata) = fs::symlink_metadata(&self.path)
            && metadata.file_type().is_socket()
            && metadata.ino() == self.inode
        {
            // Best-effort name cleanup only. Startup validates stale sockets;
            // failure cannot authorize a peer or permit concurrent state ownership.
            let _ = fs::remove_file(&self.path);
        }
    }
}

#[cfg(test)]
mod promotion_tests {
    #![allow(clippy::unwrap_used, reason = "Fixture failures abort tests.")]

    use super::*;
    use std::{os::unix::fs::PermissionsExt, thread};

    #[test]
    fn authenticated_promotion_stream_reaches_exact_saved_result() {
        let root = tempfile::tempdir().unwrap();
        fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).unwrap();
        let path = root.path().join("promotion.sock");
        let uid = rustix::process::geteuid().as_raw();
        let server = OperatorServer::bind(&path, uid).unwrap();
        let worker = thread::spawn(move || {
            server
                .serve_promotion_once(|id, mut stream| {
                    assert_eq!(id, "saved-one");
                    wire::write(&mut stream, b"exact-preview", Instant::now() + TIMEOUT)
                        .map_err(|_| InspectError::StatusUnavailable)
                })
                .unwrap();
        });
        let mut stream = promotion_stream(&path, uid, "saved-one").unwrap();
        assert_eq!(
            wire::read(&mut stream, Instant::now() + TIMEOUT).unwrap(),
            b"exact-preview"
        );
        worker.join().unwrap();
    }
}
