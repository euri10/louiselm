//! Authenticated request orchestration, separate from Admission and lifecycle authority.

use super::attention::{AttentionEndpoint, AttentionSubject};
use super::service::send;
use super::skill_requests::Binding;
use super::{BrokerError, BrokerService, BrokerSession};
use crate::{
    launch_protocol::{ChannelState, CommandMessage, CommandOperation, ErrorCode},
    launch_receipt::SessionState,
    skill_request::{SkillRequestOutcome, SkillRequestStatus, SkillSubject},
};

impl BrokerService {
    pub(super) fn answer_skill_request<F>(
        &self,
        session: &mut BrokerSession,
        query: &CommandMessage,
        now_ms: u64,
        endpoint: Option<&AttentionEndpoint>,
        verify: &mut F,
    ) -> Result<(), BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        let clock = std::time::Instant::now();
        query.validate()?;
        self.require_trusted_history(session, verify)?;
        let CommandOperation::SkillRequest { request, profile } = &query.operation else {
            return Err(BrokerError::InvalidGrant);
        };
        let accepted = (|| {
            let auth = session.authorization();
            if query.session_id != auth.session_id
                || query.run_id != auth.run_id
                || query.envelope_revision != auth.envelope_revision
            {
                return Err(BrokerError::RequestMismatch);
            }
            let approved = self
                .authorizations()
                .consumed_for_session(&auth.session_id)?
                .ok_or(BrokerError::UnknownAuthorization)?;
            if !approved
                .skill_requests
                .as_ref()
                .is_some_and(|permission| permission.permits(request, now_ms))
            {
                return Err(BrokerError::InvalidGrant);
            }
            let binding = Binding {
                session_id: approved.session_id.clone(),
                run_id: approved.run_id.clone(),
                envelope_revision: approved.envelope_revision,
                controller_uid: approved.controller_uid,
            };
            if request.subject == SkillSubject::Run
                && !self.skill_requests.contains(&binding, request)?
            {
                self.refresh_run(endpoint.ok_or(BrokerError::InvalidGrant)?, &auth.run_id)?;
            }
            // Re-observe after any external read; queued lifecycle receipts win.
            let status = self.supervisor_status(session, &mut *verify)?;
            if status.state != SessionState::Running
                || status.channel_state != ChannelState::Enabled
                || status.pending_operation.is_some()
                || self.lifecycle.is_quarantined(&query.session_id)?
            {
                return Err(BrokerError::InvalidGrant);
            }
            let current = now_ms
                .saturating_add(u64::try_from(clock.elapsed().as_millis()).unwrap_or(u64::MAX));
            self.skill_requests.accept(
                &binding,
                request,
                profile.as_ref(),
                approved.skill_requests.as_ref(),
                current,
                &self.attention,
            )
        })();
        let operation = match accepted {
            Ok(status) => CommandOperation::SkillRequestResult { status },
            Err(_) => CommandOperation::SkillRequestRefused {
                error: ErrorCode::InvalidRequest,
            },
        };
        let reply = CommandMessage {
            session_id: session.authorization().session_id.clone(),
            run_id: session.authorization().run_id.clone(),
            envelope_revision: session.authorization().envelope_revision,
            operation,
            ..query.clone()
        };
        send(session.channel(), reply.canonical_bytes())
    }

    /// Retrieves a private pending profile for its authenticated operator.
    /// # Errors
    /// Refuses foreign, ended, missing or mismatched candidates.
    pub fn skill_profile(
        &self,
        operator_uid: u32,
        operation_id: &str,
    ) -> Result<crate::skill_request::PendingProfile, BrokerError> {
        self.skill_requests.profile(operator_uid, operation_id)
    }

    /// Reads or settles one durable request for its authenticated operator.
    /// No live Session or capture-service availability is required. Terminal
    /// outcomes cannot reopen requests or cause Admission, Resume or replacement.
    /// # Errors
    /// Refuses foreign operators, unknown operations, conflicting outcomes or storage failure.
    pub fn skill_request_control(
        &self,
        operator_uid: u32,
        operation_id: &str,
        outcome: Option<SkillRequestOutcome>,
    ) -> Result<SkillRequestStatus, BrokerError> {
        match outcome {
            Some(outcome) => {
                self.skill_requests
                    .finish(operator_uid, operation_id, outcome, &self.attention)
            }
            None => self.skill_requests.inspect(operator_uid, operation_id),
        }
    }

    /// Reserves one trusted signing attempt and all source requests atomically.
    /// # Errors
    /// Refuses ended, foreign, mismatched or previously reserved requests.
    pub fn reserve_skill_signing(
        &self,
        operator_uid: u32,
        operation_id: &str,
        sources: &[String],
        admission_source: &super::admission_source::AdmissionSource,
    ) -> Result<SkillRequestStatus, BrokerError> {
        self.skill_requests.reserve_signing(
            operator_uid,
            operation_id,
            sources,
            Some(admission_source),
        )
    }

    /// Confirms the exact source set of an existing signing reservation.
    /// # Errors
    /// Refuses absent, mismatched or foreign reservations.
    pub fn inspect_skill_signing(
        &self,
        operator_uid: u32,
        operation_id: &str,
        sources: &[String],
    ) -> Result<SkillRequestStatus, BrokerError> {
        self.skill_requests
            .inspect_signing(operator_uid, operation_id, sources)
    }

    pub(super) fn refresh_run(
        &self,
        endpoint: &AttentionEndpoint,
        run: &str,
    ) -> Result<(), BrokerError> {
        let (send, receive) = std::sync::mpsc::sync_channel(1);
        let worker = endpoint.read_run(
            run.to_owned(),
            Box::new(move |result| {
                let _ = send.send(result);
            }),
        )?;
        worker.join().map_err(|_| BrokerError::InvalidGrant)?;
        let observed = receive.recv().map_err(|_| BrokerError::InvalidGrant)??;
        self.skill_requests
            .observe_run(&observed, &self.attention)?;
        if observed.state == super::attention::RunState::Disposed {
            self.posture_attention
                .end_run(&observed.run_id, &self.attention)?;
        }
        Ok(())
    }

    /// Reconciles pending subjects against authenticated durable lifecycle evidence.
    /// Runs independently of editor/Session lifetimes, on the delivery worker.
    /// # Errors
    /// Retains pending intent on unavailable or invalid evidence; never infers termination.
    pub fn reconcile_skill_requests<F>(
        &self,
        endpoint: Option<&AttentionEndpoint>,
        verify: F,
    ) -> Result<(), BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        self.reconcile_skill_admissions(endpoint, None, verify)
    }

    /// Reconciles lifecycle first, then independently verifies configured Admission evidence.
    /// Disabled evidence never settles approval; failed observations remain pending.
    /// # Errors
    /// Returns lifecycle, evidence or durability failures without granting supply authority.
    pub fn reconcile_skill_admissions<F>(
        &self,
        endpoint: Option<&AttentionEndpoint>,
        source: Option<&super::admission_source::AdmissionSource>,
        mut verify: F,
    ) -> Result<(), BrokerError>
    where
        F: FnMut(&str, &[u8], &str) -> bool,
    {
        self.skill_requests.reconcile(&self.attention)?;
        let mut subjects = std::collections::BTreeSet::new();
        let mut failure = None;
        for record in self.skill_requests.records()? {
            if self.skill_requests.status(&record.operation_id)?.outcome
                != SkillRequestOutcome::Pending
            {
                continue;
            }
            let subject = record.subject();
            let (kind, id) = subject.parts();
            if !subjects.insert((kind, id.to_owned())) {
                continue;
            }
            let result = (|| {
                match &subject {
                    AttentionSubject::Session(id) => {
                        let auth = self
                            .authorizations()
                            .consumed_for_session(id)?
                            .ok_or(BrokerError::UnknownAuthorization)?;
                        let history =
                            self.verified_history(&auth.launch_authorization(), &mut verify)?;
                        if history.last().is_some_and(|receipt| {
                            receipt.payload.resulting_state == SessionState::Terminal
                        }) {
                            self.skill_requests.end_subject(
                                &AttentionSubject::Session(id.clone()),
                                &self.attention,
                            )?;
                        }
                    }
                    AttentionSubject::Run(id) => {
                        self.refresh_run(endpoint.ok_or(BrokerError::InvalidGrant)?, id)?;
                    }
                    AttentionSubject::Supply(_) => {}
                }
                if let Some(source) = source {
                    for pending in self
                        .skill_requests
                        .records()?
                        .iter()
                        .filter(|item| item.subject() == subject)
                    {
                        if pending.binding.controller_uid != source.operator_uid {
                            return Err(BrokerError::ControllerMismatch);
                        }
                        if let Err(error) =
                            self.skill_requests
                                .resolve(pending, source, &self.attention)
                        {
                            failure.get_or_insert(error);
                        }
                    }
                }
                Ok(())
            })();
            if let Err(error) = result {
                failure.get_or_insert(error);
            }
        }
        failure.map_or(Ok(()), Err)
    }
}
