//! Operator CLI and daemon routing into the one owning Session worker.

#[path = "consumed_recovery.rs"]
mod consumed_recovery;
#[path = "operator_lifecycle.rs"]
mod operator_lifecycle;

use louiselm_skills::broker::provider_extension::{
    ExtensionError, ExtensionOutcome, ExtensionRequest,
};
use louiselm_skills::{
    broker::{
        BrokerError, BrokerSession, InstalledBroker,
        lifecycle::LifecycleCaller,
        operator::{self, InspectError, OperatorServer, SkillAction, SkillReply},
    },
    launch_protocol::{LifecycleRequest, ProtocolError, SessionStatus},
    launch_receipt::SignedReceipt,
    launch_transport::TransportError,
};
use std::{
    collections::{HashMap, hash_map::Entry},
    io::{self, Write},
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::Path,
    sync::{
        Arc, Mutex,
        mpsc::{self, SyncSender},
    },
    thread,
    time::{Duration, Instant},
};

fn staging_error(error: BrokerError) -> InspectError {
    match error {
        BrokerError::InvalidGrant => InspectError::InvalidRequest,
        BrokerError::Storage(io)
        | BrokerError::Workspace(louiselm_skills::workspace::WorkspaceError::Io(io))
            if io.kind() == io::ErrorKind::StorageFull =>
        {
            InspectError::StagingEnospc
        }
        _ => InspectError::StatusUnavailable,
    }
}

const QUERY_TIMEOUT: Duration = Duration::from_secs(30);
const IDLE_SLICE: Duration = Duration::from_millis(50);

pub(super) fn cli(arguments: Result<&clap::ArgMatches, ()>) -> u8 {
    let result = (|| {
        let (verb, args) =
            super::arguments::operation(arguments).map_err(|()| InspectError::InvalidRequest)?;
        let id = args
            .get_one::<String>("subject")
            .ok_or(InspectError::InvalidRequest)?;
        operator::validate_subject(id)?;
        let paths = super::installed_paths().map_err(|_| InspectError::BrokerUnavailable)?;
        let config = louiselm_skills::launcher_install::public_runtime_config(&paths)
            .map_err(|_| InspectError::BrokerUnavailable)?;
        if matches!(verb, "retention" | "pin" | "unpin") {
            let pin = match verb {
                "pin" => Some(true),
                "unpin" => Some(false),
                _ => None,
            };
            let inspection = operator::workspace_retention(
                Path::new(operator::SOCKET),
                config.broker_uid,
                id,
                pin,
                operator::TIMEOUT,
            )?;
            serde_json::to_vec(&inspection).map_err(|_| InspectError::StatusUnavailable)
        } else if verb == "conformance" {
            operator::inspect_conformance(
                Path::new(operator::SOCKET),
                config.broker_uid,
                id,
                operator::TIMEOUT,
            )?
            .canonical_bytes()
            .map_err(|_| InspectError::StatusUnavailable)
        } else {
            operator::inspect(
                Path::new(operator::SOCKET),
                config.broker_uid,
                id,
                operator::TIMEOUT,
            )
            .map(|status| status.canonical_bytes())
        }
    })();
    match result {
        Ok(bytes) => match io::stdout().lock().write_all(&bytes) {
            Ok(()) => 0,
            Err(_) => InspectError::StatusUnavailable.exit_code(),
        },
        Err(error) => {
            // A closed diagnostic sink cannot change the already refused query.
            let _ = io::stderr().lock().write_all(&error.canonical_bytes());
            error.exit_code()
        }
    }
}

pub(super) fn skill_cli(arguments: Result<&clap::ArgMatches, ()>) -> u8 {
    use louiselm_skills::skill_request::SkillRequestOutcome;
    let result = (|| {
        let (verb, args) =
            super::arguments::operation(arguments).map_err(|()| InspectError::InvalidRequest)?;
        let outcome = match verb {
            "inspect" => None,
            "reject" => Some(SkillRequestOutcome::Rejected),
            "cancel" => Some(SkillRequestOutcome::Cancelled),
            _ => return Err(InspectError::InvalidRequest),
        };
        let id = args
            .get_one::<String>("subject")
            .ok_or(InspectError::InvalidRequest)?;
        let paths = super::installed_paths().map_err(|_| InspectError::BrokerUnavailable)?;
        let config = louiselm_skills::launcher_install::public_runtime_config(&paths)
            .map_err(|_| InspectError::BrokerUnavailable)?;
        let status = operator::skill_request(
            Path::new(operator::SOCKET),
            config.broker_uid,
            id,
            outcome,
            operator::TIMEOUT,
        )?;
        serde_json::to_vec(&status).map_err(|_| InspectError::StatusUnavailable)
    })();
    match result {
        Ok(bytes) => match io::stdout().lock().write_all(&bytes) {
            Ok(()) => 0,
            Err(_) => InspectError::StatusUnavailable.exit_code(),
        },
        Err(error) => {
            let _ = io::stderr().lock().write_all(&error.canonical_bytes());
            error.exit_code()
        }
    }
}

struct Query {
    expires: Instant,
    reply: SyncSender<Result<SessionStatus, InspectError>>,
}

enum WorkerQuery {
    Lifecycle {
        expires: Instant,
        request: Box<LifecycleRequest>,
        reply: SyncSender<Result<Result<SignedReceipt, ProtocolError>, InspectError>>,
    },
    Verification {
        expires: Instant,
        request: Box<operator::VerificationControlRequest>,
        reply: SyncSender<Result<operator::VerificationControlResponse, InspectError>>,
    },
    Status(Query),
    ProviderExtension {
        expires: Instant,
        request: ExtensionRequest,
        reply: SyncSender<Result<ExtensionOutcome, ExtensionError>>,
    },
    Waiver {
        expires: Instant,
        request: louiselm_skills::broker::waiver::Request,
        reply: SyncSender<
            Result<
                louiselm_skills::broker::waiver::Outcome,
                louiselm_skills::broker::waiver::WaiverError,
            >,
        >,
    },
}

pub(super) struct Queries {
    operator_uid: u32,
    sessions: Mutex<HashMap<String, SyncSender<WorkerQuery>>>,
}

impl Queries {
    fn start_promotion_listener(
        operator_uid: u32,
        broker: Arc<InstalledBroker>,
    ) -> Result<(), BrokerError> {
        let promotion = OperatorServer::bind(Path::new(operator::PROMOTION_SOCKET), operator_uid)
            .map_err(BrokerError::Storage)?;
        thread::Builder::new()
            .name("louiselm-operator-promotion".into())
            .spawn(move || {
                loop {
                    if let Err(error) = promotion.serve_promotion_once(|id, stream| {
                        broker
                            .serve_saved_promotion(id, stream)
                            .map(|_| ())
                            .map_err(|_| InspectError::StatusUnavailable)
                    }) {
                        if error.kind() == io::ErrorKind::Interrupted {
                            continue;
                        }
                        eprintln!("louiselm-control: promotion listener unavailable");
                        break;
                    }
                }
            })
            .map_err(|_| BrokerError::Transport(TransportError::WorkerUnavailable))?;
        Ok(())
    }

    #[expect(
        clippy::too_many_lines,
        reason = "One closed operator dispatcher preserves channel ownership across verification operations."
    )]
    fn verification(
        &self,
        broker: &InstalledBroker,
        request: &operator::VerificationControlRequest,
        deadline: Instant,
    ) -> Result<operator::VerificationControlResponse, InspectError> {
        use operator::{
            VerificationControlRequest as Request, VerificationControlResponse as Response,
        };
        match request {
            Request::StageRefresh { selection } => broker
                .prepare_saved_refresh(self.operator_uid, selection)
                .and_then(|input| {
                    Ok(Response::RefreshPrepared {
                        input_digest: louiselm_skills::Digest::of(
                            &serde_json::to_vec(&input).map_err(|_| BrokerError::InvalidGrant)?,
                        )
                        .to_string(),
                        input: Box::new(input),
                    })
                })
                .map_err(|_| InspectError::StatusUnavailable),
            Request::SaveResult { request, selection } => self.verification_worker(
                &request.producer_session_id,
                Request::SaveResult {
                    request: request.clone(),
                    selection: selection.clone(),
                },
                deadline,
            ),
            Request::AcceptSavedResult {
                result_id,
                accepted,
            } => broker
                .accept_saved_result(self.operator_uid, result_id, accepted)
                .map(|result| Response::SavedResult {
                    result: Box::new(result),
                })
                .map_err(|_| InspectError::StatusUnavailable),
            Request::SavedResult { result_id, discard } => {
                operator::validate_subject(result_id)?;
                broker
                    .saved_result(self.operator_uid, result_id, *discard)
                    .map(|result| Response::SavedResult {
                        result: Box::new(result),
                    })
                    .map_err(|_| InspectError::StatusUnavailable)
            }
            Request::SavedReviewPage {
                result_id,
                run_id,
                revision,
                cursor,
                limit,
            } => {
                operator::validate_subject(result_id)?;
                operator::validate_subject(run_id)?;
                if revision.is_none()
                    && cursor.file == 0
                    && cursor.side == louiselm_skills::broker::promotion::SavedReviewSide::Before
                    && cursor.offset == 0
                    && (4..=4096).contains(limit)
                    && let Some(status) = broker
                        .saved_review_status(self.operator_uid, result_id, run_id)
                        .map_err(|_| InspectError::StatusUnavailable)?
                {
                    return Ok(Response::SavedReviewStatus {
                        status: Box::new(status),
                    });
                }
                broker
                    .saved_review_page(
                        self.operator_uid,
                        result_id,
                        run_id,
                        revision.as_deref(),
                        cursor.clone(),
                        *limit,
                    )
                    .map(|page| Response::SavedReviewPage {
                        page: Box::new(page),
                    })
                    .map_err(|_| InspectError::StatusUnavailable)
            }
            Request::Stage {
                input_id,
                snapshot,
                snapshot_digest,
                expected_base_commit,
                plan,
                plan_digest,
            } => {
                let snapshot_digest = louiselm_skills::Digest::parse(snapshot_digest)
                    .map_err(|_| InspectError::InvalidRequest)?;
                let plan_digest = louiselm_skills::Digest::parse(plan_digest)
                    .map_err(|_| InspectError::InvalidRequest)?;
                if let Some(expected) = expected_base_commit {
                    let actual = louiselm_skills::workspace::snapshot_base_commit(
                        snapshot,
                        &snapshot_digest,
                    )
                    .map_err(|_| InspectError::InvalidRequest)?;
                    if actual != *expected {
                        return Err(InspectError::InvalidRequest);
                    }
                }
                broker
                    .stage_verification(input_id, snapshot, &snapshot_digest, plan, &plan_digest)
                    .map(|digest| Response::Staged {
                        input_digest: digest.to_string(),
                    })
                    .map_err(staging_error)
            }
            Request::Status { session_id } => {
                operator::validate_subject(session_id)?;
                broker
                    .verification_status(session_id)
                    .map(|status| {
                        let commands_passed = matches!(&status, louiselm_skills::broker::verification::VerificationStatus::Completed(record) if record.execution.commands_passed());
                        Response::Status { status, commands_passed }
                    })
                    .map_err(|_| InspectError::StatusUnavailable)
            }
            Request::Park { request } => self.verification_worker(
                &request.session_id,
                Request::Park {
                    request: request.clone(),
                },
                deadline,
            ),
            Request::Export { request } => self.verification_worker(
                &request.launch.session_id,
                Request::Export {
                    request: request.clone(),
                },
                deadline,
            ),
            Request::Run { request } => self.verification_worker(
                &request.launch.session_id,
                Request::Run {
                    request: request.clone(),
                },
                deadline,
            ),
        }
    }

    fn verification_worker(
        &self,
        id: &str,
        request: operator::VerificationControlRequest,
        deadline: Instant,
    ) -> Result<operator::VerificationControlResponse, InspectError> {
        operator::validate_subject(id)?;
        let sender = self
            .sessions
            .lock()
            .map_err(|_| InspectError::StatusUnavailable)?
            .get(id)
            .cloned()
            .ok_or(InspectError::UnknownSession)?;
        let (reply, receive) = mpsc::sync_channel(1);
        sender
            .try_send(WorkerQuery::Verification {
                expires: deadline,
                request: Box::new(request),
                reply,
            })
            .map_err(|_| InspectError::StatusUnavailable)?;
        receive
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .map_err(|_| InspectError::StatusUnavailable)?
    }

    #[expect(
        clippy::too_many_lines,
        reason = "The installed endpoint setup and typed operator handlers share one ownership transaction."
    )]
    pub(super) fn start(broker: Arc<InstalledBroker>) -> Result<Arc<Self>, BrokerError> {
        let config = louiselm_skills::launcher_install::public_runtime_config(
            &louiselm_skills::launcher_install::LauncherPaths::system(),
        )
        .map_err(BrokerError::InstallationAuthority)?;
        let parent = Path::new("/run/louiselm-operator");
        let metadata = std::fs::symlink_metadata(parent).map_err(BrokerError::Storage)?;
        let ancestor = std::fs::symlink_metadata("/run").map_err(BrokerError::Storage)?;
        if !metadata.is_dir()
            || metadata.uid() != config.broker_uid
            || metadata.gid() != config.broker_gid
            || metadata.permissions().mode() & 0o777 != 0o755
            || !ancestor.is_dir()
            || ancestor.uid() != 0
            || ancestor.mode() & 0o022 != 0
        {
            return Err(BrokerError::Installation);
        }
        let endpoint = OperatorServer::bind(Path::new(operator::SOCKET), config.operator_uid)
            .map_err(BrokerError::Storage)?;
        let queries = Arc::new(Self {
            operator_uid: config.operator_uid,
            sessions: Mutex::new(HashMap::new()),
        });
        let owner = Arc::clone(&queries);
        Self::start_promotion_listener(config.operator_uid, Arc::clone(&broker))?;
        consumed_recovery::start(Arc::clone(&broker))?;
        thread::Builder::new()
            .name("louiselm-operator-inspect".into())
            .spawn(move || {
                loop {
                    if let Err(error) = endpoint.serve_once(
                        |request, deadline| owner.lifecycle(&broker, request, deadline),
                        |request| {
                            broker
                                .stage_operator_launch_inputs(request)
                                .map_err(staging_error)
                        },
                        |request, deadline| owner.verification(&broker, request, deadline),
                        |request| {
                            use louiselm_skills::broker::operator::{
                                AuthorizationRequest, AuthorizationResponse,
                            };
                            let result = match request {
                                AuthorizationRequest::Rehearsal { request } => {
                                    match broker.rehearsal(request) {
                                        Err(error @ BrokerError::InputSpace { .. }) => {
                                            eprintln!("{error}");
                                            Ok(AuthorizationResponse::RehearsalRefused {
                                                check: louiselm_skills::broker::rehearsal::Check::InputSpace,
                                                code: louiselm_skills::broker::rehearsal::Code::Enospc,
                                            })
                                        }
                                        result => result,
                                    }
                                }
                                AuthorizationRequest::ProviderStatus {
                                    run_id,
                                    expected_envelope_digest,
                                } => broker
                                    .inspect_run_provider_hold(run_id, expected_envelope_digest)
                                    .map(|hold| AuthorizationResponse::ProviderStatus {
                                        run_id: run_id.clone(),
                                        envelope_digest: expected_envelope_digest.clone(),
                                        hold,
                                    }),
                                AuthorizationRequest::Dispatch { draft } => broker
                                    .dispatch_run(draft)
                                    .map(|receipt| AuthorizationResponse::Dispatch {
                                        receipt: Box::new(receipt),
                                    }),
                                AuthorizationRequest::Run { envelope } => broker
                                    .authorize_run(envelope)
                                    .map(|receipt| AuthorizationResponse::Run { receipt }),
                                AuthorizationRequest::Session {
                                    grant,
                                    expected_envelope_digest,
                                } => broker
                                    .authorize_child(grant, expected_envelope_digest)
                                    .map(|receipt| AuthorizationResponse::Session { receipt })
                                    .or_else(|error| match error {
                                        BrokerError::ProviderRunHeld(hold) => {
                                            Ok(AuthorizationResponse::Held {
                                                envelope_digest: expected_envelope_digest.clone(),
                                                hold,
                                            })
                                        }
                                        error => Err(error),
                                    }),
                                AuthorizationRequest::BeadFailure { report } => broker
                                    .record_bead_failure(report)
                                    .map(|receipt| AuthorizationResponse::BeadFailure { receipt }),
                            };
                            result.map_err(|error| match error {
                                BrokerError::InvalidGrant
                                | BrokerError::RequestMismatch
                                | BrokerError::ControllerMismatch
                                | BrokerError::Expired
                                | BrokerError::DuplicateAuthorization => {
                                    InspectError::InvalidRequest
                                }
                                _ => InspectError::StatusUnavailable,
                            })
                        },
                        |id, candidates| {
                            broker
                                .dependency_control(owner.operator_uid, id, candidates)
                                .map_err(|_| InspectError::StatusUnavailable)
                        },
                        |id, deadline| owner.inspect(&broker, id, deadline),
                        |id| {
                            broker
                                .inspect_conformance(id)
                                .map_err(|_| InspectError::StatusUnavailable)?
                                .ok_or(InspectError::UnknownSession)
                        },
                        |id, action, sources| {
                            let uid = owner.operator_uid;
                            let result = match action {
                                SkillAction::Profile => {
                                    return broker
                                        .skill_profile(uid, id)
                                        .map(SkillReply::Profile)
                                        .map_err(|_| InspectError::StatusUnavailable);
                                }
                                SkillAction::Reserve => {
                                    broker.reserve_skill_signing(uid, id, sources)
                                }
                                SkillAction::InspectSigning => {
                                    broker.inspect_skill_signing(uid, id, sources)
                                }
                                SkillAction::Control(outcome) => {
                                    broker.skill_request_control(uid, id, outcome)
                                }
                            };
                            result
                                .map(SkillReply::Status)
                                .map_err(|_| InspectError::StatusUnavailable)
                        },
                        |id, decision| {
                            broker
                                .beads_mutation_control(owner.operator_uid, id, decision)
                                .map_err(|_| InspectError::StatusUnavailable)
                        },
                        |id, pin| {
                            broker
                                .workspace_retention(owner.operator_uid, id, pin)
                                .map_err(|_| InspectError::StatusUnavailable)
                        },
                        |id, request, deadline| {
                            owner.waiver_request(&broker, id, request, deadline)
                        },
                        |id, request, deadline| owner.provider_extension(id, request, deadline),
                    ) {
                        if error.kind() == io::ErrorKind::Interrupted {
                            continue;
                        }
                        eprintln!("louiselm-control: operator listener unavailable");
                        break;
                    }
                }
            })
            .map_err(|_| BrokerError::Transport(TransportError::WorkerUnavailable))?;
        Ok(queries)
    }

    fn waiver_request(
        &self,
        broker: &InstalledBroker,
        id: &str,
        request: &louiselm_skills::broker::waiver::Request,
        deadline: Instant,
    ) -> Result<
        louiselm_skills::broker::waiver::Outcome,
        louiselm_skills::broker::waiver::WaiverError,
    > {
        use louiselm_skills::broker::waiver::{Request, WaiverError};
        let result = if broker
            .has_pending_launch(id)
            .map_err(|_| WaiverError::Unavailable)?
        {
            broker.pre_admission_waiver(self.operator_uid, id, request)
        } else if matches!(request, Request::Inspect | Request::Result { .. }) {
            broker.waiver_history(self.operator_uid, id, request)
        } else {
            return self.waiver(id, request, deadline);
        };
        result.map_err(|error| match error {
            BrokerError::Waiver(error) => error,
            _ => WaiverError::Unavailable,
        })
    }

    fn provider_extension(
        &self,
        id: &str,
        request: &ExtensionRequest,
        deadline: Instant,
    ) -> Result<ExtensionOutcome, ExtensionError> {
        let expires = deadline.min(Instant::now() + QUERY_TIMEOUT);
        let sender = self
            .sessions
            .lock()
            .map_err(|_| ExtensionError::Unavailable)?
            .get(id)
            .cloned()
            .ok_or(ExtensionError::Unknown)?;
        let (reply, receive) = mpsc::sync_channel(1);
        sender
            .try_send(WorkerQuery::ProviderExtension {
                expires,
                request: request.clone(),
                reply,
            })
            .map_err(|_| ExtensionError::Unavailable)?;
        receive
            .recv_timeout(expires.saturating_duration_since(Instant::now()))
            .map_err(|_| ExtensionError::Unavailable)?
    }

    fn inspect(
        &self,
        broker: &InstalledBroker,
        id: &str,
        deadline: Instant,
    ) -> Result<SessionStatus, InspectError> {
        let sender = self
            .sessions
            .lock()
            .map_err(|_| InspectError::StatusUnavailable)?
            .get(id)
            .cloned();
        let Some(sender) = sender else {
            return match broker.inspect(id) {
                Ok(None) => Err(InspectError::UnknownSession),
                Ok(Some(_)) | Err(_) => Err(InspectError::StatusUnavailable),
            };
        };
        request_status(&sender, deadline)
    }

    fn waiver(
        &self,
        id: &str,
        request: &louiselm_skills::broker::waiver::Request,
        deadline: Instant,
    ) -> Result<
        louiselm_skills::broker::waiver::Outcome,
        louiselm_skills::broker::waiver::WaiverError,
    > {
        use louiselm_skills::broker::waiver::WaiverError;
        let expires = deadline.min(Instant::now() + QUERY_TIMEOUT);
        let sender = self
            .sessions
            .lock()
            .map_err(|_| WaiverError::Unavailable)?
            .get(id)
            .cloned()
            .ok_or(WaiverError::Unknown)?;
        let (reply, receive) = mpsc::sync_channel(1);
        sender
            .try_send(WorkerQuery::Waiver {
                expires,
                request: request.clone(),
                reply,
            })
            .map_err(|_| WaiverError::Unavailable)?;
        receive
            .recv_timeout(expires.saturating_duration_since(Instant::now()))
            .map_err(|_| WaiverError::Unavailable)?
    }

    /// Answers one query on the sole worker, returning only proven terminal cleanup.
    #[expect(
        clippy::too_many_lines,
        reason = "One channel-owning worker dispatches mutually exclusive queries without duplicating Session ownership."
    )]
    fn answer(
        &self,
        broker: &InstalledBroker,
        session: &mut BrokerSession,
        query: WorkerQuery,
    ) -> bool {
        match query {
            WorkerQuery::Lifecycle {
                expires,
                request,
                reply,
            } => return self.answer_lifecycle(broker, session, &request, expires, &reply),
            WorkerQuery::Verification {
                expires,
                request,
                reply,
            } => {
                if Instant::now() < expires {
                    use operator::{
                        VerificationControlRequest as Request,
                        VerificationControlResponse as Response,
                    };
                    let caller = LifecycleCaller::Operator {
                        uid: self.operator_uid,
                    };
                    let result = match *request {
                        Request::SaveResult { request, selection } => broker
                            .save_result(session, &request, &selection)
                            .map(|result| Response::SavedResult {
                                result: Box::new(result),
                            }),
                        Request::Park { request } => broker
                            .request_lifecycle(session, &caller, &request)
                            .map(|receipt| Response::Parked {
                                head: louiselm_skills::launch_receipt::ReceiptHead {
                                    sequence: receipt.payload.sequence,
                                    digest: receipt.digest().to_string(),
                                },
                            }),
                        Request::Export { request } => broker
                            .export_verification(session, &caller, &request)
                            .and_then(|evidence| {
                                Ok(Response::Exported {
                                    export_digest: evidence
                                        .digest()
                                        .map_err(BrokerError::Policy)?
                                        .to_string(),
                                    evidence: Box::new(evidence),
                                })
                            }),
                        Request::Run { request } => broker
                            .run_verification(session, &caller, &request)
                            .map(|record| Response::Executed {
                                commands_passed: record.execution.commands_passed(),
                                record: Box::new(record),
                            }),
                        Request::Stage { .. }
                        | Request::StageRefresh { .. }
                        | Request::AcceptSavedResult { .. }
                        | Request::Status { .. }
                        | Request::SavedReviewPage { .. }
                        | Request::SavedResult { .. } => Err(BrokerError::InvalidGrant),
                    }
                    .map_err(|_| InspectError::StatusUnavailable);
                    let _ = reply.send(result);
                }
            }
            WorkerQuery::Waiver {
                expires,
                request,
                reply,
            } => {
                if Instant::now() < expires {
                    let result = broker
                        .waiver_control(session, self.operator_uid, &request)
                        .map_err(|error| match error {
                            BrokerError::Waiver(error) => error,
                            _ => louiselm_skills::broker::waiver::WaiverError::Unavailable,
                        });
                    // A disconnected operator can inspect the durable result later.
                    let _ = reply.send(result);
                }
            }
            WorkerQuery::ProviderExtension {
                expires,
                request,
                reply,
            } => {
                if Instant::now() < expires {
                    // A disconnected operator can retry the same request later.
                    let _ = reply.send(broker.extend_provider_budget(
                        session,
                        self.operator_uid,
                        &request,
                    ));
                }
            }
            WorkerQuery::Status(query) => {
                if Instant::now() < query.expires {
                    let result = broker.session_status(
                        session,
                        &LifecycleCaller::Operator {
                            uid: self.operator_uid,
                        },
                    );
                    // This query is observational. Client timeout/disconnect
                    // cannot cancel another operation or renew authority.
                    let _ = query
                        .reply
                        .send(result.map_err(|_| InspectError::StatusUnavailable));
                }
            }
        }
        false
    }

    pub(super) fn run_session(
        &self,
        broker: &Arc<InstalledBroker>,
        session: &mut BrokerSession,
    ) -> Result<(), BrokerError> {
        let id = session.authorization().session_id.clone();
        let (sender, requests) = mpsc::sync_channel(1);
        match self
            .sessions
            .lock()
            .map_err(|_| BrokerError::InvalidGrant)?
            .entry(id.clone())
        {
            Entry::Vacant(entry) => {
                entry.insert(sender);
            }
            Entry::Occupied(_) => return Err(BrokerError::DuplicateAuthorization),
        }
        let result = (|| {
            let mut posture_check = Instant::now();
            let mut posture_unavailable = false;
            let mut provider_hold_unavailable = false;
            let mut skill_quarantine_unavailable = false;
            loop {
                if Instant::now() >= posture_check {
                    report_transition(
                        broker.project_posture_attention(session).is_ok(),
                        &mut posture_unavailable,
                        "louiselm-control: posture Attention unavailable; retained conditions unchanged",
                    );
                    report_transition(
                        broker.settle_provider_hold(session).is_ok(),
                        &mut provider_hold_unavailable,
                        "louiselm-control: Provider budget hold not settled; retrying",
                    );
                    report_transition(
                        broker.settle_skill_quarantine(session).is_ok(),
                        &mut skill_quarantine_unavailable,
                        "louiselm-control: skill quarantine not settled; retrying",
                    );
                    posture_check = Instant::now() + Duration::from_secs(1);
                }
                if let Ok(query) = requests.try_recv() {
                    if self.answer(broker, session, query) {
                        return Ok(());
                    }
                    if session.channel().is_closed() {
                        return Err(BrokerError::Transport(TransportError::Closed));
                    }
                }
                let (ready, received) = mpsc::sync_channel(1);
                session
                    .channel()
                    .wait_readable(
                        IDLE_SLICE,
                        Box::new(move |result| {
                            let _ = ready.send(result);
                        }),
                    )
                    .map_err(BrokerError::Transport)?;
                let readable = received
                    .recv()
                    .map_err(|_| BrokerError::Transport(TransportError::Closed))?
                    .map_err(BrokerError::Transport)?;
                if readable && broker.step(session)? {
                    return Ok(());
                }
                broker.drive_provider(session)?;
            }
        })();
        self.sessions
            .lock()
            .map_err(|_| BrokerError::InvalidGrant)?
            .remove(&id);
        result
    }
}

fn request_status(
    sender: &SyncSender<WorkerQuery>,
    deadline: Instant,
) -> Result<SessionStatus, InspectError> {
    let now = Instant::now();
    if now >= deadline {
        return Err(InspectError::StatusUnavailable);
    }
    let expires = deadline.min(now + QUERY_TIMEOUT);
    let (reply, receive) = mpsc::sync_channel(1);
    sender
        .try_send(WorkerQuery::Status(Query { expires, reply }))
        .map_err(|_| InspectError::StatusUnavailable)?;
    receive
        .recv_timeout(expires.saturating_duration_since(Instant::now()))
        .map_err(|_| InspectError::StatusUnavailable)?
}

/// Reports a recurring upkeep failure once per failing stretch, not every tick.
fn report_transition(succeeded: bool, failing: &mut bool, message: &str) {
    if succeeded {
        *failing = false;
    } else if !*failing {
        eprintln!("{message}");
        *failing = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn staging_preserves_only_the_known_space_refusal() {
        let write = BrokerError::Workspace(louiselm_skills::workspace::WorkspaceError::Io(
            rustix::io::Errno::NOSPC.into(),
        ));
        assert_eq!(staging_error(write), InspectError::StagingEnospc);
        assert_eq!(
            staging_error(BrokerError::Storage(rustix::io::Errno::NOSPC.into())),
            InspectError::StagingEnospc
        );
        assert_eq!(
            staging_error(BrokerError::Storage(io::ErrorKind::PermissionDenied.into())),
            InspectError::StatusUnavailable
        );
    }

    #[test]
    #[allow(
        clippy::unwrap_used,
        reason = "Bounded queue fixture asserts the deadline contract."
    )]
    fn expired_exchange_never_queues_or_renews_a_worker_wait() {
        let (sender, receiver) = mpsc::sync_channel::<WorkerQuery>(1);
        let worker = thread::spawn(move || {
            if let Ok(WorkerQuery::Status(query)) =
                receiver.recv_timeout(Duration::from_millis(100))
            {
                let _ = query.reply.send(Err(InspectError::UnknownSession));
                true
            } else {
                false
            }
        });
        let result = request_status(&sender, Instant::now());
        drop(sender);
        let queued = worker.join().unwrap();
        assert_eq!(result, Err(InspectError::StatusUnavailable));
        assert!(!queued);
    }

    #[test]
    #[allow(
        clippy::unwrap_used,
        reason = "Bounded queue fixture asserts the deadline contract."
    )]
    fn queue_expiry_and_wait_are_clamped_to_the_exchange_deadline() {
        let (sender, receiver) = mpsc::sync_channel::<WorkerQuery>(1);
        let deadline = Instant::now() + Duration::from_millis(50);
        let worker = thread::spawn(move || {
            let WorkerQuery::Status(query) = receiver.recv_timeout(Duration::from_secs(1)).unwrap()
            else {
                return;
            };
            assert_eq!(query.expires, deadline);
            thread::sleep(Duration::from_millis(150));
            let _ = query.reply.send(Err(InspectError::UnknownSession));
        });
        assert_eq!(
            request_status(&sender, deadline),
            Err(InspectError::StatusUnavailable)
        );
        worker.join().unwrap();
    }
}
