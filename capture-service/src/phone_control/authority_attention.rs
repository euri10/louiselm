//! Scoped, explicitly signed dismissal of confirmed stopped Session turns.

use std::time::Instant;

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::super::{
    Frame, attention_dismiss_query,
    attention_history::{self, RecordedResult},
    attention_seen_query, verify_phone_control_frame,
};
use super::{Authority, ReadPermit, Refusal, State, StoredGrant, refusal};
use crate::{
    AttentionKey, AttentionKind, AttentionSnapshot, AttentionStore, AttentionSubjectKind,
    PairingRegistry, attention::StopRecord,
};
use std::path::Path;

impl Authority {
    pub(in crate::phone_control) fn dismiss_stopped_attention(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        attention: Option<&AttentionStore>,
    ) -> Result<Value, Refusal> {
        let started = Instant::now();
        let mut state = self.lock()?;
        let result = pairing.with_authenticated_device(credential, |device| {
            if device != Some(permit.device.as_str())
                || Sha256::digest(&permit.frame).as_slice() != permit.frame_sha256
            {
                return Err(Refusal::Revoked);
            }
            verify_phone_control_frame(&permit.frame, &self.receiver_identity).map_err(refusal)?;
            let frame: Frame =
                serde_json::from_slice(&permit.frame).map_err(|_| Refusal::Malformed)?;
            let request = &frame.request;
            if request.action != 86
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
            grant.require_action_group(request.action)?;
            let target = attention_dismiss_query(request).map_err(refusal)?;
            let store = attention.ok_or(Refusal::Unsupported)?;
            let snapshot = store.snapshot().map_err(|_| Refusal::Unavailable)?;
            if snapshot.generation != request.expected_revision {
                return Err(Refusal::StaleSubject);
            }
            let records = store
                .stopped_records(&snapshot)
                .ok_or(Refusal::StaleSubject)?;
            let mut selected = Vec::new();
            let mut matches = 0;
            for record in records {
                if target
                    .as_ref()
                    .is_some_and(|id| id != &record.key.source_operation_id)
                {
                    continue;
                }
                matches += 1;
                if self.attention_record_in_scope(&grant, &record)? {
                    selected.push(record);
                }
            }
            if target.is_some() && (matches != 1 || selected.len() != 1) {
                return Err(Refusal::OutOfScope);
            }
            self.check_pending_read_locked(&mut state, permit, Instant::now(), started)?;
            self.finish_read_locked(
                &mut state,
                permit,
                true,
                Instant::now(),
                crate::time::now_ms(),
                started,
            )?;
            let dismissed = selected.len();
            let generation = if selected.is_empty() {
                snapshot.generation
            } else {
                store
                    .clear_scoped_stopped(snapshot.generation, &selected)
                    .map_err(|_| Refusal::StaleSubject)?
                    .generation
            };
            Ok(
                json!({"v":1,"type":"attention_dismissed","request_id":permit.operation_id,
                "generation":generation,"dismissed":dismissed}),
            )
        });
        if !matches!(&result, Ok(Ok(_))) {
            state.pending_reads.remove(&permit.operation_id);
        }
        result.map_err(|_| Refusal::Unavailable)?
    }

    fn attention_record_in_scope(
        &self,
        grant: &StoredGrant,
        record: &StopRecord,
    ) -> Result<bool, Refusal> {
        let Some(roots) = grant.project_roots()? else {
            // Path-only grants still need an explicitly confirmed project.
            return self.attention_project_in_scope(grant, &record.agent, &record.working_dir);
        };
        if !grant.scope.agents.contains(&record.agent) {
            return Ok(false);
        }
        let directory = Path::new(&record.working_dir);
        for (id, root) in roots.iter().zip(&grant.scope.projects) {
            if directory.starts_with(root) && self.current_approved_root(id, Path::new(root))? {
                // Refuse a missing directory or a symlink redirected outside the grant.
                return Ok(directory.is_dir()
                    && directory
                        .canonicalize()
                        .is_ok_and(|path| path.starts_with(root)));
            }
        }
        Ok(false)
    }

    fn attention_project_in_scope(
        &self,
        grant: &StoredGrant,
        agent: &str,
        directory: &str,
    ) -> Result<bool, Refusal> {
        if !grant.scope.agents.iter().any(|allowed| allowed == agent) {
            return Ok(false);
        }
        let projects = self.projects.as_ref().map_err(|_| Refusal::Unavailable)?;
        let mut cursor = String::new();
        loop {
            let page = projects
                .projects_after(&cursor)
                .map_err(|_| Refusal::Unavailable)?;
            for project in page.projects {
                if project.path == directory
                    && self.current_selection_project(grant, &project, false)?
                {
                    return Ok(true);
                }
            }
            match page.next_after {
                Some(next) => cursor = next,
                None => return Ok(false),
            }
        }
    }

    fn recorded_grant(
        &self,
        state: &mut State,
        permit: &ReadPermit,
        action: u64,
    ) -> Result<(Frame, StoredGrant), Refusal> {
        if Sha256::digest(&permit.frame).as_slice() != permit.frame_sha256 {
            return Err(Refusal::Unauthenticated);
        }
        verify_phone_control_frame(&permit.frame, &self.receiver_identity).map_err(refusal)?;
        let frame: Frame = serde_json::from_slice(&permit.frame).map_err(|_| Refusal::Malformed)?;
        let request = &frame.request;
        if request.action != action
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
        self.check_pending_read_locked(state, permit, Instant::now(), Instant::now())?;
        Ok((frame, grant))
    }

    pub(in crate::phone_control) fn prepare_recorded_attention(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        attention: Option<&AttentionStore>,
    ) -> Result<(AttentionSnapshot, Vec<String>), Refusal> {
        let mut state = self.lock()?;
        let result = pairing.with_authenticated_device(credential, |device| {
            if device != Some(permit.device.as_str()) {
                return Err(Refusal::Revoked);
            }
            let (frame, grant) = self.recorded_grant(&mut state, permit, 87)?;
            let snapshot = attention
                .ok_or(Refusal::Unsupported)?
                .snapshot()
                .map_err(|_| Refusal::Unavailable)?;
            if snapshot.generation != frame.request.expected_revision {
                return Err(Refusal::StaleSubject);
            }
            Ok((snapshot, grant.scope.agents))
        });
        if !matches!(&result, Ok(Ok(_))) {
            state.pending_reads.remove(&permit.operation_id);
        }
        result.map_err(|_| Refusal::Unavailable)?
    }

    pub(in crate::phone_control) fn finish_recorded_attention(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        attention: Option<&AttentionStore>,
        root: &Path,
        records: Vec<RecordedResult>,
    ) -> Result<Value, Refusal> {
        let started = Instant::now();
        let mut state = self.lock()?;
        let result = pairing.with_authenticated_device(credential, |device| {
            if device != Some(permit.device.as_str()) { return Err(Refusal::Revoked); }
            let (frame, grant) = self.recorded_grant(&mut state, permit, 87)?;
            let snapshot = attention.ok_or(Refusal::Unsupported)?.snapshot().map_err(|_| Refusal::Unavailable)?;
            if snapshot.generation != frame.request.expected_revision { return Err(Refusal::StaleSubject); }
            let mut rows = Vec::new();
            let mut total = 0_usize;
            for record in records {
                if !self.attention_project_in_scope(&grant, &record.agent, &record.project)? { continue; }
                let Some(current) = attention_history::revalidate(root, &record.item, &record.agent,
                    &record.connection_id, &record.log_digest, &record.connection_digest) else { continue; };
                if current.project != record.project || current.answer != record.answer { continue; }
                let evidence = attention_history::evidence_digest(&record).ok_or(Refusal::Unavailable)?;
                let row = json!({"subject_id":record.item.subject_id,"source_operation_id":record.item.source_operation_id,
                    "connection_id":record.connection_id,"agent":record.agent,"evidence_digest":evidence,"text":record.answer});
                let size = serde_json::to_vec(&row).map_err(|_| Refusal::Unavailable)?.len();
                if total.saturating_add(size) > 240_000 { continue; }
                total += size;
                rows.push(row);
            }
            self.finish_read_locked(&mut state, permit, true, Instant::now(), crate::time::now_ms(), started)?;
            Ok(json!({"v":1,"type":"attention_recorded_results","request_id":permit.operation_id,
                "generation":snapshot.generation,"items":rows}))
        });
        if !matches!(&result, Ok(Ok(_))) {
            state.pending_reads.remove(&permit.operation_id);
        }
        result.map_err(|_| Refusal::Unavailable)?
    }

    pub(in crate::phone_control) fn mark_recorded_attention_seen(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        attention: Option<&AttentionStore>,
        root: &Path,
    ) -> Result<Value, Refusal> {
        let started = Instant::now();
        let mut state = self.lock()?;
        let result = pairing.with_authenticated_device(credential, |device| {
            if device != Some(permit.device.as_str()) {
                return Err(Refusal::Revoked);
            }
            let (frame, grant) = self.recorded_grant(&mut state, permit, 88)?;
            let proofs = attention_seen_query(&frame.request).map_err(refusal)?;
            let store = attention.ok_or(Refusal::Unsupported)?;
            let snapshot = store.snapshot().map_err(|_| Refusal::Unavailable)?;
            if snapshot.generation != frame.request.expected_revision {
                return Err(Refusal::StaleSubject);
            }
            let mut checked = Vec::new();
            let mut keys = Vec::new();
            for proof in proofs {
                let item = snapshot
                    .items
                    .iter()
                    .find(|item| {
                        item.subject_kind == AttentionSubjectKind::Session
                            && item.kind == AttentionKind::TurnReady
                            && item.subject_id == proof.session_id
                            && item.source_operation_id == proof.source_operation_id
                    })
                    .ok_or(Refusal::StaleSubject)?;
                let agents: Vec<_> = grant
                    .scope
                    .agents
                    .iter()
                    .filter(|agent| {
                        attention_history::legacy_key(agent, &item.subject_id)
                            == item.source_operation_id
                    })
                    .collect();
                if agents.len() != 1 {
                    return Err(Refusal::OutOfScope);
                }
                let agent = agents[0].clone();
                let record = attention_history::revalidate_evidence(
                    root,
                    item,
                    &agent,
                    &proof.connection_id,
                    &proof.evidence_digest,
                )
                .ok_or(Refusal::StaleSubject)?;
                if !self.attention_project_in_scope(&grant, &agent, &record.project)? {
                    return Err(Refusal::OutOfScope);
                }
                keys.push(AttentionKey {
                    subject_kind: item.subject_kind,
                    subject_id: item.subject_id.clone(),
                    kind: item.kind,
                    source_operation_id: item.source_operation_id.clone(),
                });
                checked.push((proof, item.clone(), agent, record.project));
            }
            self.finish_read_locked(
                &mut state,
                permit,
                true,
                Instant::now(),
                crate::time::now_ms(),
                started,
            )?;
            let current = store
                .clear_checked_seen(snapshot.generation, &keys, &|| {
                    checked.iter().all(|(proof, item, agent, project)| {
                        attention_history::revalidate_evidence(
                            root,
                            item,
                            agent,
                            &proof.connection_id,
                            &proof.evidence_digest,
                        )
                        .is_some_and(|record| {
                            record.project == *project
                                && self
                                    .attention_project_in_scope(&grant, agent, project)
                                    .unwrap_or(false)
                        })
                    })
                })
                .map_err(|_| Refusal::StaleSubject)?;
            Ok(
                json!({"v":1,"type":"attention_seen","request_id":permit.operation_id,
                "generation":current.generation,"cleared":keys.len()}),
            )
        });
        if !matches!(&result, Ok(Ok(_))) {
            state.pending_reads.remove(&permit.operation_id);
        }
        result.map_err(|_| Refusal::Unavailable)?
    }
}
