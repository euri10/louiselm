//! Durable grants and ephemeral phone-control authority.

#[path = "authority_selection.rs"]
mod selection;
#[path = "authority_send.rs"]
mod send;
#[path = "sleep_clock.rs"]
mod sleep_clock;
pub(crate) use sleep_clock::verify_descriptor as verify_clock_descriptor;
#[path = "process_check.rs"]
mod process_check;
pub(crate) use process_check::verify_descriptor as verify_process_descriptor;
#[path = "authority_voice.rs"]
mod voice;
#[path = "authority_voice_job.rs"]
mod voice_job;

use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};

use aws_lc_rs::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;

use super::{
    ActionEvidence, ActionEvidenceStore, Frame, GrantRecord, HistoryQuery, KeyRole, MAX_FRAME,
    MAX_INTEGER, PeriodRecord, PhoneControlError, Proof, Request, enrolled_keys, fixed, key,
    read_action, validate_controller_request, validate_history_request_shape, validate_list,
    validate_proof_shape, verify_enrolled_proof, verify_phone_control_frame,
};
use crate::{
    PairingRegistry, PhoneProjectError, PhoneProjectPage, PhoneProjectRootPage, PhoneProjectStore,
    hex::lower_hex, permissions::set_private_permissions,
};

const OFFER_LIFETIME: Duration = Duration::from_secs(120);
const IDLE_LIFETIME: Duration = Duration::from_secs(300);
const ABSOLUTE_LIFETIME: Duration = Duration::from_secs(3_600);
const MAX_STORED_BYTES: u64 = 1_048_576;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Refusal {
    Unauthenticated,
    Expired,
    Revoked,
    OutOfScope,
    StaleSubject,
    Malformed,
    Unsupported,
    Unavailable,
}

impl Refusal {
    pub(super) fn code(self) -> &'static str {
        match self {
            Self::Unauthenticated => "unauthenticated",
            Self::Expired => "expired",
            Self::Revoked => "revoked",
            Self::OutOfScope => "out_of_scope",
            Self::StaleSubject => "stale_subject",
            Self::Malformed => "malformed",
            Self::Unsupported => "unsupported",
            Self::Unavailable => "unavailable",
        }
    }
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Scope {
    pub(super) projects: Vec<String>,
    pub(super) agents: Vec<String>,
    pub(super) groups: Vec<String>,
}

impl Scope {
    // Older seals cover the complete original scope. Only forward groups
    // supported by today's controller, without rewriting the signed record.
    fn controller_groups(&self) -> Vec<String> {
        self.groups
            .iter()
            .filter(|group| matches!(group.as_str(), "read" | "operate_sessions"))
            .cloned()
            .collect()
    }
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct StoredGrant {
    pub(super) device_id: String,
    pub(super) enrollment_id: String,
    pub(super) grant_id: String,
    pub(super) grant_revision: u64,
    pub(super) enrolled_key: String,
    // Absence identifies a retired one-key grant, never a usable enrollment.
    #[serde(default)]
    pub(super) read_key: String,
    pub(super) receiver_identity: String,
    pub(super) scope: Scope,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(super) project_root_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    project_roots_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    grant_scope_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    legacy_scope_approval_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    confirmed_project_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    legacy_confirmations_sha256: Option<String>,
    #[serde(skip)]
    project_scope_valid: bool,
    #[serde(skip)]
    legacy_confirmations_valid: bool,
    #[serde(skip)]
    scope_approved: bool,
}

impl StoredGrant {
    fn check_history_scope(
        &self,
        request: &Request,
        evidence: &ActionEvidence,
    ) -> Result<(), Refusal> {
        let identity = &evidence.identity;
        if identity.receiver_identity != self.receiver_identity
            || identity.controller_id != request.controller_id
            || identity.subject_id != request.subject_id
        {
            return Err(Refusal::StaleSubject);
        }
        if !self.scope.agents.contains(&identity.agent)
            || !self
                .scope
                .projects
                .iter()
                .any(|project| Path::new(&identity.project).starts_with(project))
        {
            return Err(Refusal::OutOfScope);
        }
        Ok(())
    }

    fn verify_proof(&self, proof: &Proof) -> Result<KeyRole, Refusal> {
        verify_enrolled_proof(proof, &self.enrolled_key, &self.read_key).map_err(refusal)
    }

    fn require_action_group(&self, action: u64) -> Result<(), Refusal> {
        let group = if read_action(action) {
            "read"
        } else {
            "operate_sessions"
        };
        if !self.scope.groups.iter().any(|value| value == group)
            || (matches!(action, 13 | 14) && !self.scope.groups.iter().any(|value| value == "read"))
        {
            return Err(Refusal::OutOfScope);
        }
        Ok(())
    }

    fn require_approved_scope(&self) -> Result<(), Refusal> {
        if self.scope_approved {
            Ok(())
        } else {
            Err(Refusal::Unavailable)
        }
    }

    pub(super) fn project_roots(&self) -> Result<Option<&[String]>, Refusal> {
        if !self.project_scope_valid {
            return Err(Refusal::Unavailable);
        }
        Ok(self
            .project_roots_sha256
            .as_ref()
            .map(|_| self.project_root_ids.as_slice()))
    }

    fn legacy_project_confirmed(&self, project_id: &str) -> Result<bool, Refusal> {
        if self.project_roots()?.is_some() || !self.legacy_confirmations_valid {
            return Err(Refusal::Unavailable);
        }
        Ok(self.confirmed_project_ids.iter().any(|id| id == project_id))
    }
}

#[derive(Serialize)]
pub(super) struct GrantInspection {
    pub(super) grant_id: String,
    pub(super) grant_revision: u64,
    pub(super) enrolled_key: String,
    pub(super) read_key: String,
    pub(super) receiver_identity: String,
    pub(super) scope: Scope,
    pub(super) scope_digest: String,
    pub(super) scope_approved: bool,
    pub(super) project_confirmations_valid: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct LegacyScopeApproval {
    pub(super) grant_id: String,
    pub(super) grant_revision: u64,
    pub(super) scope_digest: String,
    pub(super) enrolled_key: String,
    pub(super) scope: Scope,
}

#[derive(Default, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct StoredState {
    grants: BTreeMap<String, StoredGrant>,
    revisions: BTreeMap<String, u64>,
}

fn read_stored_state(path: &Path) -> Result<StoredState, Refusal> {
    let mut bytes = Vec::new();
    File::open(path)
        .map_err(|_| Refusal::Unavailable)?
        .take(MAX_STORED_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| Refusal::Unavailable)?;
    if bytes.len() as u64 > MAX_STORED_BYTES {
        return Err(Refusal::Unavailable);
    }
    let mut stored: StoredState =
        serde_json::from_slice(&bytes).map_err(|_| Refusal::Unavailable)?;
    if stored
        .revisions
        .values()
        .any(|revision| *revision == 0 || *revision > MAX_INTEGER)
    {
        return Err(Refusal::Unavailable);
    }
    for (device, grant) in &mut stored.grants {
        if device != &grant.device_id
            || fixed::<16>(&grant.enrollment_id).is_err()
            || fixed::<16>(&grant.grant_id).is_err()
            || fixed::<32>(&grant.receiver_identity).is_err()
            || key(&grant.enrolled_key).is_err()
            || grant.grant_revision == 0
            || grant.grant_revision > MAX_INTEGER
            || stored.revisions.get(device) != Some(&grant.grant_revision)
            || validate_stored_scope(&grant.scope).is_err()
        {
            return Err(Refusal::Unavailable);
        }
        if grant.read_key.is_empty() {
            continue;
        }
        enrolled_keys(&grant.enrolled_key, &grant.read_key).map_err(|_| Refusal::Unavailable)?;
        if let Some(seal) = &grant.grant_scope_sha256 {
            if grant_scope_hash(grant).map_err(|_| Refusal::Unavailable)? != *seal {
                return Err(Refusal::Unavailable);
            }
        } else if grant.project_roots_sha256.is_some() {
            return Err(Refusal::Unavailable);
        }
        grant.scope_approved = grant.project_roots_sha256.is_some()
            || (grant.project_root_ids.is_empty()
                && grant.grant_scope_sha256.is_some()
                && grant.legacy_scope_approval_sha256 == grant.grant_scope_sha256);
        grant.project_scope_valid = project_scope_valid(grant);
        grant.legacy_confirmations_valid = legacy_confirmations_valid(grant);
    }
    // Keep revision counters, but never load one-key grants into live authority.
    // A fresh, explicit enrollment replaces them; no old grant or seal is upgraded.
    stored.grants.retain(|_, grant| !grant.read_key.is_empty());
    Ok(stored)
}

fn verify_enrolled_send(path: &Path, frame: &Frame, receiver: &str) -> Result<(), Refusal> {
    let stored = read_stored_state(path)?;
    let mut matching = stored
        .grants
        .values()
        .filter(|grant| grant.grant_id == frame.grant.grant_id);
    let grant = matching.next().ok_or(Refusal::Unauthenticated)?;
    if matching.next().is_some()
        || !grant.scope_approved
        || !grant.project_scope_valid
        || grant.receiver_identity != receiver
        || grant.grant_revision != frame.grant.grant_revision
        || grant.enrolled_key != frame.grant.enrolled_key
        || grant.read_key != frame.grant.read_key
        || grant.scope.projects != frame.grant.projects
        || grant.scope.agents != frame.grant.agents
        || grant.scope.controller_groups() != frame.grant.groups
        || !grant
            .scope
            .groups
            .iter()
            .any(|group| group == "operate_sessions")
        || (matches!(frame.request.action, 13 | 14)
            && !grant.scope.groups.iter().any(|group| group == "read"))
    {
        return Err(Refusal::Unauthenticated);
    }
    Ok(())
}

/// Verify a native frame and independently bind Sends to the local enrollment.
pub(crate) fn verify_native_frame(
    input: &[u8],
    receiver: &str,
    enrollment_path: &Path,
) -> Result<(), super::PhoneControlError> {
    use super::PhoneControlError;
    verify_phone_control_frame(input, receiver)?;
    let frame: Frame = serde_json::from_slice(input).map_err(|_| PhoneControlError::Malformed)?;
    if matches!(
        frame.kind.as_str(),
        "send_prompt"
            | "answer_question"
            | "queue_cancel"
            | "queue_move"
            | "queue_replace"
            | "queue_continue"
            | "stop_turn"
            | "stop_and_send"
            | "dispatch_replacement"
            | "set_setting"
            | "close_session"
            | "create_session"
    ) {
        verify_enrolled_send(enrollment_path, &frame, receiver).map_err(
            |refusal| match refusal {
                Refusal::Unavailable => PhoneControlError::Unavailable,
                _ => PhoneControlError::Unauthenticated,
            },
        )?;
    }
    Ok(())
}

#[derive(Clone, Eq, PartialEq)]
pub(super) struct EnrollmentOffer {
    pub(super) enrollment_id: String,
    pub(super) matching_code: String,
    pub(super) expires_at_ms: u64,
}

impl std::fmt::Debug for EnrollmentOffer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("EnrollmentOffer(redacted)")
    }
}

struct PendingEnrollment {
    offer: EnrollmentOffer,
    deadline: Instant,
    failures: u8,
    enrolled_key: Option<String>,
    read_key: Option<String>,
}

pub(super) enum EnrollmentStatus {
    Pending {
        offer: EnrollmentOffer,
        enrolled_key: Option<String>,
        read_key: Option<String>,
    },
    Granted(Box<StoredGrant>),
    Ended(EndReason),
}

#[derive(Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum EndReason {
    Cancelled,
    Refused,
    Expired,
}

struct EndedOffer {
    id: String,
    reason: EndReason,
    at: Instant,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct IssuedChallenge {
    pub(super) grant_id: String,
    pub(super) grant_revision: u64,
    pub(super) receiver_identity: String,
    pub(super) challenge_id: String,
    pub(super) challenge: String,
    pub(super) expires_at_ms: u64,
}

struct PendingChallenge {
    challenge: IssuedChallenge,
    deadline: Instant,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct Lease {
    pub(super) period_id: String,
    pub(super) idle_expires_at_ms: u64,
    pub(super) absolute_expires_at_ms: u64,
}

struct WorkingLease {
    public: Lease,
    proof: Proof,
    idle_deadline: Instant,
    absolute_deadline: Instant,
    sleep: sleep_clock::Lease,
    role: KeyRole,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct ReadPermit {
    device: String,
    grant_id: String,
    period_id: String,
    operation_id: String,
    interaction: bool,
    interaction_started: Instant,
    sleep_started: sleep_clock::Sample,
    frame_sha256: [u8; 32],
    pub(super) frame: Vec<u8>,
    pub(super) operate_sessions: bool,
}

#[derive(Debug, Eq, PartialEq)]
pub(super) enum History {
    Excluded {
        operation_id: String,
        receiver: String,
        at_ms: u64,
        evidence: String,
    },
    Record(Box<ActionEvidence>),
    Page {
        records: Vec<ActionEvidence>,
        next: Option<String>,
    },
}

#[derive(Default)]
struct State {
    failed: bool,
    damaged_preserved: bool,
    grants: BTreeMap<String, StoredGrant>,
    revisions: BTreeMap<String, u64>,
    ended: BTreeMap<String, EndedOffer>,
    enrollments: BTreeMap<String, PendingEnrollment>,
    challenges: BTreeMap<String, PendingChallenge>,
    periods: BTreeMap<String, WorkingLease>,
    read_periods: BTreeMap<String, WorkingLease>,
    operations: BTreeSet<String>,
    pending_reads: BTreeSet<String>,
}

impl State {
    fn end_offer(&mut self, device: &str, reason: EndReason, at: Instant) {
        if let Some(pending) = self.enrollments.remove(device) {
            self.ended.insert(
                device.to_owned(),
                EndedOffer {
                    id: pending.offer.enrollment_id,
                    reason,
                    at,
                },
            );
        }
    }

    fn expire_offer(&mut self, device: &str, now: Instant) -> bool {
        if let Some(offer) = self.enrollments.get(device)
            && now >= offer.deadline
        {
            self.end_offer(device, EndReason::Expired, offer.deadline);
            return true;
        }
        false
    }

    fn lease_mut(&mut self, device: &str, period_id: &str) -> Option<&mut WorkingLease> {
        self.periods
            .get_mut(device)
            .filter(|lease| lease.public.period_id == period_id)
            .or_else(|| {
                self.read_periods
                    .get_mut(device)
                    .filter(|lease| lease.public.period_id == period_id)
            })
    }

    fn remove_periods(&mut self, device: &str) {
        self.periods.remove(device);
        self.read_periods.remove(device);
    }
}

pub(super) struct Authority {
    path: PathBuf,
    receiver_identity: String,
    projects: Result<PhoneProjectStore, PhoneProjectError>,
    sleep_clock: Arc<dyn Fn() -> io::Result<sleep_clock::Sample> + Send + Sync>,
    state: Mutex<State>,
}

impl Authority {
    fn sleep_now(&self) -> Result<sleep_clock::Sample, Refusal> {
        (self.sleep_clock)().map_err(|error| {
            if error.kind() == io::ErrorKind::Unsupported {
                Refusal::Unsupported
            } else {
                Refusal::Unavailable
            }
        })
    }

    pub(super) fn project_roots(&self, after: &str) -> Result<PhoneProjectRootPage, Refusal> {
        self.projects
            .as_ref()
            .map_err(|_| Refusal::Unavailable)?
            .roots_after(after)
            .map_err(|error| project_refusal(&error))
    }

    pub(super) fn projects(&self, after: &str) -> Result<PhoneProjectPage, Refusal> {
        self.projects
            .as_ref()
            .map_err(|_| Refusal::Unavailable)?
            .projects_after(after)
            .map_err(|error| project_refusal(&error))
    }

    pub(super) fn link_project_roots(
        &self,
        project_id: &str,
        roots: &[String],
    ) -> Result<(), Refusal> {
        self.projects
            .as_ref()
            .map_err(|_| Refusal::Unavailable)?
            .link_project_roots(project_id, roots)
            .map_err(|error| project_refusal(&error))
    }

    pub(super) fn project_offer(
        &self,
        path: &str,
        confirm: &str,
    ) -> Result<Vec<crate::phone_projects::ProjectOffer>, Refusal> {
        let state = self.lock()?;
        let mut approved = BTreeSet::new();
        for grant in state.grants.values() {
            if grant.scope_approved
                && grant.require_action_group(50).is_ok()
                && grant.require_action_group(51).is_ok()
            {
                approved.extend(grant.project_roots()?.unwrap_or_default().iter().cloned());
            }
        }
        self.projects
            .as_ref()
            .map_err(|_| Refusal::Unavailable)?
            .project_offer(Path::new(path), &approved, confirm)
            .map_err(|error| project_refusal(&error))
    }

    pub(super) fn register_project(&self, path: &str, roots: &[String]) -> Result<String, Refusal> {
        self.projects
            .as_ref()
            .map_err(|_| Refusal::Unavailable)?
            .register_project(Path::new(path), roots)
            .map_err(|error| project_refusal(&error))
    }

    pub(super) fn register_root(&self, path: &str) -> Result<String, Refusal> {
        self.projects
            .as_ref()
            .map_err(|_| Refusal::Unavailable)?
            .register_root(Path::new(path))
            .map_err(|error| project_refusal(&error))
    }

    pub(super) fn inspect_grant(
        &self,
        pairing: &PairingRegistry,
        device: &str,
    ) -> Result<GrantInspection, Refusal> {
        let state = self.lock()?;
        require_paired(pairing, device)?;
        let grant = state.grants.get(device).ok_or(Refusal::Revoked)?;
        Ok(GrantInspection {
            grant_id: grant.grant_id.clone(),
            grant_revision: grant.grant_revision,
            enrolled_key: grant.enrolled_key.clone(),
            read_key: grant.read_key.clone(),
            receiver_identity: grant.receiver_identity.clone(),
            scope: grant.scope.clone(),
            scope_digest: grant_scope_hash(grant).map_err(|_| Refusal::Unavailable)?,
            scope_approved: grant.scope_approved,
            project_confirmations_valid: grant.legacy_confirmations_valid,
        })
    }

    pub(super) fn approve_legacy_scope(
        &self,
        pairing: &PairingRegistry,
        device: &str,
        mut approval: LegacyScopeApproval,
    ) -> Result<(Scope, bool), Refusal> {
        fixed::<16>(&approval.grant_id).map_err(|_| Refusal::Malformed)?;
        fixed::<32>(&approval.scope_digest).map_err(|_| Refusal::Malformed)?;
        if approval.grant_revision == 0 || approval.grant_revision > MAX_INTEGER {
            return Err(Refusal::Malformed);
        }
        key(&approval.enrolled_key).map_err(|_| Refusal::Malformed)?;
        validate_scope(&approval.scope)?;
        for project in &mut approval.scope.projects {
            let path = fs::canonicalize(&*project).map_err(|_| Refusal::Unavailable)?;
            if !path.is_dir() {
                return Err(Refusal::Malformed);
            }
            path.to_str().ok_or(Refusal::Malformed)?.clone_into(project);
        }
        validate_scope(&approval.scope)?;
        let mut state = self.lock()?;
        require_paired(pairing, device)?;
        let mut grants = state.grants.clone();
        let grant = grants.get_mut(device).ok_or(Refusal::Revoked)?;
        if grant.grant_id != approval.grant_id
            || grant.grant_revision != approval.grant_revision
            || grant.receiver_identity != self.receiver_identity
            || grant.enrolled_key != approval.enrolled_key
            || grant_scope_hash(grant).map_err(|_| Refusal::Unavailable)? != approval.scope_digest
        {
            return Err(Refusal::StaleSubject);
        }
        if grant.scope_approved
            || grant.project_roots_sha256.is_some()
            || !grant.project_root_ids.is_empty()
        {
            return Err(Refusal::Unsupported);
        }
        let preserve_confirmations =
            grant.legacy_confirmations_valid && grant.legacy_confirmations_sha256.is_some();
        grant.scope = approval.scope;
        let seal = grant_scope_hash(grant).map_err(|_| Refusal::Unavailable)?;
        grant.grant_scope_sha256 = Some(seal.clone());
        grant.legacy_scope_approval_sha256 = Some(seal);
        grant.scope_approved = true;
        if preserve_confirmations {
            grant.legacy_confirmations_sha256 =
                Some(legacy_confirmations_hash(grant).map_err(|_| Refusal::Unavailable)?);
        }
        let approved_scope = grant.scope.clone();
        let project_confirmations_valid = grant.legacy_confirmations_valid;
        let revisions = state.revisions.clone();
        self.persist_or_seal(&mut state, &grants, &revisions)?;
        state.grants = grants;
        state.challenges.remove(device);
        state.remove_periods(device);
        Ok((approved_scope, project_confirmations_valid))
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "The desktop must bind recovery to the exact paired grant, reviewed scope and selected project."
    )]
    pub(super) fn confirm_legacy_project(
        &self,
        pairing: &PairingRegistry,
        device: &str,
        grant_id: &str,
        grant_revision: u64,
        scope_digest: &str,
        project_id: &str,
        recover: bool,
    ) -> Result<(), Refusal> {
        fixed::<16>(grant_id).map_err(|_| Refusal::Malformed)?;
        fixed::<16>(project_id).map_err(|_| Refusal::Malformed)?;
        fixed::<32>(scope_digest).map_err(|_| Refusal::Malformed)?;
        let mut state = self.lock()?;
        require_paired(pairing, device)?;
        let mut grants = state.grants.clone();
        let grant = grants.get_mut(device).ok_or(Refusal::Revoked)?;
        grant.require_approved_scope()?;
        let current_digest = grant_scope_hash(grant).map_err(|_| Refusal::Unavailable)?;
        if grant.grant_id != grant_id
            || grant.grant_revision != grant_revision
            || grant.receiver_identity != self.receiver_identity
            || current_digest != scope_digest
        {
            return Err(Refusal::StaleSubject);
        }
        if grant.project_roots()?.is_some() {
            return Err(Refusal::Unsupported);
        }
        if !grant.scope.groups.iter().any(|group| group == "read") {
            return Err(Refusal::OutOfScope);
        }
        if recover && grant.legacy_confirmations_valid {
            return Err(Refusal::Unsupported);
        }
        if !recover && grant.legacy_project_confirmed(project_id)? {
            return Ok(());
        }
        let within_scope = self
            .projects
            .as_ref()
            .map_err(|_| Refusal::Unavailable)?
            .matches_current_parent(project_id, &grant.scope.projects)
            .map_err(|_| Refusal::Unavailable)?;
        if !within_scope {
            return Err(Refusal::OutOfScope);
        }
        if recover {
            grant.confirmed_project_ids.clear();
        }
        if grant.confirmed_project_ids.len() >= 50 {
            return Err(Refusal::Unavailable);
        }
        grant.confirmed_project_ids.push(project_id.to_owned());
        grant.confirmed_project_ids.sort();
        grant.legacy_confirmations_sha256 =
            Some(legacy_confirmations_hash(grant).map_err(|_| Refusal::Unavailable)?);
        grant.legacy_confirmations_valid = true;
        let revisions = state.revisions.clone();
        self.persist_or_seal(&mut state, &grants, &revisions)?;
        state.grants = grants;
        Ok(())
    }

    fn lock(&self) -> Result<MutexGuard<'_, State>, Refusal> {
        let state = self.state.lock().map_err(|_| Refusal::Unavailable)?;
        if state.failed {
            return Err(Refusal::Unavailable);
        }
        Ok(state)
    }

    fn persist_or_seal(
        &self,
        state: &mut State,
        grants: &BTreeMap<String, StoredGrant>,
        revisions: &BTreeMap<String, u64>,
    ) -> Result<(), Refusal> {
        if !state.damaged_preserved
            && state
                .grants
                .values()
                .any(|grant| !grant.legacy_confirmations_valid)
        {
            preserve_damaged(&self.path).map_err(|_| Refusal::Unavailable)?;
            state.damaged_preserved = true;
        }
        if persist(&self.path, grants, revisions).is_err() {
            state.failed = true;
            state.enrollments.clear();
            state.challenges.clear();
            state.periods.clear();
            state.read_periods.clear();
            state.pending_reads.clear();
            return Err(Refusal::Unavailable);
        }
        Ok(())
    }

    pub(super) fn open(path: &Path, receiver_identity: &str) -> Result<Self, Refusal> {
        Self::open_with_clock(path, receiver_identity, Arc::new(sleep_clock::sample))
    }

    pub(super) fn unavailable(path: &Path, receiver_identity: &str) -> Result<Self, Refusal> {
        fixed::<32>(receiver_identity).map_err(|_| Refusal::Malformed)?;
        let parent = path.parent().ok_or(Refusal::Unavailable)?;
        Ok(Self {
            path: path.to_owned(),
            receiver_identity: receiver_identity.to_owned(),
            projects: PhoneProjectStore::open(parent.join("project-identities")),
            sleep_clock: Arc::new(sleep_clock::sample),
            state: Mutex::new(State {
                failed: true,
                ..State::default()
            }),
        })
    }

    fn open_with_clock(
        path: &Path,
        receiver_identity: &str,
        sleep_clock: Arc<dyn Fn() -> io::Result<sleep_clock::Sample> + Send + Sync>,
    ) -> Result<Self, Refusal> {
        fixed::<32>(receiver_identity).map_err(|_| Refusal::Malformed)?;
        let parent = path.parent().ok_or(Refusal::Unavailable)?;
        fs::create_dir_all(parent).map_err(|_| Refusal::Unavailable)?;
        set_private_permissions(parent, true).map_err(|_| Refusal::Unavailable)?;
        let stored = if path.try_exists().map_err(|_| Refusal::Unavailable)? {
            read_stored_state(path)?
        } else {
            StoredState::default()
        };
        Ok(Self {
            path: path.to_owned(),
            receiver_identity: receiver_identity.to_owned(),
            projects: PhoneProjectStore::open(parent.join("project-identities")),
            sleep_clock,
            state: Mutex::new(State {
                grants: stored.grants,
                revisions: stored.revisions,
                ..State::default()
            }),
        })
    }

    pub(super) fn start(
        &self,
        device: &str,
        now: Instant,
        wall_ms: u64,
    ) -> Result<EnrollmentOffer, Refusal> {
        let expires_at_ms = expiry_ms(wall_ms, OFFER_LIFETIME)?;
        let deadline = now
            .checked_add(OFFER_LIFETIME)
            .ok_or(Refusal::Unavailable)?;
        let offer = EnrollmentOffer {
            enrollment_id: random_hex(16)?,
            matching_code: random_code()?,
            expires_at_ms,
        };
        let mut state = self.lock()?;
        state.ended.remove(device);
        state.enrollments.insert(
            device.to_owned(),
            PendingEnrollment {
                offer: offer.clone(),
                deadline,
                failures: 0,
                enrolled_key: None,
                read_key: None,
            },
        );
        Ok(offer)
    }

    pub(super) fn submit(
        &self,
        device: &str,
        enrollment_id: &str,
        code: &str,
        enrolled_key: &str,
        read_key: &str,
        now: Instant,
    ) -> Result<(), Refusal> {
        let started = Instant::now();
        let mut state = self.lock()?;
        if state.expire_offer(device, elapsed_now(now, started)?) {
            return Err(Refusal::Expired);
        }
        let offer = state
            .enrollments
            .get_mut(device)
            .ok_or(Refusal::Unauthenticated)?;
        let malformed = code.len() != 8
            || !code.bytes().all(|byte| byte.is_ascii_digit())
            || enrolled_keys(enrolled_key, read_key).is_err();
        let matches = !malformed
            && offer.offer.enrollment_id == enrollment_id
            && bool::from(offer.offer.matching_code.as_bytes().ct_eq(code.as_bytes()));
        if !matches {
            offer.failures += 1;
            if offer.failures >= 5 {
                state.enrollments.remove(device);
            }
            return Err(if malformed {
                Refusal::Malformed
            } else {
                Refusal::Unauthenticated
            });
        }
        if let Some(first) = &offer.enrolled_key {
            if first == enrolled_key && offer.read_key.as_deref() == Some(read_key) {
                return Ok(());
            }
            // A comparison already in progress must never authorize a different pair.
            state.enrollments.remove(device);
            return Err(Refusal::Unauthenticated);
        }
        offer.enrolled_key = Some(enrolled_key.to_owned());
        offer.read_key = Some(read_key.to_owned());
        Ok(())
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit approval binds both submitted keys and the exact local scope."
    )]
    pub(super) fn approve(
        &self,
        device: &str,
        enrollment_id: &str,
        enrolled_key: &str,
        read_key: &str,
        mut scope: Scope,
        selected_roots: &[String],
        now: Instant,
    ) -> Result<StoredGrant, Refusal> {
        let started = Instant::now();
        validate_scope(&scope)?;
        if (!selected_roots.is_empty() && selected_roots.len() != scope.projects.len())
            || selected_roots.iter().any(|id| fixed::<16>(id).is_err())
            || selected_roots.iter().collect::<BTreeSet<_>>().len() != selected_roots.len()
        {
            return Err(Refusal::Malformed);
        }
        for project in &mut scope.projects {
            let path = fs::canonicalize(&*project).map_err(|_| Refusal::Unavailable)?;
            if !path.is_dir() {
                return Err(Refusal::Malformed);
            }
            path.to_str().ok_or(Refusal::Malformed)?.clone_into(project);
        }
        validate_scope(&scope)?;
        let mut state = self.lock()?;
        if state.expire_offer(device, elapsed_now(now, started)?) {
            return Err(Refusal::Expired);
        }
        let offer = state
            .enrollments
            .get(device)
            .ok_or(Refusal::Unauthenticated)?;
        if offer.offer.enrollment_id != enrollment_id
            || offer.enrolled_key.as_deref() != Some(enrolled_key)
            || offer.read_key.as_deref() != Some(read_key)
        {
            return Err(Refusal::Unauthenticated);
        }
        let revision = state
            .revisions
            .get(device)
            .copied()
            .unwrap_or(0)
            .checked_add(1)
            .ok_or(Refusal::Unavailable)?;
        if revision > MAX_INTEGER {
            return Err(Refusal::Unavailable);
        }
        let projects = self.projects.as_ref().map_err(|_| Refusal::Unavailable)?;
        let project_root_ids = if selected_roots.is_empty() {
            scope
                .projects
                .iter()
                .map(|project| {
                    projects
                        .register_root(Path::new(project))
                        .map_err(|_| Refusal::Unavailable)
                })
                .collect::<Result<Vec<_>, _>>()?
        } else {
            for (id, project) in selected_roots.iter().zip(&scope.projects) {
                let current = projects
                    .check_current_root(id)
                    .map_err(|_| Refusal::Unavailable)?;
                if current != Path::new(project) {
                    return Err(Refusal::OutOfScope);
                }
            }
            selected_roots.to_vec()
        };
        let mut grant = StoredGrant {
            device_id: device.to_owned(),
            enrollment_id: enrollment_id.to_owned(),
            grant_id: random_hex(16)?,
            grant_revision: revision,
            enrolled_key: enrolled_key.to_owned(),
            read_key: read_key.to_owned(),
            receiver_identity: self.receiver_identity.clone(),
            scope,
            project_root_ids,
            project_roots_sha256: None,
            grant_scope_sha256: None,
            legacy_scope_approval_sha256: None,
            confirmed_project_ids: Vec::new(),
            legacy_confirmations_sha256: None,
            project_scope_valid: true,
            legacy_confirmations_valid: true,
            scope_approved: true,
        };
        grant.grant_scope_sha256 =
            Some(grant_scope_hash(&grant).map_err(|_| Refusal::Unavailable)?);
        grant.project_roots_sha256 =
            Some(project_scope_hash(&grant).map_err(|_| Refusal::Unavailable)?);
        let mut grants = state.grants.clone();
        grants.insert(device.to_owned(), grant.clone());
        let mut revisions = state.revisions.clone();
        revisions.insert(device.to_owned(), revision);
        self.persist_or_seal(&mut state, &grants, &revisions)?;
        state.grants = grants;
        state.revisions = revisions;
        state.enrollments.remove(device);
        state.ended.remove(device);
        state.challenges.remove(device);
        state.remove_periods(device);
        Ok(grant)
    }

    pub(super) fn challenge(
        &self,
        device: &str,
        grant_id: &str,
        revision: u64,
        now: Instant,
        wall_ms: u64,
    ) -> Result<IssuedChallenge, Refusal> {
        let mut state = self.lock()?;
        let grant = state.grants.get(device).ok_or(Refusal::Revoked)?;
        grant.require_approved_scope()?;
        if grant.grant_id != grant_id
            || grant.grant_revision != revision
            || grant.receiver_identity != self.receiver_identity
        {
            return Err(Refusal::Revoked);
        }
        let challenge = IssuedChallenge {
            grant_id: grant_id.to_owned(),
            grant_revision: revision,
            receiver_identity: self.receiver_identity.clone(),
            challenge_id: random_hex(16)?,
            challenge: random_hex(32)?,
            expires_at_ms: expiry_ms(wall_ms, OFFER_LIFETIME)?,
        };
        let deadline = now
            .checked_add(OFFER_LIFETIME)
            .ok_or(Refusal::Unavailable)?;
        state.challenges.insert(
            device.to_owned(),
            PendingChallenge {
                challenge: challenge.clone(),
                deadline,
            },
        );
        Ok(challenge)
    }

    pub(super) fn unlock(
        &self,
        device: &str,
        proof: &Proof,
        now: Instant,
        wall_ms: u64,
    ) -> Result<Lease, Refusal> {
        let started = Instant::now();
        let sleep_started = self.sleep_now()?;
        validate_proof_shape(proof).map_err(refusal)?;
        let mut state = self.lock()?;
        let grant = state.grants.get(device).ok_or(Refusal::Revoked)?;
        grant.require_approved_scope()?;
        if grant.grant_id != proof.grant_id
            || grant.grant_revision != proof.grant_revision
            || grant.receiver_identity != self.receiver_identity
            || proof.receiver_identity != self.receiver_identity
        {
            return Err(Refusal::Unauthenticated);
        }
        let pending = state
            .challenges
            .get(device)
            .ok_or(Refusal::Unauthenticated)?;
        if elapsed_now(now, started)? >= pending.deadline {
            state.challenges.remove(device);
            return Err(Refusal::Expired);
        }
        if pending.challenge.challenge_id != proof.challenge_id
            || pending.challenge.challenge != proof.challenge
        {
            return Err(Refusal::Unauthenticated);
        }
        let role = grant.verify_proof(proof)?;
        if role == KeyRole::Read && !grant.scope.groups.iter().any(|group| group == "read") {
            return Err(Refusal::OutOfScope);
        }
        if elapsed_now(now, started)? >= pending.deadline {
            state.challenges.remove(device);
            return Err(Refusal::Expired);
        }
        let public = Lease {
            period_id: random_hex(16)?,
            idle_expires_at_ms: expiry_ms(wall_ms, IDLE_LIFETIME)?,
            absolute_expires_at_ms: expiry_ms(wall_ms, ABSOLUTE_LIFETIME)?,
        };
        let idle_deadline = now.checked_add(IDLE_LIFETIME).ok_or(Refusal::Unavailable)?;
        let absolute_deadline = now
            .checked_add(ABSOLUTE_LIFETIME)
            .ok_or(Refusal::Unavailable)?;
        let mut sleep = sleep_clock::Lease::new(&sleep_started)?;
        sleep.check(&self.sleep_now()?)?;
        state.challenges.remove(device);
        let periods = if role == KeyRole::Read {
            &mut state.read_periods
        } else {
            &mut state.periods
        };
        periods.insert(
            device.to_owned(),
            WorkingLease {
                public: public.clone(),
                proof: proof.clone(),
                idle_deadline,
                absolute_deadline,
                sleep,
                role,
            },
        );
        Ok(public)
    }

    #[expect(
        clippy::too_many_lines,
        reason = "one admission checks the signed frame, period, scope and replay together"
    )]
    pub(super) fn begin_read(
        &self,
        device: &str,
        request: &Request,
        now: Instant,
    ) -> Result<ReadPermit, Refusal> {
        let started = Instant::now();
        let sleep_started = self.sleep_now()?;
        validate_controller_request(request).map_err(refusal)?;
        let mut state = self.lock()?;
        let grant = state.grants.get(device).cloned().ok_or(Refusal::Revoked)?;
        grant.require_approved_scope()?;
        if grant.grant_id != request.grant_id
            || grant.grant_revision != request.grant_revision
            || grant.receiver_identity != self.receiver_identity
        {
            return Err(Refusal::Revoked);
        }
        let lease = state
            .lease_mut(device, &request.period_id)
            .ok_or(Refusal::Unauthenticated)?;
        let checked_now = elapsed_now(now, started)?;
        if checked_now >= lease.idle_deadline || checked_now >= lease.absolute_deadline {
            return Err(Refusal::Expired);
        }
        lease.sleep.check(&self.sleep_now()?)?;
        let frame = Frame {
            v: 1,
            kind: match request.action {
                1 => "read_session",
                3 => "send_prompt",
                4 => "answer_question",
                5 => "queue_cancel",
                6 => "queue_move",
                7 => "queue_replace",
                8 => "queue_continue",
                9 => "stop_turn",
                10 => "stop_and_send",
                11 => "dispatch_replacement",
                12 => "read_settings",
                13 => "set_setting",
                14 => "close_session",
                48 => "list_controllers",
                49 => "list_sessions",
                50 => "list_selection",
                51 => "create_session",
                81 => "voice_history",
                82 => "voice_result",
                83 => "voice_admit",
                84 => "voice_cancel",
                85 => "voice_retry",
                89 => "mark_answer_seen",
                90 => "resolve_notification",
                _ => return Err(Refusal::Unsupported),
            }
            .into(),
            controller_id: request.controller_id.clone(),
            grant: GrantRecord {
                grant_id: grant.grant_id.clone(),
                grant_revision: grant.grant_revision,
                enrolled_key: grant.enrolled_key.clone(),
                read_key: grant.read_key.clone(),
                projects: grant.scope.projects.clone(),
                agents: grant.scope.agents.clone(),
                groups: grant.scope.controller_groups(),
            },
            period: PeriodRecord {
                period_id: lease.public.period_id.clone(),
                challenge_id: lease.proof.challenge_id.clone(),
                idle_expires_at_ms: lease.public.idle_expires_at_ms,
                absolute_expires_at_ms: lease.public.absolute_expires_at_ms,
            },
            proof: lease.proof.clone(),
            request: request.clone(),
            create_project: None,
        };
        let frame = serde_json::to_vec(&frame).map_err(|_| Refusal::Unavailable)?;
        if frame.len() >= MAX_FRAME {
            return Err(Refusal::Malformed);
        }
        verify_phone_control_frame(&frame, &self.receiver_identity).map_err(refusal)?;
        let checked_now = elapsed_now(now, started)?;
        if checked_now >= lease.idle_deadline || checked_now >= lease.absolute_deadline {
            return Err(Refusal::Expired);
        }
        lease.sleep.check(&self.sleep_now()?)?;
        grant.require_action_group(request.action)?;
        if !state.operations.insert(request.operation_id.clone()) {
            return Err(Refusal::Unauthenticated);
        }
        state.pending_reads.insert(request.operation_id.clone());
        let frame_sha256 = Sha256::digest(&frame).into();
        Ok(ReadPermit {
            device: device.to_owned(),
            grant_id: request.grant_id.clone(),
            period_id: request.period_id.clone(),
            operation_id: request.operation_id.clone(),
            interaction: request.interaction == 1,
            interaction_started: now,
            sleep_started,
            frame_sha256,
            operate_sessions: grant
                .scope
                .groups
                .iter()
                .any(|group| group == "operate_sessions"),
            frame,
        })
    }

    #[cfg(test)]
    pub(super) fn finish_read(
        &self,
        permit: &ReadPermit,
        success: bool,
        now: Instant,
        wall_ms: u64,
    ) -> Result<(), Refusal> {
        let started = Instant::now();
        let mut state = self.lock()?;
        self.finish_read_locked(&mut state, permit, success, now, wall_ms, started)
    }

    // The controller has verified the signed read and resolved the project.
    // Recheck the reserved operation before authorizing its one local effect.
    pub(super) fn confirm_answer_seen(
        &self,
        permit: &ReadPermit,
        pairing: &PairingRegistry,
        credential: &str,
        attached: impl FnOnce() -> bool,
    ) -> Result<(), Refusal> {
        let mut state = self.lock()?;
        pairing
            .with_authenticated_device(credential, |device| {
                if device != Some(permit.device.as_str()) {
                    return Err(Refusal::Revoked);
                }
                if !attached() {
                    return Err(Refusal::StaleSubject);
                }
                let now = Instant::now();
                self.check_pending_read_locked(&mut state, permit, now, now)
            })
            .map_err(|_| Refusal::Unavailable)?
    }

    pub(super) fn finish_read_delivery(
        &self,
        permit: &ReadPermit,
        success: bool,
        pairing: &PairingRegistry,
        credential: &str,
        controller_attached: impl FnOnce() -> bool,
    ) -> Result<(), Refusal> {
        let now = Instant::now();
        let wall_ms = crate::time::now_ms();
        let started = Instant::now();
        let mut state = self.lock()?;
        // Forget takes the authority lock before the pairing lock, too.
        let result = pairing.with_authenticated_device(credential, |device| {
            if device != Some(permit.device.as_str()) {
                state.pending_reads.remove(&permit.operation_id);
                return Err(Refusal::Revoked);
            }
            if !controller_attached() {
                state.pending_reads.remove(&permit.operation_id);
                return Err(Refusal::StaleSubject);
            }
            self.finish_read_locked(&mut state, permit, success, now, wall_ms, started)
        });
        if result.is_err() {
            state.pending_reads.remove(&permit.operation_id);
        }
        result.map_err(|_| Refusal::Unavailable)?
    }

    fn finish_read_locked(
        &self,
        state: &mut State,
        permit: &ReadPermit,
        success: bool,
        now: Instant,
        wall_ms: u64,
        started: Instant,
    ) -> Result<(), Refusal> {
        if !state.pending_reads.remove(&permit.operation_id) {
            return Err(Refusal::Unauthenticated);
        }
        let grant = state.grants.get(&permit.device).ok_or(Refusal::Revoked)?;
        grant.require_approved_scope()?;
        if grant.grant_id != permit.grant_id || grant.receiver_identity != self.receiver_identity {
            return Err(Refusal::Revoked);
        }
        let lease = state
            .lease_mut(&permit.device, &permit.period_id)
            .ok_or(Refusal::Revoked)?;
        let checked_now = elapsed_now(now, started)?;
        if checked_now >= lease.idle_deadline || checked_now >= lease.absolute_deadline {
            return Err(Refusal::Expired);
        }
        let sleep_now = self.sleep_now()?;
        lease.sleep.check(&sleep_now)?;
        if !success {
            return Err(Refusal::Unavailable);
        }
        if permit.interaction {
            lease.sleep.renew_idle(&permit.sleep_started, &sleep_now)?;
            let requested = permit
                .interaction_started
                .checked_add(IDLE_LIFETIME)
                .ok_or(Refusal::Unavailable)?;
            lease.idle_deadline = lease
                .idle_deadline
                .max(requested)
                .min(lease.absolute_deadline);
            let elapsed_ms = sleep_now
                .centiseconds
                .checked_sub(permit.sleep_started.centiseconds)
                .and_then(|value| value.checked_add(1))
                .and_then(|value| value.checked_mul(10))
                .ok_or(Refusal::Unavailable)?;
            let expires = expiry_ms(wall_ms.saturating_sub(elapsed_ms), IDLE_LIFETIME)?;
            lease.public.idle_expires_at_ms = lease
                .public
                .idle_expires_at_ms
                .max(expires)
                .min(lease.public.absolute_expires_at_ms);
        }
        Ok(())
    }

    fn check_pending_read_locked(
        &self,
        state: &mut State,
        permit: &ReadPermit,
        now: Instant,
        started: Instant,
    ) -> Result<(), Refusal> {
        if !state.pending_reads.contains(&permit.operation_id) {
            return Err(Refusal::Unauthenticated);
        }
        let grant = state.grants.get(&permit.device).ok_or(Refusal::Revoked)?;
        grant.require_approved_scope()?;
        if grant.grant_id != permit.grant_id || grant.receiver_identity != self.receiver_identity {
            return Err(Refusal::Revoked);
        }
        let lease = state
            .lease_mut(&permit.device, &permit.period_id)
            .ok_or(Refusal::Revoked)?;
        let checked_now = elapsed_now(now, started)?;
        if checked_now >= lease.idle_deadline || checked_now >= lease.absolute_deadline {
            return Err(Refusal::Expired);
        }
        lease.sleep.check(&self.sleep_now()?)
    }

    pub(super) fn read_history(
        &self,
        store: &ActionEvidenceStore,
        device: &str,
        request: &Request,
        now: Instant,
    ) -> Result<History, Refusal> {
        let started = Instant::now();
        let query = validate_history_request_shape(request).map_err(refusal)?;
        let mut state = self.lock()?;
        let grant = state.grants.get(device).cloned().ok_or(Refusal::Revoked)?;
        grant.require_approved_scope()?;
        if grant.grant_id != request.grant_id
            || grant.grant_revision != request.grant_revision
            || grant.receiver_identity != self.receiver_identity
        {
            return Err(Refusal::Revoked);
        }
        let lease = state
            .lease_mut(device, &request.period_id)
            .ok_or(Refusal::Unauthenticated)?;
        let checked_now = elapsed_now(now, started)?;
        if checked_now >= lease.idle_deadline || checked_now >= lease.absolute_deadline {
            return Err(Refusal::Expired);
        }
        lease.sleep.check(&self.sleep_now()?)?;
        let frame = Frame {
            v: 1,
            kind: "read_action_history".into(),
            controller_id: request.controller_id.clone(),
            grant: GrantRecord {
                grant_id: grant.grant_id.clone(),
                grant_revision: grant.grant_revision,
                enrolled_key: grant.enrolled_key.clone(),
                read_key: grant.read_key.clone(),
                projects: grant.scope.projects.clone(),
                agents: grant.scope.agents.clone(),
                groups: grant.scope.controller_groups(),
            },
            period: PeriodRecord {
                period_id: lease.public.period_id.clone(),
                challenge_id: lease.proof.challenge_id.clone(),
                idle_expires_at_ms: lease.public.idle_expires_at_ms,
                absolute_expires_at_ms: lease.public.absolute_expires_at_ms,
            },
            proof: lease.proof.clone(),
            request: request.clone(),
            create_project: None,
        };
        frame.verify(&self.receiver_identity).map_err(refusal)?;
        if !grant.scope.groups.iter().any(|group| group == "read") {
            return Err(Refusal::OutOfScope);
        }
        let scope = grant.scope.clone();
        // Authority precedes evidence; the evidence store never acquires authority.
        if store
            .is_reserved(&request.operation_id)
            .map_err(|_| Refusal::Unavailable)?
            || !state.operations.insert(request.operation_id.clone())
        {
            return Err(Refusal::Unauthenticated);
        }
        let result = match query {
            HistoryQuery::One(operation_id) => {
                let Ok(evidence) = store.lookup(&operation_id) else {
                    if operation_id == request.operation_id
                        || grant.require_action_group(3).is_err()
                    {
                        return Err(Refusal::Unavailable);
                    }
                    // Release authority before entering the native barrier.
                    // Exclusion checks both stores again. confirm_history
                    // rechecks the lease, grant and pairing before delivery.
                    drop(state);
                    let (at_ms, evidence) = store
                        .exclude_unreserved(&operation_id)
                        .map_err(|_| Refusal::Unavailable)?;
                    return Ok(History::Excluded {
                        operation_id,
                        receiver: self.receiver_identity.clone(),
                        at_ms,
                        evidence,
                    });
                };
                grant.check_history_scope(request, &evidence)?;
                History::Record(Box::new(evidence))
            }
            HistoryQuery::Page { after, limit } => {
                let (records, next) = store
                    .page(
                        after.as_deref(),
                        limit,
                        &self.receiver_identity,
                        &scope.projects,
                        &scope.agents,
                    )
                    .map_err(|_| Refusal::Unavailable)?;
                History::Page { records, next }
            }
        };
        let lease = state
            .lease_mut(device, &request.period_id)
            .ok_or(Refusal::Revoked)?;
        let checked_now = elapsed_now(now, started)?;
        if checked_now >= lease.idle_deadline || checked_now >= lease.absolute_deadline {
            return Err(Refusal::Expired);
        }
        lease.sleep.check(&self.sleep_now()?)?;
        Ok(result)
    }

    pub(super) fn disable(&self, device: &str) -> Result<(), Refusal> {
        let mut state = self.lock()?;
        if !state.grants.contains_key(device) {
            return Err(Refusal::Revoked);
        }
        let mut grants = state.grants.clone();
        grants.remove(device);
        let revisions = state.revisions.clone();
        self.persist_or_seal(&mut state, &grants, &revisions)?;
        state.grants = grants;
        state.enrollments.remove(device);
        state.ended.remove(device);
        state.challenges.remove(device);
        state.remove_periods(device);
        Ok(())
    }

    pub(super) fn cancel(
        &self,
        device: &str,
        enrollment_id: &str,
        refuse: bool,
    ) -> Result<(), Refusal> {
        let mut state = self.lock()?;
        if state
            .enrollments
            .get(device)
            .is_none_or(|offer| offer.offer.enrollment_id != enrollment_id)
        {
            return Err(Refusal::Unauthenticated);
        }
        let now = Instant::now();
        if state.expire_offer(device, now) {
            return Err(Refusal::Expired);
        }
        state.end_offer(
            device,
            if refuse {
                EndReason::Refused
            } else {
                EndReason::Cancelled
            },
            now,
        );
        Ok(())
    }

    pub(super) fn enrollment(
        &self,
        device: &str,
        enrollment_id: Option<&str>,
        now: Instant,
    ) -> Result<EnrollmentStatus, Refusal> {
        let started = Instant::now();
        let mut state = self.lock()?;
        let now = elapsed_now(now, started)?;
        state.expire_offer(device, now);
        state
            .ended
            .retain(|_, end| now.saturating_duration_since(end.at) < OFFER_LIFETIME);
        if let Some(end) = state.ended.get(device)
            && enrollment_id == Some(end.id.as_str())
        {
            return Ok(EnrollmentStatus::Ended(end.reason));
        }
        if let Some(offer) = state.enrollments.get(device)
            && enrollment_id.is_none_or(|id| id == offer.offer.enrollment_id)
        {
            return Ok(EnrollmentStatus::Pending {
                offer: offer.offer.clone(),
                enrolled_key: offer.enrolled_key.clone(),
                read_key: offer.read_key.clone(),
            });
        }
        if let Some(grant) = state.grants.get(device)
            && enrollment_id == Some(grant.enrollment_id.as_str())
            && grant.receiver_identity == self.receiver_identity
        {
            return Ok(EnrollmentStatus::Granted(Box::new(grant.clone())));
        }
        Err(Refusal::Unauthenticated)
    }

    pub(super) fn receiver_identity(&self) -> &str {
        &self.receiver_identity
    }

    pub(super) fn forget(&self, pairing: &PairingRegistry, device: &str) -> Result<(), Refusal> {
        let mut state = self.state.lock().map_err(|_| Refusal::Unavailable)?;
        if state.failed {
            // Pairing revocation fences this phone even when grants cannot be trusted or written.
            return pairing.revoke(device).map_err(|_| Refusal::Unavailable);
        }
        let mut persistence = Ok(());
        if state.grants.contains_key(device) {
            let mut grants = state.grants.clone();
            grants.remove(device);
            let revisions = state.revisions.clone();
            persistence = self.persist_or_seal(&mut state, &grants, &revisions);
            if persistence.is_ok() {
                state.grants = grants;
            }
        }
        state.enrollments.remove(device);
        state.ended.remove(device);
        state.challenges.remove(device);
        state.remove_periods(device);
        pairing.revoke(device).map_err(|_| Refusal::Unavailable)?;
        persistence
    }
}

fn elapsed_now(observed: Instant, started: Instant) -> Result<Instant, Refusal> {
    observed
        .checked_add(started.elapsed())
        .ok_or(Refusal::Unavailable)
}

pub(super) fn refusal(error: PhoneControlError) -> Refusal {
    match error {
        PhoneControlError::Unauthenticated => Refusal::Unauthenticated,
        PhoneControlError::OutOfScope => Refusal::OutOfScope,
        PhoneControlError::Malformed => Refusal::Malformed,
        PhoneControlError::Unsupported => Refusal::Unsupported,
        PhoneControlError::Unavailable => Refusal::Unavailable,
    }
}

fn expiry_ms(wall_ms: u64, duration: Duration) -> Result<u64, Refusal> {
    let millis = u64::try_from(duration.as_millis()).map_err(|_| Refusal::Unavailable)?;
    wall_ms
        .checked_add(millis)
        .filter(|value| *value <= MAX_INTEGER)
        .ok_or(Refusal::Unavailable)
}

pub(super) fn random_hex(length: usize) -> Result<String, Refusal> {
    let mut bytes = vec![0; length];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| Refusal::Unavailable)?;
    Ok(lower_hex(&bytes))
}

fn random_code() -> Result<String, Refusal> {
    const RANGE: u32 = 100_000_000;
    loop {
        let mut bytes = [0; 4];
        SystemRandom::new()
            .fill(&mut bytes)
            .map_err(|_| Refusal::Unavailable)?;
        let value = u32::from_be_bytes(bytes);
        if value < u32::MAX - (u32::MAX % RANGE) {
            return Ok(format!("{:08}", value % RANGE));
        }
    }
}

fn require_paired(pairing: &PairingRegistry, device: &str) -> Result<(), Refusal> {
    if pairing
        .status()
        .map_err(|_| Refusal::Unavailable)?
        .devices
        .iter()
        .any(|entry| entry.device_id == device)
    {
        Ok(())
    } else {
        Err(Refusal::Revoked)
    }
}

fn project_refusal(error: &PhoneProjectError) -> Refusal {
    match error {
        PhoneProjectError::Invalid("project is outside approved root") => Refusal::OutOfScope,
        PhoneProjectError::Invalid(
            "invalid root cursor"
            | "invalid project cursor"
            | "invalid approved roots"
            | "directory path must be absolute"
            | "directory path is invalid",
        ) => Refusal::Malformed,
        _ => Refusal::Unavailable,
    }
}

fn grant_scope_hash(grant: &StoredGrant) -> Result<String, serde_json::Error> {
    let bytes = serde_json::to_vec(&(
        &grant.device_id,
        &grant.enrollment_id,
        &grant.grant_id,
        grant.grant_revision,
        &grant.enrolled_key,
        &grant.read_key,
        &grant.receiver_identity,
        &grant.scope,
    ))?;
    Ok(lower_hex(&Sha256::digest(bytes)))
}

fn project_scope_hash(grant: &StoredGrant) -> Result<String, serde_json::Error> {
    let bytes = serde_json::to_vec(&(&grant.device_id, &grant.grant_id, &grant.project_root_ids))?;
    Ok(lower_hex(&Sha256::digest(bytes)))
}

fn legacy_confirmations_hash(grant: &StoredGrant) -> Result<String, serde_json::Error> {
    let bytes = serde_json::to_vec(&(
        &grant.device_id,
        &grant.grant_id,
        grant.grant_revision,
        &grant.grant_scope_sha256,
        &grant.confirmed_project_ids,
    ))?;
    Ok(lower_hex(&Sha256::digest(bytes)))
}

fn legacy_confirmations_valid(grant: &StoredGrant) -> bool {
    let Some(seal) = &grant.legacy_confirmations_sha256 else {
        return grant.confirmed_project_ids.is_empty();
    };
    grant.grant_scope_sha256.is_some()
        && grant.confirmed_project_ids.len() <= 50
        && grant
            .confirmed_project_ids
            .iter()
            .all(|id| fixed::<16>(id).is_ok())
        && grant
            .confirmed_project_ids
            .windows(2)
            .all(|pair| pair[0] < pair[1])
        && legacy_confirmations_hash(grant).is_ok_and(|actual| &actual == seal)
}

fn project_scope_valid(grant: &StoredGrant) -> bool {
    let Some(seal) = &grant.project_roots_sha256 else {
        return grant.project_root_ids.is_empty();
    };
    grant.project_root_ids.len() == grant.scope.projects.len()
        && grant
            .project_root_ids
            .iter()
            .all(|id| fixed::<16>(id).is_ok())
        && grant.project_root_ids.iter().collect::<BTreeSet<_>>().len()
            == grant.project_root_ids.len()
        && project_scope_hash(grant).is_ok_and(|actual| &actual == seal)
}

fn validate_scope(scope: &Scope) -> Result<(), Refusal> {
    validate_stored_scope(scope)?;
    if scope.controller_groups().len() != scope.groups.len() {
        return Err(Refusal::Unsupported);
    }
    Ok(())
}

fn validate_stored_scope(scope: &Scope) -> Result<(), Refusal> {
    for values in [&scope.projects, &scope.agents, &scope.groups] {
        validate_list(values).map_err(|_| Refusal::Malformed)?;
        if values.iter().any(String::is_empty) {
            return Err(Refusal::Malformed);
        }
    }
    if scope
        .projects
        .iter()
        .any(|project| !Path::new(project).is_absolute())
    {
        return Err(Refusal::Malformed);
    }
    if scope.groups.iter().any(|group| {
        !matches!(
            group.as_str(),
            "read" | "operate_sessions" | "control_runs" | "saved_results"
        )
    }) {
        return Err(Refusal::Unsupported);
    }
    Ok(())
}

fn preserve_damaged(path: &Path) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("grant path has no parent"))?;
    let mut bytes = Vec::new();
    File::open(path)?
        .take(MAX_STORED_BYTES + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_STORED_BYTES {
        return Err(io::Error::other("phone-control grant store is too large"));
    }
    let id = uuid::Uuid::new_v4();
    let temporary = parent.join(format!(".grants-damaged-{id}.tmp"));
    let snapshot = parent.join(format!("grants-damaged-{id}.json"));
    let result = (|| {
        let mut options = OpenOptions::new();
        options.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temporary)?;
        set_private_permissions(&temporary, false)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        fs::hard_link(&temporary, snapshot)?;
        fs::remove_file(&temporary)?;
        File::open(parent)?.sync_all()
    })();
    if temporary.exists() {
        // A partial snapshot is never authority; failure leaves the original file untouched.
        let _ = fs::remove_file(temporary);
    }
    result
}

fn persist(
    path: &Path,
    grants: &BTreeMap<String, StoredGrant>,
    revisions: &BTreeMap<String, u64>,
) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("grant path has no parent"))?;
    let bytes = serde_json::to_vec(&StoredState {
        grants: grants.clone(),
        revisions: revisions.clone(),
    })?;
    if u64::try_from(bytes.len()).map_err(io::Error::other)? >= MAX_STORED_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "phone-control grant store is too large",
        ));
    }
    let temporary = parent.join(format!(".phone-control-{}", uuid::Uuid::new_v4()));
    let result = (|| {
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&temporary)?;
        set_private_permissions(&temporary, false)?;
        file.write_all(&bytes)?;
        file.write_all(b"\n")?;
        file.sync_all()?;
        fs::rename(&temporary, path)?;
        File::open(parent)?.sync_all()
    })();
    if temporary.exists() {
        // A failed temporary write is never consulted as authority on restart.
        let _ = fs::remove_file(temporary);
    }
    result
}

#[cfg(test)]
#[path = "authority_tests.rs"]
#[allow(
    clippy::expect_used,
    clippy::panic,
    clippy::unwrap_used,
    reason = "test fixtures and assertions"
)]
mod tests;
