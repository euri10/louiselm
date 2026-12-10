//! Owner-authorized, scoped prepared-Run read delivery.

use std::time::Instant;

use sha2::{Digest, Sha256};

use super::super::{
    Frame, Request, fixed,
    prepared_owner::{OwnerPreparedError, OwnerRunReader},
    prepared_selection::project_detail,
    run_probe::Probe,
    saved_review::{self, NativePage},
    saved_review_query,
    socket::ControllerRegistry,
    source::PhoneSourceError,
    verify_phone_control_frame,
};
use super::{Authority, OwnerReadTiming, ReadPermit, Refusal, State, StoredGrant, refusal};
use crate::{PairingRegistry, RunProjectBinding};

#[derive(Clone, Copy)]
enum OwnerDelivery<'a> {
    Live(&'a Probe, &'a ControllerRegistry),
    Session(&'a ControllerRegistry, Option<bool>),
    Saved(SavedStage<'a>),
}

#[derive(Clone, Copy)]
enum SavedStage<'a> {
    Preflight,
    Finish(Option<&'a NativePage>),
}

impl Authority {
    pub(in crate::phone_control) fn finish_owner_delivery(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        reader: Option<&OwnerRunReader>,
    ) -> Result<serde_json::Value, Refusal> {
        self.finish_owner_delivery_inner(permit, pairing, credential, reader, None)
    }

    pub(in crate::phone_control) fn finish_live_owner_delivery(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        reader: Option<&OwnerRunReader>,
        probe: &Probe,
        controllers: &ControllerRegistry,
    ) -> Result<serde_json::Value, Refusal> {
        self.finish_owner_delivery_inner(
            permit,
            pairing,
            credential,
            reader,
            Some(OwnerDelivery::Live(probe, controllers)),
        )
    }

    pub(in crate::phone_control) fn finish_run_session_delivery(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        reader: Option<&OwnerRunReader>,
        controllers: &ControllerRegistry,
        success: bool,
    ) -> Result<(), Refusal> {
        self.finish_owner_delivery_inner(
            permit,
            pairing,
            credential,
            reader,
            Some(OwnerDelivery::Session(controllers, Some(success))),
        )
        .map(|_| ())
    }

    pub(in crate::phone_control) fn preflight_run_session_delivery(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        reader: Option<&OwnerRunReader>,
        controllers: &ControllerRegistry,
    ) -> Result<(), Refusal> {
        self.finish_owner_delivery_inner(
            permit,
            pairing,
            credential,
            reader,
            Some(OwnerDelivery::Session(controllers, None)),
        )
        .map(|_| ())
    }

    pub(in crate::phone_control) fn preflight_saved_review(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        reader: Option<&OwnerRunReader>,
    ) -> Result<(), Refusal> {
        self.finish_owner_delivery_inner(
            permit,
            pairing,
            credential,
            reader,
            Some(OwnerDelivery::Saved(SavedStage::Preflight)),
        )
        .map(|_| ())
    }

    pub(in crate::phone_control) fn finish_saved_review(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        reader: Option<&OwnerRunReader>,
        page: Option<&NativePage>,
    ) -> Result<serde_json::Value, Refusal> {
        self.finish_owner_delivery_inner(
            permit,
            pairing,
            credential,
            reader,
            Some(OwnerDelivery::Saved(SavedStage::Finish(page))),
        )
    }

    fn finish_owner_delivery_inner(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        reader: Option<&OwnerRunReader>,
        delivery: Option<OwnerDelivery<'_>>,
    ) -> Result<serde_json::Value, Refusal> {
        let now = Instant::now();
        let wall_ms = crate::time::now_ms();
        let started = Instant::now();
        let mut state = self.lock()?;
        let result = pairing.with_authenticated_device(credential, |device| {
            if device != Some(permit.device.as_str()) {
                return Err(Refusal::Revoked);
            }
            if Sha256::digest(&permit.frame).as_slice() != permit.frame_sha256 {
                return Err(Refusal::Unauthenticated);
            }
            verify_phone_control_frame(&permit.frame, &self.receiver_identity).map_err(refusal)?;
            let frame: Frame =
                serde_json::from_slice(&permit.frame).map_err(|_| Refusal::Malformed)?;
            let request = &frame.request;
            if !matches!(request.action, 52..=57 | 80)
                || request.operation_id != permit.operation_id
                || request.grant_id != permit.grant_id
                || request.period_id != permit.period_id
            {
                return Err(Refusal::Unauthenticated);
            }
            let grant = state
                .grants
                .get(&permit.device)
                .cloned()
                .ok_or(Refusal::Revoked)?;
            grant.require_approved_scope()?;
            if grant.grant_id != permit.grant_id
                || grant.grant_revision != request.grant_revision
                || grant.enrolled_key != frame.grant.enrolled_key
                || grant.read_key != frame.grant.read_key
                || grant.receiver_identity != self.receiver_identity
            {
                return Err(Refusal::Revoked);
            }
            if !grant.scope.groups.iter().any(|group| group == "read") {
                return Err(Refusal::OutOfScope);
            }
            let reader = reader.ok_or(Refusal::Unsupported)?;
            let timing = OwnerReadTiming {
                now,
                wall_ms,
                started,
            };
            match request.action {
                52 => self.prepared_page(&mut state, permit, request, reader, &grant, timing),
                53 => self.prepared_detail(&mut state, permit, request, reader, &grant, timing),
                54 => self.run_page(&mut state, permit, request, reader, &grant, timing),
                55 => self.run_detail(&mut state, permit, request, reader, &grant, timing),
                56 => {
                    let Some(OwnerDelivery::Live(probe, controllers)) = delivery else {
                        return Err(Refusal::Unavailable);
                    };
                    self.run_live(
                        &mut state,
                        permit,
                        request,
                        reader,
                        &grant,
                        timing,
                        (probe, controllers),
                    )
                }
                57 => {
                    let Some(OwnerDelivery::Session(controllers, success)) = delivery else {
                        return Err(Refusal::Unavailable);
                    };
                    self.run_session_finish(
                        &mut state,
                        permit,
                        request,
                        reader,
                        &grant,
                        timing,
                        (controllers, success),
                    )
                }
                80 => {
                    let Some(OwnerDelivery::Saved(mode)) = delivery else {
                        return Err(Refusal::Unavailable);
                    };
                    self.saved_review(&mut state, permit, request, reader, &grant, timing, mode)
                }
                _ => Err(Refusal::Unsupported),
            }
        });
        if !matches!(&result, Ok(Ok(_))) {
            state.pending_reads.remove(&permit.operation_id);
        }
        result.map_err(|_| Refusal::Unavailable)?
    }

    pub(super) fn binding_in_scope(
        &self,
        grant: &StoredGrant,
        binding: &RunProjectBinding,
    ) -> Result<bool, Refusal> {
        grant.require_approved_scope()?;
        if !binding
            .agents
            .iter()
            .all(|agent| grant.scope.agents.contains(agent))
        {
            return Ok(false);
        }
        let projects = self.projects.as_ref().map_err(|_| Refusal::Unavailable)?;
        if let Some(roots) = grant.project_roots()? {
            projects
                .matches_scope(binding, roots, &grant.scope.agents)
                .map_err(|_| Refusal::Unavailable)
        } else {
            Ok(grant.legacy_project_confirmed(&binding.project_id)?
                && projects
                    .matches_current_parent(&binding.project_id, &grant.scope.projects)
                    .map_err(|_| Refusal::Unavailable)?)
        }
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "both fences use the same current authority and Run binding"
    )]
    fn saved_review(
        &self,
        state: &mut State,
        permit: &ReadPermit,
        request: &Request,
        reader: &OwnerRunReader,
        grant: &StoredGrant,
        timing: OwnerReadTiming,
        mode: SavedStage<'_>,
    ) -> Result<serde_json::Value, Refusal> {
        let query = saved_review_query(request).map_err(refusal)?;
        reader
            .with_bound_run_checkout(&query.run_id, 0, |binding, _, checkout| {
                if !self.binding_in_scope(grant, binding)? {
                    return Err(Refusal::OutOfScope);
                }
                match mode {
                    SavedStage::Preflight => {
                        self.check_pending_read_locked(state, permit, timing.now, timing.started)?;
                        Ok(serde_json::json!({}))
                    }
                    SavedStage::Finish(page) => {
                        let Some(page) = page else {
                            self.finish_read_locked(
                                state,
                                permit,
                                false,
                                timing.now,
                                timing.wall_ms,
                                timing.started,
                            )?;
                            return Err(Refusal::Unavailable);
                        };
                        let projection = saved_review::project(
                            page,
                            &query,
                            binding,
                            checkout,
                            &request.operation_id,
                        )?;
                        self.finish_read_locked(
                            state,
                            permit,
                            true,
                            timing.now,
                            timing.wall_ms,
                            timing.started,
                        )?;
                        Ok(projection)
                    }
                }
            })
            .map_err(|error| prepared_read_refusal(&error))?
    }

    fn prepared_detail(
        &self,
        state: &mut State,
        permit: &ReadPermit,
        request: &Request,
        reader: &OwnerRunReader,
        grant: &StoredGrant,
        timing: OwnerReadTiming,
    ) -> Result<serde_json::Value, Refusal> {
        reader.with_published(&request.subject_id, request.expected_revision, |saved, owner| {
            if !self.binding_in_scope(grant, &saved.binding)? {
                return Err(Refusal::OutOfScope);
            }
            let detail = project_detail(saved, owner).map_err(|_| Refusal::Unavailable)?;
            self.finish_read_locked(state, permit, true, timing.now, timing.wall_ms, timing.started)?;
            Ok(serde_json::json!({"v":1,"type":"prepared_detail","request_id":request.operation_id,
                "registration_id":request.subject_id,"run_id":saved.binding.run_id,
                "revision":saved.revision,"detail":detail}))
        }).map_err(|error| prepared_read_refusal(&error))?
    }

    fn prepared_page(
        &self,
        state: &mut State,
        permit: &ReadPermit,
        request: &Request,
        reader: &OwnerRunReader,
        grant: &StoredGrant,
        timing: OwnerReadTiming,
    ) -> Result<serde_json::Value, Refusal> {
        let after = if fixed::<16>(&request.payload).map_err(refusal)? == [0; 16] {
            ""
        } else {
            &request.payload
        };
        for (summary, binding) in reader
            .candidates()
            .map_err(|error| prepared_read_refusal(&error))?
        {
            if summary.id.as_str() <= after || !self.binding_in_scope(grant, &binding)? {
                continue;
            }
            let result = reader.with_published(&summary.id, summary.revision, |saved, owner| {
                if saved.binding != binding || !self.binding_in_scope(grant, &saved.binding)? {
                    return Err(Refusal::OutOfScope);
                }
                project_detail(saved, owner).map_err(|_| Refusal::Unavailable)?;
                self.finish_read_locked(state, permit, true, timing.now, timing.wall_ms, timing.started)?;
                Ok(serde_json::json!({"v":1,"type":"prepared_page","request_id":request.operation_id,
                    "items":[{"registration_id":summary.id,"run_id":saved.binding.run_id,"revision":saved.revision,"state":"prepared"}],
                    "next_after":summary.id}))
            }).map_err(|error| prepared_read_refusal(&error));
            match result {
                Ok(Ok(page)) => return Ok(page),
                Err(Refusal::StaleSubject) | Ok(Err(Refusal::OutOfScope)) => {}
                Err(error) | Ok(Err(error)) => return Err(error),
            }
        }
        self.finish_read_locked(
            state,
            permit,
            true,
            timing.now,
            timing.wall_ms,
            timing.started,
        )?;
        Ok(
            serde_json::json!({"v":1,"type":"prepared_page","request_id":request.operation_id,"items":[],"next_after":""}),
        )
    }
}

fn prepared_read_refusal(error: &OwnerPreparedError) -> Refusal {
    match error {
        OwnerPreparedError::Source(PhoneSourceError::Unsupported) => Refusal::Unsupported,
        OwnerPreparedError::Run(crate::RunStoreError::Invalid(_))
        | OwnerPreparedError::Prepared(crate::PreparedRunError::Invalid(_)) => {
            Refusal::StaleSubject
        }
        _ => Refusal::Unavailable,
    }
}
