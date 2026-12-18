//! Installed, unprivileged composition of launch policy, verification and transport.

use std::{fs, os::unix::fs::MetadataExt, path::Path, sync::Arc};

#[path = "promotion/installed.rs"]
mod promotion;
#[path = "verification/installed.rs"]
mod verification;

mod beads;

use super::{
    AuditLog, AuthorizationStore, BrokerError, BrokerService, BrokerSession, GrantRequest,
    PendingAuthorization, ReceiptStore, SessionInspection, now_ms, service::WorkerError,
};
use crate::{
    broker::lifecycle::LifecycleCaller,
    launch_protocol::LifecycleRequest,
    launch_receipt::SignedReceipt,
    launch_transport::{CredentialPin, SeqpacketChannel, SeqpacketListener},
    launcher_install::{LauncherConfig, LauncherPaths, LauncherVerifier},
};

/// One dedicated broker process's installed launch service.
///
/// Construction requires the installed non-root UID/GID with no additional
/// group authority. Public configuration and verification keys stay root-owned;
/// only private broker state and its rendezvous directory belong to the broker.
/// All methods perform blocking I/O on the explicitly owned broker worker.
pub struct InstalledBroker {
    pub(super) rehearsals: super::rehearsal::Rehearsals,
    pub(super) preparation_paths: LauncherPaths,
    pub(in crate::broker) run_envelopes: super::run_envelope::RunEnvelopeStore,
    pub(in crate::broker) service: BrokerService,
    pub(in crate::broker) verifier: Arc<LauncherVerifier>,
    pub(in crate::broker) provider_credentials:
        super::provider_credentials::ProviderCredentialStore,
    // Drop last, keeping adoption out through destruction of the owned service.
    _state_lock: fs::File,
}

impl InstalledBroker {
    /// Drive waiting posture episodes from the owning worker, independent of UI reads.
    /// # Errors
    /// Refuses unavailable or unauthenticated mechanical/evidence state and storage failure.
    pub fn project_posture_attention(
        &self,
        session: &mut BrokerSession,
    ) -> Result<(), BrokerError> {
        self.service
            .project_posture_attention(session, now_ms()?, |key, payload, signature| {
                self.verifier.verify(key, payload, signature).is_ok()
            })
    }
    /// Parks a Session whose Run's Provider budget is held, with installed
    /// receipt verification. See [`BrokerService::settle_provider_hold`].
    ///
    /// # Errors
    /// Returns storage, Attention, transport, verification or lifecycle failures.
    pub fn settle_provider_hold(
        &self,
        session: &mut BrokerSession,
    ) -> Result<Option<SignedReceipt>, BrokerError> {
        let mut verification_failure = None;
        let result =
            self.service
                .settle_provider_hold(session, now_ms()?, |key, payload, signature| {
                    match self.verifier.verify(key, payload, signature) {
                        Ok(()) => true,
                        Err(error) => {
                            verification_failure = Some(error);
                            false
                        }
                    }
                });
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }
    /// Quarantines and Parks a Session the operator's skill quarantine reaches,
    /// reading the installed Admission source. See
    /// [`BrokerService::settle_skill_quarantine`].
    ///
    /// # Errors
    /// Refuses a misconfigured Admission source, then returns storage, evidence,
    /// transport, verification or lifecycle failures.
    pub fn settle_skill_quarantine(
        &self,
        session: &mut BrokerSession,
    ) -> Result<Option<SignedReceipt>, BrokerError> {
        let source = super::admission_source::AdmissionSource::installed().map_err(|error| {
            session.close();
            BrokerError::Storage(error)
        })?;
        if source.as_ref().is_some_and(|source| {
            source.operator_uid != self.verifier.config().operator_uid
                || source.broker_uid != self.verifier.config().broker_uid
        }) {
            session.close();
            return Err(BrokerError::ControllerMismatch);
        }
        let mut verification_failure = None;
        let result = self.service.settle_skill_quarantine(
            session,
            source.as_ref(),
            now_ms()?,
            |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                Ok(()) => true,
                Err(error) => {
                    verification_failure = Some(error);
                    false
                }
            },
        );
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }

    /// Lifts a held Run's Provider budget with an operator extension.
    /// See [`BrokerService::extend_provider_budget`].
    ///
    /// # Errors
    /// Returns the typed refusal; storage failures are `Unavailable`.
    pub fn extend_provider_budget(
        &self,
        session: &BrokerSession,
        uid: u32,
        request: &super::provider_extension::ExtensionRequest,
    ) -> Result<
        super::provider_extension::ExtensionOutcome,
        super::provider_extension::ExtensionError,
    > {
        use super::provider_extension::ExtensionError;
        let now = now_ms().map_err(|_| ExtensionError::Unavailable)?;
        self.service
            .extend_provider_budget(session, uid, request, now)
            .map_err(|error| match error {
                BrokerError::ProviderExtension(error) => error,
                _ => ExtensionError::Unavailable,
            })
    }
    /// Handle a pending launch's operator decision using only protected preparation evidence.
    /// No launcher or Agent is started by this operation.
    /// # Errors
    /// Refuses absent/unsafe/stale preparation, foreign policy or a consumed launch.
    pub fn pre_admission_waiver(
        &self,
        uid: u32,
        id: &str,
        request: &super::waiver::Request,
    ) -> Result<super::waiver::Outcome, BrokerError> {
        if uid != self.verifier.config().operator_uid {
            return Err(super::waiver::WaiverError::WrongOperator.into());
        }
        let now = now_ms()?;
        if matches!(
            request,
            super::waiver::Request::Inspect
                | super::waiver::Request::Result { .. }
                | super::waiver::Request::Revoke { .. }
        ) {
            return self.service.pending_waiver_history(uid, id, request, now);
        }
        let config = crate::launcher_install::public_runtime_config(&self.preparation_paths)
            .map_err(|_| super::waiver::WaiverError::Unavailable)?;
        let observation = crate::conformance::preparation::Preparation::read(
            &self.preparation_paths,
            &config,
            id,
            now,
        )
        .map_err(|_| super::waiver::WaiverError::Unavailable)?;
        self.service
            .pre_admission_waiver(uid, &observation, request, now)
    }

    /// Whether the exact Session has an unconsumed launch authorization.
    /// # Errors
    /// Refuses unavailable or ambiguous private pending state.
    pub fn has_pending_launch(&self, id: &str) -> Result<bool, BrokerError> {
        match self.service.authorizations().with_pending(id, |_| Ok(true)) {
            Err(BrokerError::Waiver(super::waiver::WaiverError::Unknown)) => Ok(false),
            result => result,
        }
    }
    /// Processes an authenticated operator conformance-waiver request on its Session worker.
    /// # Errors
    /// Refuses invalid policy, unavailable state and unacknowledged supervisor changes.
    pub fn waiver_control(
        &self,
        session: &mut BrokerSession,
        uid: u32,
        request: &super::waiver::Request,
    ) -> Result<super::waiver::Outcome, BrokerError> {
        let mut failure = None;
        let result = self.service.waiver_control(
            session,
            uid,
            request,
            now_ms()?,
            |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                Ok(()) => true,
                Err(error) => {
                    failure = Some(error);
                    false
                }
            },
        );
        match failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }

    /// Inspect durable waiver outcomes without a live supervisor.
    /// # Errors
    /// Refuses foreign callers, mutations and unavailable canonical history.
    pub fn waiver_history(
        &self,
        uid: u32,
        id: &str,
        request: &super::waiver::Request,
    ) -> Result<super::waiver::Outcome, BrokerError> {
        self.service.waiver_history(uid, id, request, now_ms()?)
    }
    /// Returns a secret-free reference to a configured Provider, not permission to call it.
    ///
    /// # Errors
    /// Returns the existing typed protocol failure for unknown or invalid Provider ids.
    pub fn provider_credential(
        &self,
        provider: &str,
    ) -> Result<super::provider_credentials::CredentialHandle, crate::launch_protocol::ProtocolError>
    {
        self.provider_credentials.handle(provider)
    }

    /// Inspects or approves an exact dependency batch for the authenticated operator.
    /// Unattended Runs cannot gain approvals after start; this never starts a fetch.
    /// # Errors
    /// Refuses invalid identities, expired scope, unknown candidates or storage failure.
    pub fn dependency_control(
        &self,
        operator_uid: u32,
        session_id: &str,
        candidates: Option<&[String]>,
    ) -> Result<super::DependencyInspection, BrokerError> {
        self.service
            .dependency_control(operator_uid, session_id, candidates, now_ms()?)
    }
    /// Explicitly adopts a valid mismatched marker under the installed broker identity.
    ///
    /// `operator_uid` must come from the trusted sudo invocation, never Agent
    /// input. The CLI requires explicit confirmation before calling this API.
    /// Directory ownership must already match the systemd-provisioned identity.
    /// Blocks on filesystem I/O; refuses an active broker without waiting.
    /// Returns `true` when adopted, or `false` for an unchanged matching marker.
    /// Receipts and authorization records are never changed or repaired.
    ///
    /// # Errors
    /// Refuses foreign operators, invalid installed identity/authority/directories,
    /// busy state, missing/corrupt markers or failed audit/marker durability.
    pub fn adopt_state(
        paths: &LauncherPaths,
        state: &Path,
        operator_uid: u32,
    ) -> Result<bool, BrokerError> {
        let verifier =
            LauncherVerifier::open(paths, state).map_err(BrokerError::InstallationAuthority)?;
        let config = verifier.config();
        installed_identity(config)?;
        if operator_uid != config.operator_uid {
            return Err(BrokerError::ControllerMismatch);
        }
        private_directory(state, config.broker_uid, config.broker_gid)?;
        super::state_identity::adopt(
            state,
            config.broker_uid,
            config.broker_gid,
            operator_uid,
            now_ms()?,
        )
    }

    /// Reports a revoked Session's trusted binding and local containment observation.
    /// Receipt bytes remain untouched and untrusted. This inspection never grants authority.
    /// # Errors
    /// Refuses unknown Sessions or unavailable authority/reporting storage.
    pub fn key_revocation(
        &self,
        session_id: &str,
    ) -> Result<Option<crate::launcher_install::SessionKeyRevocation>, BrokerError> {
        self.service
            .authorizations()
            .consumed_for_session(session_id)?
            .ok_or(BrokerError::UnknownAuthorization)?;
        let report = self
            .verifier
            .key_revocation(session_id)
            .map_err(BrokerError::Verification)?;
        if report.is_some() {
            match self.service.check_history(session_id) {
                Err(BrokerError::Policy(error))
                    if error.code == crate::launch_protocol::ErrorCode::SigningKeyRevoked => {}
                Err(error) => return Err(error),
                Ok(()) => return Err(BrokerError::ReceiptUnauthorized),
            }
        }
        Ok(report)
    }
    /// Retains exact launch-bound supply facts produced on the trusted I/O worker.
    /// This updates status evidence only; it does not grant Session authority.
    /// Missing vendor discovery integrations must supply no native proof.
    ///
    /// # Errors
    /// Refuses foreign launch evidence, stale/future observations or unreadable state.
    pub fn retain_supply_posture(
        &self,
        session: &mut BrokerSession,
        evidence: crate::supply_posture::SupplyEvidence,
    ) -> Result<(), BrokerError> {
        self.service
            .retain_supply_posture(session, evidence, now_ms()?)
    }

    /// Reattaches an existing supervisor without reconstructing command authority.
    /// Run on the broker I/O worker; verifies the stored prefix and every appended
    /// suffix using the installed signer. Reattachment never Resumes a Park.
    /// # Errors
    /// Refuses invalid binding, receipt divergence, signature or durability failure.
    pub fn serve_reconnect(&self) -> Result<BrokerSession, BrokerError> {
        let mut verification_failure = None;
        let result = self
            .service
            .serve_reconnect(now_ms()?, |key, payload, signature| {
                match self.verifier.verify(key, payload, signature) {
                    Ok(()) => true,
                    Err(error) => {
                        verification_failure = Some(error);
                        false
                    }
                }
            });
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }

    /// Registers observed ACP metadata from the launch-authorized controller.
    /// Execute on the Session worker; transport completions remain asynchronous.
    /// The caller is the existing authenticated local controller boundary, not
    /// a deserialized Agent/helper role. This never Parks or Resumes a Session.
    /// # Errors
    /// Refuses wrong controller/binding, stale state, failed retention or persistence.
    pub fn register_recovery(
        &self,
        session: &mut BrokerSession,
        caller: &LifecycleCaller,
        request: &crate::launch_protocol::RecoveryRequest,
    ) -> Result<crate::launch_protocol::RetentionEvidence, BrokerError> {
        let mut verification_failure = None;
        let result = self.service.register_recovery(
            session,
            caller,
            request,
            now_ms()?,
            |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                Ok(()) => true,
                Err(error) => {
                    verification_failure = Some(error);
                    false
                }
            },
        );
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }

    /// Checks the persisted Run requirement before the controller dispatches work.
    /// Does not grant capabilities or implicitly Resume a Parked Session.
    /// # Errors
    /// Refuses required recovery without current broker-owned evidence.
    pub fn admit_recovery(&self, session_id: &str) -> Result<(), BrokerError> {
        self.service.admit_recovery(session_id, now_ms()?)
    }

    /// Returns broker-owned recovery readiness for the canonical status consumer.
    /// # Errors
    /// Refuses unknown Sessions or unreadable/invalid durable evidence.
    pub fn recovery_readiness(
        &self,
        session_id: &str,
    ) -> Result<crate::launch_protocol::RecoveryReadiness, BrokerError> {
        self.service.recovery_readiness(session_id, now_ms()?)
    }
    /// Delivers one pending normalized Attention entry independently of Neovim.
    /// Run on the broker's delivery worker. Failure retains the durable entry
    /// and never changes Session authorization or launcher receipts.
    ///
    /// # Errors
    /// Returns projection transport/authentication failure or unavailable outbox state.
    pub fn deliver_attention(
        &self,
        endpoint: Option<&super::attention::AttentionEndpoint>,
    ) -> Result<bool, BrokerError> {
        let reconciled = self.reconcile_admissions(endpoint);
        let promotions = self.service.reconcile_saved_promotions();
        let posture = self
            .service
            .reconcile_posture_attention(endpoint, |key, payload, signature| {
                self.verifier.verify(key, payload, signature).is_ok()
            });
        // A Run observation outage must not suppress already-durable projections.
        let delivered = self
            .service
            .attention
            .deliver_next(endpoint.ok_or(BrokerError::InvalidGrant)?)?;
        reconciled?;
        promotions?;
        posture?;
        Ok(delivered)
    }

    /// Retrieves a private pending profile for its authenticated operator.
    /// # Errors
    /// Refuses foreign, ended, missing or mismatched candidates.
    pub fn skill_profile(
        &self,
        operator_uid: u32,
        operation_id: &str,
    ) -> Result<crate::skill_request::PendingProfile, BrokerError> {
        self.service.skill_profile(operator_uid, operation_id)
    }

    /// Reads or settles an exact request for the authenticated operator.
    /// # Errors
    /// Refuses foreign scope, conflicting terminal decisions or unavailable storage.
    pub fn skill_request_control(
        &self,
        operator_uid: u32,
        operation_id: &str,
        outcome: Option<crate::skill_request::SkillRequestOutcome>,
    ) -> Result<crate::skill_request::SkillRequestStatus, BrokerError> {
        self.service
            .skill_request_control(operator_uid, operation_id, outcome)
    }

    /// Reserves one linked signing attempt and its source requests.
    /// # Errors
    /// Refuses invalid, foreign, ended or already reserved requests.
    pub fn reserve_skill_signing(
        &self,
        operator_uid: u32,
        operation_id: &str,
        sources: &[String],
    ) -> Result<crate::skill_request::SkillRequestStatus, BrokerError> {
        let source = super::admission_source::AdmissionSource::installed()
            .map_err(BrokerError::Storage)?
            .ok_or(BrokerError::InvalidGrant)?;
        if source.operator_uid != self.verifier.config().operator_uid
            || source.broker_uid != self.verifier.config().broker_uid
        {
            return Err(BrokerError::ControllerMismatch);
        }
        self.service
            .reserve_skill_signing(operator_uid, operation_id, sources, &source)
    }

    /// Confirms the source set of one existing signing reservation.
    /// # Errors
    /// Refuses absent, foreign or mismatched reservations.
    pub fn inspect_skill_signing(
        &self,
        operator_uid: u32,
        operation_id: &str,
        sources: &[String],
    ) -> Result<crate::skill_request::SkillRequestStatus, BrokerError> {
        self.service
            .inspect_skill_signing(operator_uid, operation_id, sources)
    }

    /// Inspects or settles one Beads operation for its authenticated operator.
    /// The original mutation outcome and spent budget never change.
    /// # Errors
    /// Refuses foreign scope, conflicting decisions or unavailable durable state.
    pub fn beads_mutation_control(
        &self,
        operator_uid: u32,
        operation_id: &str,
        decision: Option<&crate::beads_mutation::BeadsControlDecision>,
    ) -> Result<crate::beads_mutation::BeadsInspection, BrokerError> {
        self.service
            .beads_mutation_control(operator_uid, operation_id, decision)
    }

    fn reconcile_admissions(
        &self,
        endpoint: Option<&super::attention::AttentionEndpoint>,
    ) -> Result<(), BrokerError> {
        let source =
            super::admission_source::AdmissionSource::installed().map_err(BrokerError::Storage)?;
        if source.as_ref().is_some_and(|source| {
            source.operator_uid != self.verifier.config().operator_uid
                || source.broker_uid != self.verifier.config().broker_uid
        }) {
            return Err(BrokerError::ControllerMismatch);
        }
        let requests = self.service.reconcile_skill_admissions(
            endpoint,
            source.as_ref(),
            |key, payload, signature| self.verifier.verify(key, payload, signature).is_ok(),
        );
        // A Session/Run evidence failure cannot suppress independent supply state.
        if let Some(source) = &source {
            self.service.reconcile_supply_withdrawals(
                source,
                now_ms()?,
                |key, payload, signature| self.verifier.verify(key, payload, signature).is_ok(),
            )?;
        }
        requests
    }

    /// Applies emergency quarantine with installed receipt verification.
    /// Broker approval revocation precedes the supervisor Park request.
    ///
    /// # Errors
    /// Refuses unauthorized requests, failed revocation, invalid signatures or unavailable storage/transport.
    pub fn quarantine(
        &self,
        session: &mut BrokerSession,
        caller: &LifecycleCaller,
        request: &LifecycleRequest,
    ) -> Result<SignedReceipt, BrokerError> {
        let mut verification_failure = None;
        let result = self.service.quarantine(
            session,
            caller,
            request,
            now_ms()?,
            |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                Ok(()) => true,
                Err(error) => {
                    verification_failure = Some(error);
                    false
                }
            },
        );
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }
    /// Runs one authorized lifecycle operation using the installed signature verifier.
    /// Caller identity and coordinator scope must come from the trusted control boundary.
    /// This blocks the owning Session worker while asynchronous transport completes.
    ///
    /// # Errors
    /// Returns typed policy/CAS, installed-verification, storage or transport failure.
    pub fn request_lifecycle(
        &self,
        session: &mut BrokerSession,
        caller: &LifecycleCaller,
        request: &LifecycleRequest,
    ) -> Result<SignedReceipt, BrokerError> {
        let mut verification_failure = None;
        let result = self.service.request_lifecycle(
            session,
            caller,
            request,
            now_ms()?,
            |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                Ok(()) => true,
                Err(error) => {
                    verification_failure = Some(error);
                    false
                }
            },
        );
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }
    /// Reads an exact completed lifecycle result from verified terminal history.
    /// It grants no liveness or authority and never creates a new durable intent.
    /// # Errors
    /// Refuses unknown/foreign Sessions, changed requests, recorded failures and
    /// corrupt, quarantined or revoked history under current installed authority.
    pub fn recorded_lifecycle_result(
        &self,
        caller: &LifecycleCaller,
        request: &LifecycleRequest,
    ) -> Result<Option<SignedReceipt>, BrokerError> {
        self.service
            .recorded_lifecycle_result(caller, request, now_ms()?)
    }
    /// Opens installed public authority and binds its exact local rendezvous.
    /// Provision the state/rendezvous directories under the installed broker
    /// identity first. An existing socket is never replaced.
    ///
    /// # Errors
    /// Refuses wrong identity, writable authority, insecure directories, changed
    /// release/tool bytes, occupied rendezvous or unavailable durable storage.
    pub fn bind(paths: &LauncherPaths, state: &Path) -> Result<Self, BrokerError> {
        Self::open(paths, state, None)
    }

    /// Opens installed authority over a service-manager-owned listener.
    /// The listener must name the configured rendezvous. Identity and directory
    /// checks are identical to [`Self::bind`]; this never binds or replaces a path.
    ///
    /// # Errors
    /// Refuses wrong identity, untrusted installation, mismatched rendezvous or
    /// unavailable durable state.
    pub fn over(
        paths: &LauncherPaths,
        state: &Path,
        listener: SeqpacketListener,
    ) -> Result<Self, BrokerError> {
        Self::open(paths, state, Some(listener))
    }

    fn open(
        paths: &LauncherPaths,
        state: &Path,
        listener: Option<SeqpacketListener>,
    ) -> Result<Self, BrokerError> {
        let verifier = Arc::new(
            LauncherVerifier::open(paths, state).map_err(BrokerError::InstallationAuthority)?,
        );
        let config = verifier.config();
        installed_identity(config)?;
        let (uid, gid) = (config.broker_uid, config.broker_gid);
        private_directory(state, uid, gid)?;
        let state_lock = super::state_identity::exclusive(state)?;
        private_directory(
            config
                .broker_socket_path
                .parent()
                .ok_or(BrokerError::Installation)?,
            uid,
            gid,
        )?;
        if listener
            .as_ref()
            .is_some_and(|listener| listener.path() != Some(config.broker_socket_path.as_path()))
        {
            return Err(BrokerError::Installation);
        }
        super::state_identity::check(state, uid, gid)?;
        let provider_credentials =
            super::provider_credentials::ProviderCredentialStore::installed(state, uid, gid)?;
        let listener = match listener {
            Some(listener) => listener,
            None => SeqpacketListener::bind(&config.broker_socket_path)
                .map_err(BrokerError::Transport)?,
        };
        let mut service = BrokerService::over(
            listener,
            &config.broker_socket_path,
            AuthorizationStore::open(&state.join("authorizations"), config.pool.clone())?,
            ReceiptStore::installed(&state.join("receipts"), Arc::clone(&verifier))?,
            AuditLog::open(&state.join("audit"))?,
            CredentialPin::Identity { uid: 0, gid: 0 },
        )?;
        beads::configure(&mut service, config)?;
        service.enable_beads_replicas(
            Path::new(crate::launch_supervisor::SYSTEM_SESSIONS_ROOT),
            config.broker_uid,
            config.broker_gid,
        )?;
        Ok(Self {
            rehearsals: super::rehearsal::Rehearsals::open(&state.join("run-rehearsals"))?,
            preparation_paths: paths.clone(),
            run_envelopes: super::run_envelope::RunEnvelopeStore::open(
                &state.join("run-envelopes"),
            )?,
            provider_credentials,
            _state_lock: state_lock,
            service,
            verifier,
        })
    }

    /// Persists an operator-approved Run envelope before any child Session starts.
    /// # Errors
    /// Refuses foreign operator identity, malformed policy or unavailable storage.
    pub fn authorize_run(
        &self,
        envelope: &super::run_envelope::RunEnvelope,
    ) -> Result<super::run_envelope::RunAuthorization, BrokerError> {
        self.check_run_operator(envelope)?;
        self.run_envelopes.approve_with(envelope, now_ms()?, || {
            self.check_unstarted_run(&envelope.run_id)
        })
    }

    /// Activates draft intent exactly once on the broker's dispatch clock.
    /// The trusted controller must complete source/readiness/rehearsal checks first.
    /// # Errors
    /// Refuses foreign, changed, previously dispatched or invalid Run authority.
    pub fn dispatch_run(
        &self,
        draft: &super::run_envelope::RunDraft,
    ) -> Result<super::run_envelope::RunDispatch, BrokerError> {
        self.check_run_operator(&draft.envelope)?;
        self.run_envelopes.dispatch_with(draft, now_ms, || {
            self.check_unstarted_run(&draft.envelope.run_id)
        })
    }

    pub(super) fn check_unstarted_run(&self, run_id: &str) -> Result<(), BrokerError> {
        if self
            .service
            .authorizations()
            .session_count_for_run(run_id)?
            != 0
        {
            return Err(BrokerError::InvalidGrant);
        }
        Ok(())
    }

    pub(super) fn check_run_operator(
        &self,
        envelope: &super::run_envelope::RunEnvelope,
    ) -> Result<(), BrokerError> {
        if envelope.controller_uid != self.verifier.config().operator_uid {
            return Err(BrokerError::ControllerMismatch);
        }
        if self
            .service
            .tracker
            .as_ref()
            .zip(envelope.bead_scope.as_ref())
            .is_some_and(|(tracker, scope)| scope.project_digest != tracker.project_digest())
        {
            return Err(BrokerError::InvalidGrant);
        }
        Ok(())
    }

    /// Reads a durable Provider hold under the operator's exact Run approval.
    /// No grant, budget extension or lifecycle transition is performed.
    /// # Errors
    /// Refuses unknown, foreign or changed approvals and unreadable hold records.
    pub fn inspect_run_provider_hold(
        &self,
        run_id: &str,
        expected_envelope_digest: &str,
    ) -> Result<Option<super::provider_requests::ProviderHold>, BrokerError> {
        self.run_envelopes.inspect(
            run_id,
            expected_envelope_digest,
            self.verifier.config().operator_uid,
        )?;
        self.service.provider_hold(run_id)
    }

    /// Records one bounded failed-Bead comment through the canonical tracker.
    /// The at-most-once mutation ledger owns uncertain effects; callers must
    /// inspect the returned status and must never retry with another identity.
    /// # Errors
    /// Refuses stale or off-list Run authority, invalid evidence IDs, or tracker failure.
    pub fn record_bead_failure(
        &self,
        report: &crate::beads_mutation::BeadFailureRequest,
    ) -> Result<crate::beads_mutation::BeadsMutationStatus, BrokerError> {
        use crate::beads_mutation::{BeadsMutationKind, BeadsMutationRequest};
        if self
            .service
            .provider_requests
            .is_rehearsal(&report.run_id)?
        {
            return Err(BrokerError::InvalidGrant);
        }
        if !report.valid() {
            return Err(BrokerError::InvalidGrant);
        }
        let expected = format!(
            "failure-{}",
            &crate::Digest::of(format!("{}:{}", report.run_id, report.bead_id).as_bytes())
                .to_string()[7..39]
        );
        if report.request_id != expected {
            return Err(BrokerError::InvalidGrant);
        }
        let now = now_ms()?;
        let (permission, revision) = self.run_envelopes.check_bead_failure(
            &report.run_id,
            &report.expected_envelope_digest,
            &report.bead_id,
            self.verifier.config().operator_uid,
            now,
        )?;
        let tracker = self
            .service
            .tracker
            .as_ref()
            .ok_or(BrokerError::InvalidGrant)?;
        let request = BeadsMutationRequest {
            request_id: report.request_id.clone(),
            required: true,
            kind: BeadsMutationKind::CommentAdd {
                issue_id: report.bead_id.clone(),
                text: report.comment_text(),
            },
        };
        self.service.beads_mutations.accept(
            &super::beads_mutation::Binding {
                session_id: report.run_id.clone(),
                run_id: report.run_id.clone(),
                agent_id: "controller".into(),
                envelope_revision: revision,
                controller_uid: self.verifier.config().operator_uid,
            },
            &request,
            &permission,
            now,
            &super::tracker_runner::SystemTrackerRunner::new(std::time::Duration::from_secs(30)),
            tracker,
        )
    }

    /// Persists exact child authority bounded by the current approved Run.
    /// This Rust API is not an Agent-facing approval endpoint.
    ///
    /// # Errors
    /// Refuses a foreign controller, malformed/expired approval, exhausted pool or storage failure.
    pub fn authorize(&self, grant: &GrantRequest) -> Result<PendingAuthorization, BrokerError> {
        self.authorize_child_inner(grant, None)
            .map(|(pending, _)| pending)
    }

    /// Authorizes one child Session under the exact Run digest the controller reviewed.
    /// # Errors
    /// Refuses a stale digest, widened grant, foreign controller or unavailable storage.
    pub fn authorize_child(
        &self,
        grant: &GrantRequest,
        expected_envelope_digest: &str,
    ) -> Result<super::run_envelope::ChildAuthorization, BrokerError> {
        self.authorize_child_inner(grant, Some(expected_envelope_digest))
            .map(|(_, receipt)| receipt)
    }

    fn authorize_child_inner(
        &self,
        grant: &GrantRequest,
        expected_envelope_digest: Option<&str>,
    ) -> Result<
        (
            PendingAuthorization,
            super::run_envelope::ChildAuthorization,
        ),
        BrokerError,
    > {
        self.rehearsals.check_child(grant)?;
        if grant.controller_uid != self.verifier.config().operator_uid {
            return Err(BrokerError::ControllerMismatch);
        }
        if let Some(permission) = &grant.beads_mutations {
            let tracker = self
                .service
                .tracker
                .as_ref()
                .ok_or(BrokerError::InvalidGrant)?;
            if permission.project_digest != tracker.project_digest() {
                return Err(BrokerError::InvalidGrant);
            }
        }
        let now = now_ms()?;
        self.run_envelopes.with_child(grant, now, |envelope| {
            let digest = crate::Digest::of(&envelope.canonical_bytes()).to_string();
            if expected_envelope_digest.is_some_and(|expected| expected != digest) {
                return Err(BrokerError::RequestMismatch);
            }
            if self
                .service
                .authorizations()
                .has_session(&grant.request.session_id)?
            {
                return Err(BrokerError::DuplicateAuthorization);
            }
            if self
                .service
                .authorizations()
                .session_count_for_run(&grant.request.run_id)?
                >= envelope.max_sessions as usize
            {
                return Err(BrokerError::InvalidGrant);
            }
            let pending = self
                .service
                .authorize(grant, now, |key, payload, signature| {
                    self.verifier.verify(key, payload, signature).is_ok()
                })?;
            let receipt = super::run_envelope::ChildAuthorization {
                schema: "louiselm.broker.child-authorization/1".into(),
                run_id: pending.run_id.clone(),
                session_id: pending.session_id.clone(),
                envelope_digest: digest,
                request_digest: pending.request_digest.clone(),
                authorization_id: pending.authorization_id.clone(),
                envelope_revision: pending.envelope_revision,
            };
            Ok((pending, receipt))
        })
    }

    /// Consumes one pending launch and verifies both exact receipts with installed keys.
    ///
    /// # Errors
    /// Returns authentication, policy, signature, durability or transport failure.
    pub fn serve_launch(&self) -> Result<BrokerSession, BrokerError> {
        let mut verification_failure = None;
        let result = self
            .service
            .serve_launch(now_ms()?, |key, payload, signature| {
                match self.verifier.verify(key, payload, signature) {
                    Ok(()) => true,
                    Err(error) => {
                        verification_failure = Some(error);
                        false
                    }
                }
            });
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }

    /// Accepts one supervisor and routes it by the connection's first packet.
    ///
    /// A running broker serves new launches and post-restart reattachments on
    /// one rendezvous and cannot know which is arriving, so the first packet
    /// decides. This is the entry point a long-running broker loops on.
    ///
    /// # Errors
    /// Returns the same failures as [`Self::serve_launch`] and
    /// [`Self::serve_reconnect`], according to which the peer asked for.
    pub fn serve_connection(&self) -> Result<BrokerSession, BrokerError> {
        let mut verification_failure = None;
        let result = self
            .service
            .serve_connection(now_ms()?, |key, payload, signature| {
                match self.verifier.verify(key, payload, signature) {
                    Ok(()) => true,
                    Err(error) => {
                        verification_failure = Some(error);
                        false
                    }
                }
            });
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }

    /// Waits for one authenticated supervisor without starting its handshake.
    /// The daemon gives each accepted connection its own worker.
    /// # Errors
    /// Returns listener, peer authentication or transport setup failure.
    pub fn accept_connection(&self) -> Result<SeqpacketChannel, BrokerError> {
        self.service.accept_connection()
    }

    /// Runs an accepted connection's launch/reconnect using installed verification.
    /// Blocks only this connection's worker; failures close its channel.
    /// # Errors
    /// Returns authentication, policy, signature, durability or transport failure.
    pub fn serve_accepted(&self, channel: SeqpacketChannel) -> Result<BrokerSession, WorkerError> {
        let mut verification_failure = None;
        let result = self.service.serve_accepted(
            channel,
            now_ms().map_err(|e| WorkerError::handshake(None, e))?,
            |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                Ok(()) => true,
                Err(error) => {
                    verification_failure = Some(error);
                    false
                }
            },
        );
        match verification_failure {
            Some(error) => Err(WorkerError::handshake(
                result.err().and_then(|failure| failure.session_id),
                BrokerError::Verification(error),
            )),
            None => result,
        }
    }

    /// Processes a command, signed outcome or durable controller-loss settlement.
    /// Returns true only after a terminal receipt became durable. Local decision
    /// and Attention enqueue precede settlement; remote delivery grants no authority.
    /// Waiting for the next packet is idle time, without an operation deadline;
    /// closing the Session channel interrupts that wait.
    ///
    /// # Errors
    /// Closes the connection on protocol, verification, audit or transport failure;
    /// a closed channel never stands for confirmed process cleanup.
    pub fn step(&self, session: &mut BrokerSession) -> Result<bool, BrokerError> {
        // Missing/untrusted configuration disables Run requests, not Session control.
        let endpoint = super::attention::AttentionEndpoint::installed();
        let mut verification_failure = None;
        let result = self.service.step(
            session,
            now_ms()?,
            endpoint.as_ref().ok(),
            |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                Ok(()) => true,
                Err(error) => {
                    verification_failure = Some(error);
                    false
                }
            },
        );
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }

    /// Reads durable initial launch evidence, without claiming current liveness.
    ///
    /// # Errors
    /// Returns a typed receipt-chain refusal for quarantined history, invalid
    /// shared authority, or unavailable durable state. Failed Session history
    /// is preserved and quarantined without disabling unrelated Sessions.
    pub fn inspect(&self, session_id: &str) -> Result<Option<SessionInspection>, BrokerError> {
        self.service.inspect(session_id)
    }

    /// Read exact retained conformance evidence for an authenticated operator.
    /// No live supervisor is required; historical evidence grants no authority.
    /// # Errors
    /// Refuses unverified, quarantined, corrupt or unavailable history.
    pub fn inspect_conformance(
        &self,
        session_id: &str,
    ) -> Result<Option<super::conformance_inspection::ConformanceInspection>, BrokerError> {
        self.service.inspect_conformance(session_id)
    }

    /// Inspects durable evidence together with this worker's acknowledged channel.
    ///
    /// # Errors
    /// Refuses foreign Sessions or unavailable durable evidence.
    pub fn inspect_active(
        &self,
        session: &BrokerSession,
    ) -> Result<SessionInspection, BrokerError> {
        self.service.inspect_active(session)
    }

    /// Serves one read-only self-status request from the Agent capability channel.
    ///
    /// Enforces self-scope and answers with no lifecycle actions, because an
    /// Agent channel has none. Reading grants nothing.
    ///
    /// # Errors
    /// Returns transport/verification failure, or the typed refusal sent for a
    /// foreign subject.
    pub fn serve_agent_status(
        &self,
        session: &mut BrokerSession,
    ) -> Result<crate::launch_protocol::SessionStatus, BrokerError> {
        let mut verification_failure = None;
        let result = self.service.serve_agent_status(
            session,
            now_ms()?,
            |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                Ok(()) => true,
                Err(error) => {
                    verification_failure = Some(error);
                    false
                }
            },
        );
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }

    /// Reads canonical Session status with installed receipt verification.
    ///
    /// The single status answer both the operator surface and the scoped Agent
    /// read, so neither can observe a different Session than the other. Caller
    /// identity comes from the trusted control boundary, never a wire role.
    /// Run on the Session's broker worker; this authorizes nothing.
    ///
    /// # Errors
    /// Returns supervisor transport/verification failure, unreadable quarantine
    /// state, or a composition the canonical status schema rejects.
    pub fn session_status(
        &self,
        session: &mut BrokerSession,
        caller: &LifecycleCaller,
    ) -> Result<crate::launch_protocol::SessionStatus, BrokerError> {
        let mut verification_failure = None;
        let result =
            self.service
                .session_status(
                    session,
                    caller,
                    now_ms()?,
                    |key, payload, signature| match self.verifier.verify(key, payload, signature) {
                        Ok(()) => true,
                        Err(error) => {
                            verification_failure = Some(error);
                            false
                        }
                    },
                );
        match verification_failure {
            Some(error) => Err(BrokerError::Verification(error)),
            None => result,
        }
    }
}

fn installed_identity(config: &LauncherConfig) -> Result<(), BrokerError> {
    let uid = rustix::process::geteuid().as_raw();
    let gid = rustix::process::getegid().as_raw();
    if uid == 0
        || uid != config.broker_uid
        || gid != config.broker_gid
        || rustix::process::getuid().as_raw() != uid
        || rustix::process::getgid().as_raw() != gid
        // systemd repeats the primary GID; distinct supplementary groups add authority.
        || rustix::process::getgroups()
            .map_err(|_| BrokerError::Installation)?
            .iter().any(|group| group.as_raw() != gid)
    {
        return Err(BrokerError::Installation);
    }
    Ok(())
}

fn private_directory(path: &Path, uid: u32, gid: u32) -> Result<(), BrokerError> {
    if !path.is_absolute() {
        return Err(BrokerError::Installation);
    }
    for (depth, parent) in path.ancestors().enumerate() {
        let metadata = fs::symlink_metadata(parent).map_err(BrokerError::Storage)?;
        let trusted = if depth == 0 {
            metadata.uid() == uid && metadata.gid() == gid && metadata.mode() & 0o777 == 0o700
        } else {
            metadata.uid() == 0 && metadata.mode() & 0o022 == 0
        };
        if !metadata.is_dir() || !trusted {
            return Err(BrokerError::Installation);
        }
    }
    Ok(())
}
