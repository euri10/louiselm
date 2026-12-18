//! Lifecycle requests on the broker's retained, authenticated supervisor channel.

use super::{BrokerError, BrokerService, BrokerSession, receive, send};
use crate::{
    broker::lifecycle::LifecycleCaller,
    launch::PROTOCOL_VERSION,
    launch_protocol::{
        CommandMessage, CommandOperation, CompletedRequest, ErrorCode, GuardResumeRequest,
        LifecycleRequest, ProtocolError, ProtocolMessage, ResponseResult, ResumeAuthorization,
        ResumeRequest, STATUS_REQUEST_SCHEMA, SessionStatus, StatusRequest, SupervisorStatus,
        evaluate_request,
    },
    launch_receipt::{SessionState, SignedReceipt},
    launch_transport::{AuthenticatedPacket, LauncherPacket},
};

impl BrokerService {
    /// Reads an exact recorded lifecycle result after signed terminal cleanup.
    /// No supervisor channel or new intent is created, and a historical receipt
    /// is not a claim of current liveness. Unresolved work is never replayed.
    /// # Errors
    /// Refuses foreign callers/subjects, conflicting bytes, recorded policy
    /// failures, unknown Sessions and untrusted or revoked receipt history.
    pub fn recorded_lifecycle_result(
        &self,
        caller: &LifecycleCaller,
        request: &LifecycleRequest,
        now_ms: u64,
    ) -> Result<Option<SignedReceipt>, BrokerError> {
        request.validate()?;
        let authorization = self
            .authorizations
            .consumed_for_session(&request.session_id)?
            .ok_or(BrokerError::UnknownAuthorization)?
            .launch_authorization();
        if authorization.session_id != request.session_id || authorization.run_id != request.run_id
        {
            return Err(ProtocolError::new(ErrorCode::SubjectMismatch, None, None).into());
        }
        if authorization.envelope_revision != request.envelope_revision {
            return Err(ProtocolError::new(ErrorCode::EnvelopeRevisionMismatch, None, None).into());
        }
        if !caller.permits(&authorization, request, now_ms) {
            return Err(ProtocolError::new(ErrorCode::InvalidRequest, None, None).into());
        }
        self.check_history(&request.session_id)?;
        let receipts = self.history_result(
            &request.session_id,
            self.receipts.inspection_chain(&authorization),
        )?;
        if receipts
            .last()
            .is_none_or(|receipt| receipt.payload.resulting_state != SessionState::Terminal)
        {
            return Ok(None);
        }
        let result = self.lifecycle.recorded_result(caller, request, &receipts);
        self.check_history(&request.session_id)?;
        result
    }

    /// Revokes broker approvals before requesting an authorized quarantine Park.
    /// Revocation uses the existing command owner; no grants are reconstructed.
    /// A send only requests enforcement, and the signed Park receipt proves it.
    ///
    /// # Errors
    /// Refuses wrong action/caller or failed persistence, revocation or Park.
    pub fn quarantine<F>(
        &self,
        session: &mut BrokerSession,
        caller: &LifecycleCaller,
        request: &LifecycleRequest,
        now_ms: u64,
        mut verify: F,
    ) -> Result<SignedReceipt, BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        let clock = std::time::Instant::now();
        request.validate()?;
        if request.action != crate::launch_protocol::LifecycleAction::Park
            || request.session_id != session.authorization.session_id
            || request.run_id != session.authorization.run_id
            || request.envelope_revision != session.authorization.envelope_revision
            || !caller.permits(&session.authorization, request, now_ms)
        {
            return Err(BrokerError::InvalidGrant);
        }
        let result = (|| {
            self.lifecycle.quarantine(&request.session_id)?;
            if session.commands.is_some() && !session.command_revocation_complete() {
                let revocation = format!(
                    "quarantine-{}",
                    crate::Digest::of(request.request_id.as_bytes()).hex()
                );
                session.revoke_commands(&revocation)?;
            }
            let current_time = now_ms
                .saturating_add(u64::try_from(clock.elapsed().as_millis()).unwrap_or(u64::MAX));
            self.request_lifecycle(session, caller, request, current_time, &mut verify)
        })();
        if result.is_err() {
            session.close();
        }
        result
    }
    /// Authorizes, persists and executes one exact lifecycle request.
    ///
    /// Run on the Session's broker worker, never concurrently with another receive.
    /// The transport is asynchronous; this worker waits with bounded deadlines and
    /// continues servicing command packets and signed receipts while awaiting replies.
    /// Caller identity/scope must come from the authenticated trusted control boundary.
    ///
    /// # Errors
    /// Returns typed authorization/CAS failures or transport/signature/storage failure.
    /// Uncertain failures close the channel and leave the durable intent unresolved.
    #[expect(
        clippy::too_many_lines,
        reason = "One durable lifecycle transaction: validation, hold, CAS preparation and guard wrapping are ordered steps of the same intent; sending and command restoration live in send_lifecycle."
    )]
    pub fn request_lifecycle<F>(
        &self,
        session: &mut BrokerSession,
        caller: &LifecycleCaller,
        request: &LifecycleRequest,
        now_ms: u64,
        mut verify: F,
    ) -> Result<SignedReceipt, BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        let clock = std::time::Instant::now();
        let current_time = || {
            now_ms.saturating_add(u64::try_from(clock.elapsed().as_millis()).unwrap_or(u64::MAX))
        };
        let result = (|| {
            request.validate()?;
            if !caller.permits(&session.authorization, request, now_ms) {
                return Err(crate::launch_protocol::ProtocolError::new(
                    crate::launch_protocol::ErrorCode::InvalidRequest,
                    None,
                    None,
                )
                .into());
            }
            let recorded = self.receipts.chain(&session.authorization.session_id)?;
            // A held Run may read an existing outcome, not execute Resume.
            // prepare still checks the exact accepted bytes and caller; only an
            // operator extension lifts the hold for new or unfinished requests.
            if request.action == crate::launch_protocol::LifecycleAction::Resume
                && self.provider_requests.held(&request.run_id)?.is_some()
                && !recorded
                    .iter()
                    .any(|receipt| receipt.payload.request_id == request.request_id)
                && self.lifecycle.failure(request)?.is_none()
            {
                return Err(crate::launch_protocol::ProtocolError::new(
                    crate::launch_protocol::ErrorCode::InvalidRequest,
                    None,
                    None,
                )
                .into());
            }
            let status = self.supervisor_status(session, &mut verify)?;
            // Status receive can append a signed suffix; use that current prefix.
            let receipts = self.receipts.chain(&session.authorization.session_id)?;
            let disposition = self.lifecycle.prepare(
                &session.authorization,
                &status,
                caller,
                request,
                current_time(),
                &receipts,
            )?;
            if let Some(receipt) = disposition.replayed_receipt()
                && request.action != crate::launch_protocol::LifecycleAction::Resume
            {
                return Ok(receipt.clone());
            }
            let replaying_resume = disposition.replayed_receipt().is_some();
            // The Running receipt describes thaw, not paired activation. Only
            // the retained owner's terminal result can complete this operation.
            // A pending retry is not a final refusal and must not be persisted.
            if replaying_resume
                && status
                    .pending_operation
                    .as_ref()
                    .is_some_and(|pending| pending.request_id == request.request_id)
            {
                return Err(ProtocolError::new(
                    ErrorCode::OperationPending,
                    Some(status.state),
                    status.broker_head.as_ref().map(|head| head.sequence),
                )
                .into());
            }
            if !caller.permits(&session.authorization, request, current_time()) {
                let error = crate::launch_protocol::ProtocolError::new(
                    crate::launch_protocol::ErrorCode::InvalidRequest,
                    Some(status.state),
                    status.broker_head.as_ref().map(|head| head.sequence),
                );
                self.lifecycle.record_failure(request, &error)?;
                return Err(error.into());
            }
            let guarded = request.action == crate::launch_protocol::LifecycleAction::Resume
                && (self.provider_ownership.guarded_session(&request.session_id) || receipts.iter().any(|receipt| matches!(
                    &receipt.payload.outcome, crate::launch_receipt::ReceiptOutcome::Start { evidence, .. }
                        if evidence.sender_guard_required
                )));
            let guard = if guarded && replaying_resume {
                // Replay the immutable wrapper, never reserve another revision.
                Some(self.lifecycle.recorded_guard_resume(request)?)
            } else if guarded {
                match self.prepare_guard_resume(session, caller, request, &status) {
                    Ok(authority) => Some(authority),
                    Err(BrokerError::Policy(error)) => {
                        self.lifecycle.record_failure(request, &error)?;
                        return Err(error.into());
                    }
                    Err(error) => return Err(error),
                }
            } else {
                None
            };
            self.send_lifecycle(
                session,
                request,
                &status,
                guard,
                replaying_resume,
                &current_time,
                &mut verify,
            )
        })();
        if result.is_ok() {
            // Stored bytes and an earlier verification do not authorize a late
            // response after key revocation. Recheck before publishing success.
            self.require_trusted_history(session, &mut verify)?;
        }
        if result.is_err() && !matches!(result, Err(BrokerError::Policy(_))) {
            session.close();
        }
        result
    }

    /// Sends one prepared lifecycle request and awaits its signed outcome. A new
    /// Resume of a reattached Session first rebuilds its audited command
    /// remainder, dropped again unless the Resume completes (louiselm-d6fv.12.5.5.2).
    #[expect(
        clippy::too_many_arguments,
        reason = "The exact prepared request, observed status and caller clock are one transaction's inputs."
    )]
    fn send_lifecycle<F>(
        &self,
        session: &mut BrokerSession,
        request: &LifecycleRequest,
        status: &SupervisorStatus,
        guard: Option<GuardResumeRequest>,
        replaying_resume: bool,
        now: &dyn Fn() -> u64,
        verify: &mut F,
    ) -> Result<SignedReceipt, BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        let restore_commands = request.action == crate::launch_protocol::LifecycleAction::Resume
            && !replaying_resume
            && session.commands.is_none()
            && self
                .cold_target(&session.authorization.session_id)?
                .is_none();
        if restore_commands {
            match self.restore_commands_for_resume(session, status, now()) {
                Ok(commands) => session.commands = commands,
                Err(BrokerError::Policy(error)) => {
                    self.lifecycle.record_failure(request, &error)?;
                    return Err(error.into());
                }
                Err(error) => return Err(error),
            }
        }
        let bytes = if request.action == crate::launch_protocol::LifecycleAction::Resume {
            let authorization = match guard {
                Some(guard) => ResumeAuthorization::Guarded(Box::new(guard)),
                None => ResumeAuthorization::Plain(request.clone()),
            };
            let sequence = session
                .commands
                .as_ref()
                .map(crate::broker::commands::CommandAuthority::principal_sequence);
            ResumeRequest::new(authorization, sequence).canonical_bytes()
        } else {
            request.canonical_bytes()
        };
        let sent = send(&session.channel, bytes)
            .and_then(|()| self.await_lifecycle_result(session, request, status, now(), verify));
        if restore_commands && sent.is_err() {
            session.commands = None;
        }
        sent
    }

    fn await_lifecycle_result<F>(
        &self,
        session: &mut BrokerSession,
        request: &LifecycleRequest,
        status: &SupervisorStatus,
        now_ms: u64,
        verify: &mut F,
    ) -> Result<SignedReceipt, BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        let clock = std::time::Instant::now();
        loop {
            let packet = receive(&session.channel)?;
            if let LauncherPacket::Response(response) = &packet.packet {
                if matches!(response.result, ResponseResult::SenderGuardClosing { .. }) {
                    self.close_provider_listener(session, packet)?;
                    continue;
                }
                if matches!(response.result, ResponseResult::SenderGuardEnrolled { .. }) {
                    self.accept_provider_listener(
                        session,
                        packet,
                        now_ms.saturating_add(
                            u64::try_from(clock.elapsed().as_millis()).unwrap_or(u64::MAX),
                        ),
                        verify,
                    )?;
                    continue;
                }
                if matches!(response.result, ResponseResult::SenderGuardActivated { .. }) {
                    self.lifecycle_packet(session, packet, verify)?;
                    continue;
                }
                if response.request_id != request.request_id {
                    return Err(BrokerError::InvalidGrant);
                }
                match &response.result {
                    ResponseResult::Receipt { receipt } => {
                        let completed = CompletedRequest::new(request, receipt.clone());
                        evaluate_request(status, Some(&completed), request)
                            .map_err(|_| BrokerError::ReceiptUnauthorized)?;
                        let stored = self.receipts.stored_bytes(&request.session_id)?;
                        if !stored
                            .iter()
                            .any(|bytes| bytes == &receipt.canonical_bytes())
                        {
                            return Err(BrokerError::ReceiptUnauthorized);
                        }
                        return Ok(receipt.clone());
                    }
                    ResponseResult::Error { error } => {
                        if let Some(authority) = self.provider_ownership.pending_resume(request) {
                            self.provider_ownership.close(&authority.scope)?;
                        }
                        self.lifecycle.record_failure(request, error)?;
                        return Err(error.clone().into());
                    }
                    _ => return Err(BrokerError::InvalidGrant),
                }
            }
            self.lifecycle_packet(session, packet, verify)?;
        }
    }

    /// Serves one read-only status request arriving on the Agent capability channel.
    ///
    /// The Agent has no lifecycle authority, so the answer always advertises no
    /// actions; it is otherwise the same composition every other consumer reads.
    /// Self-scope is enforced against this Session's own authorization, and a
    /// foreign subject is refused identically whether or not it exists, so a
    /// refusal cannot be used to probe for other Sessions.
    ///
    /// Reading status grants nothing: it never resets a budget, revives a grant
    /// or counts as recovery admission.
    ///
    /// Run at the top of the Session's broker worker, where no other receive is
    /// armed. Requests that arrive while another operation holds the worker are
    /// refused as retryable `OperationPending` instead, for the Agent to retry.
    ///
    /// # Errors
    /// Returns transport failure, or the typed refusal sent for a foreign subject.
    pub fn serve_agent_status<F>(
        &self,
        session: &mut BrokerSession,
        now_ms: u64,
        mut verify: F,
    ) -> Result<SessionStatus, BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        let clock = std::time::Instant::now();
        let result = (|| {
            let packet = receive(&session.channel)?;
            let LauncherPacket::Request(ProtocolMessage::Command(query)) = &packet.packet else {
                return Err(BrokerError::InvalidGrant);
            };
            let observed_at_ms = now_ms
                .saturating_add(u64::try_from(clock.elapsed().as_millis()).unwrap_or(u64::MAX));
            self.answer_agent_status(session, query, observed_at_ms, &mut verify)
        })();
        // A refused subject is a typed answer, not a lost channel.
        if result.is_err() && !matches!(result, Err(BrokerError::Policy(_))) {
            session.close();
        }
        result
    }

    pub(in crate::broker) fn answer_agent_status<F>(
        &self,
        session: &mut BrokerSession,
        query: &CommandMessage,
        now_ms: u64,
        verify: &mut F,
    ) -> Result<SessionStatus, BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        query.validate()?;
        if !matches!(query.operation, CommandOperation::StatusRequest {}) {
            return Err(BrokerError::InvalidGrant);
        }
        if query.session_id != session.authorization.session_id
            || query.run_id != session.authorization.run_id
        {
            // Identical refusal for a live sibling and for a Session that was
            // never authorized; the Agent learns only that it was not this one.
            let error = ProtocolError::new(ErrorCode::SubjectMismatch, None, None);
            send_agent_status_reply(
                session,
                query,
                CommandOperation::StatusRefused { error: error.code },
            )?;
            return Err(error.into());
        }
        if query.envelope_revision != session.authorization.envelope_revision {
            let error = ProtocolError::new(ErrorCode::InvalidRequest, None, None);
            send_agent_status_reply(
                session,
                query,
                CommandOperation::StatusRefused { error: error.code },
            )?;
            return Err(error.into());
        }
        let status = self.session_status(session, &LifecycleCaller::Agent, now_ms, verify)?;
        send_agent_status_reply(
            session,
            query,
            CommandOperation::StatusResult {
                status: Box::new(status.clone()),
            },
        )?;
        Ok(status)
    }

    /// Composes canonical Session status for one authenticated caller.
    ///
    /// Mechanical facts come from the supervisor over the retained channel;
    /// posture is derived from the Session's retained launch proof, recovery
    /// readiness from durable broker evidence, and advertised actions from policy.
    /// The action set is
    /// narrowed to what `caller` could actually request, and a serialized
    /// operation still in flight withdraws all of them, so status never offers
    /// a mutation the next request would refuse.
    ///
    /// Run on the Session's broker worker, never concurrently with another
    /// receive. This reads mechanical state, runs no posture evidence probes,
    /// preserves the original proof-validation time and authorizes nothing.
    ///
    /// # Errors
    /// Refuses malformed, foreign, stale-head or unavailable supervisor responses,
    /// unreadable quarantine/recovery state, or a composition the status schema rejects.
    pub fn session_status<F>(
        &self,
        session: &mut BrokerSession,
        caller: &LifecycleCaller,
        now_ms: u64,
        mut verify: F,
    ) -> Result<SessionStatus, BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        let clock = std::time::Instant::now();
        let result = (|| {
            let status = self.supervisor_status(session, &mut verify)?;
            let quarantined = self
                .lifecycle
                .is_quarantined(&session.authorization.session_id)?;
            let held = self
                .provider_requests
                .held(&session.authorization.run_id)?
                .is_some();
            // A pending operation and an advertised action contradict each other;
            // the status schema rejects the pair, so offer nothing while one runs.
            let actions = if status.pending_operation.is_some() {
                Vec::new()
            } else {
                caller.allowed_actions(
                    &session.authorization,
                    status.state,
                    quarantined || held,
                    now_ms,
                )
            };
            let observed_at_ms = now_ms
                .saturating_add(u64::try_from(clock.elapsed().as_millis()).unwrap_or(u64::MAX));
            let posture = session.posture_evidence.status(
                &status,
                quarantined,
                self.network_provider_invalidated(session)?,
                now_ms,
                observed_at_ms,
            )?;
            // The mechanical query may outlive the retained point's deadline.
            let recovery =
                self.recovery_readiness(&session.authorization.session_id, observed_at_ms)?;
            Ok(SessionStatus::compose(
                status,
                posture,
                session.posture_evidence.conformance_admission.clone(),
                recovery,
                actions,
            )?)
        })();
        if result.is_err() {
            session.close();
        }
        result
    }

    /// Reads and correlates authenticated mechanical state with the durable broker head.
    ///
    /// This is blocking broker-worker I/O, not a liveness inference from stored receipts.
    /// Authenticated guard and lifecycle packets remain serviced while awaiting status,
    /// so supervisor disposal can finish its closure handshake before responding.
    /// # Errors
    /// Refuses malformed, foreign, stale-head or unavailable supervisor responses.
    pub(in crate::broker) fn supervisor_status<F>(
        &self,
        session: &mut BrokerSession,
        mut verify: F,
    ) -> Result<SupervisorStatus, BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        self.require_trusted_history(session, &mut verify)?;
        if session.initial_guard_pending {
            // The Start ACK releases supervisor startup, not its control loop.
            // Sending status now would compete with its enrollment ACK receive.
            let result = receive(&session.channel).and_then(|packet| {
                self.accept_provider_listener(
                    session,
                    packet,
                    crate::broker::now_ms()?,
                    &mut verify,
                )
            });
            if result.is_err() {
                session.close();
            }
            result?;
        }
        let request = StatusRequest {
            schema: STATUS_REQUEST_SCHEMA.into(),
            protocol_version: PROTOCOL_VERSION,
            request_id: "broker-status".into(),
            session_id: session.authorization.session_id.clone(),
            run_id: session.authorization.run_id.clone(),
        };
        send(&session.channel, request.canonical_bytes())?;
        loop {
            let packet = receive(&session.channel)?;
            if let LauncherPacket::Response(response) = &packet.packet
                && let ResponseResult::SupervisorStatus { status } = &response.result
            {
                if response.request_id != request.request_id {
                    return Err(BrokerError::InvalidGrant);
                }
                status.validate()?;
                if status.session_id != request.session_id
                    || status.run_id != request.run_id
                    || status.envelope_revision != session.authorization.envelope_revision
                    || status.broker_head != self.receipts.head(&request.session_id)?
                {
                    return Err(BrokerError::InvalidGrant);
                }
                // A newer mechanical observation may precede its receipt, but
                // terminal signed history can never become a live Session again.
                // Reconnection and a matching head do not authorize replacement.
                if self.receipts.state(&request.session_id)? == Some(SessionState::Terminal)
                    && status.state != SessionState::Terminal
                {
                    return Err(BrokerError::InvalidGrant);
                }
                return Ok(status.clone());
            }
            self.lifecycle_packet(session, packet, &mut verify)?;
        }
    }

    pub(in crate::broker) fn lifecycle_packet<F>(
        &self,
        session: &mut BrokerSession,
        packet: AuthenticatedPacket,
        verify: &mut F,
    ) -> Result<(), BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        self.control_packet(session, packet, crate::broker::now_ms()?, verify)
            .map(|_| ())
    }
}

/// Refuses a status request that arrived while the worker holds another operation.
///
/// Answering inline would arm a receive competing with the one already waiting,
/// so the Agent is told to retry rather than served out of order. The reply is
/// retryable and carries no Session state.
///
/// # Errors
/// Returns transport failure while sending the refusal.
pub(in crate::broker) fn refuse_nested_status(
    session: &BrokerSession,
    query: &CommandMessage,
) -> Result<(), BrokerError> {
    send_agent_status_reply(
        session,
        query,
        if matches!(query.operation, CommandOperation::DependencyFetch { .. }) {
            CommandOperation::DependencyRefused {
                error: ErrorCode::OperationPending,
            }
        } else if matches!(query.operation, CommandOperation::SkillRequest { .. }) {
            CommandOperation::SkillRequestRefused {
                error: ErrorCode::OperationPending,
            }
        } else if matches!(query.operation, CommandOperation::BeadsMutation { .. }) {
            CommandOperation::BeadsMutationRefused {
                error: ErrorCode::OperationPending,
                escalation: None,
            }
        } else {
            CommandOperation::StatusRefused {
                error: ErrorCode::OperationPending,
            }
        },
    )
}

fn send_agent_status_reply(
    session: &BrokerSession,
    query: &CommandMessage,
    operation: CommandOperation,
) -> Result<(), BrokerError> {
    let reply = CommandMessage {
        session_id: session.authorization.session_id.clone(),
        run_id: session.authorization.run_id.clone(),
        envelope_revision: session.authorization.envelope_revision,
        operation,
        ..query.clone()
    };
    send(session.channel(), reply.canonical_bytes())
}
