//! Durable, typed Attention state for the operator and paired devices.

use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File, OpenOptions},
    io::{self, BufReader, BufWriter, Write},
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
};

use fs2::FileExt;
use serde::{Deserialize, Serialize};
use thiserror::Error;
use uuid::Uuid;

#[path = "attention_projection.rs"]
mod projection;
pub use projection::{BrokerProjection, ProjectionChange, ProjectionResult};

#[path = "attention_runs.rs"]
mod run_conditions;

#[path = "phone_control/recovery_boot.rs"]
mod kernel;
#[path = "attention_origin.rs"]
mod origin;
pub(crate) use origin::LocalTurn;

#[path = "attention_stopped.rs"]
mod stopped;
pub(crate) use stopped::StopRecord;

#[path = "attention_withdrawal.rs"]
mod withdrawal;
pub use withdrawal::{AttentionWithdrawal, WithdrawalUrgency};

use crate::permissions::set_private_permissions;
use crate::runs::{RunStore, RunStoreError};

const SCHEMA_VERSION: u8 = 1;
const MAX_SESSION_ID_BYTES: usize = 256;
const MAX_STAGE_BYTES: usize = 64;

/// The subject whose condition needs operator attention.
#[derive(Clone, Copy, Debug, Deserialize, Ord, PartialEq, Eq, PartialOrd, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AttentionSubjectKind {
    /// A live ACP conversation.
    Session,
    /// A durable workflow Run.
    Run,
    /// The operator's local supply, independent of Session and Run lifetimes.
    Supply,
}

/// The closed v1 Attention taxonomy.
#[derive(Clone, Copy, Debug, Deserialize, Ord, PartialEq, Eq, PartialOrd, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AttentionKind {
    /// An Agent turn completed and awaits inspection.
    TurnReady,
    /// An explicit ACP permission request awaits the operator.
    PermissionRequired,
    /// A Run is waiting for an operator decision after exhaustion.
    RunParked,
    /// Saved verified work awaits an explicit operator decision beyond its Run lifetime.
    PromotionPending,
    /// A Session ended with an error while work remains to inspect.
    SessionFailed,
    /// A Skill candidate awaits the local admission ceremony.
    SkillApprovalPending,
    /// Trusted posture evidence does not verify Skill supply.
    SkillUnverified,
    /// An Endorsement covering usable admitted supply was withdrawn.
    EndorsementWithdrawn,
}

impl AttentionKind {
    /// Return the fixed, non-Agent-authored display label for this kind.
    #[must_use]
    pub const fn reason(self) -> &'static str {
        match self {
            Self::TurnReady => "Agent turn is ready",
            Self::PermissionRequired => "Permission is required",
            Self::RunParked => "Run is Parked",
            Self::PromotionPending => "Saved result awaits review",
            Self::SessionFailed => "Session failed",
            Self::SkillApprovalPending => "Skill approval is pending",
            Self::SkillUnverified => "Skill supply is unverified",
            Self::EndorsementWithdrawn => "Endorsement was withdrawn",
        }
    }
}

/// Closed, non-text detail carried by Skill-related Attention conditions.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AttentionCode {
    /// A candidate requires the local Skill Admission ceremony.
    AdmissionRequired,
    /// The trusted release is absent or not root-owned.
    RootTrustFailed,
    /// Trusted bytes do not have a valid signature.
    SignatureInvalid,
    /// A signed Skill Generation is not remotely witnessed.
    WitnessMissing,
    /// Provider-native instruction sources are not completely controlled.
    NativeSupplyUncertain,
    /// Runtime bytes do not match their registered measurement.
    RuntimeDrift,
    /// Isolation evidence is absent, contradictory, or failed.
    IsolationFailed,
    /// The authenticated local control broker is unavailable.
    BrokerUnavailable,
    /// Durable audit persistence is unavailable.
    AuditPersistenceUnavailable,
    /// Provider disclosure is absent or incomplete.
    ProviderDisclosureMissing,
    /// Required trusted evidence is absent.
    EvidenceMissing,
    /// Retained proof no longer establishes the current posture dimension.
    EvidenceInvalidated,
    /// Emergency quarantine has withdrawn a Session's authority.
    Quarantined,
    /// A failure has no recognized typed diagnosis.
    UnknownFailure,
}

/// Identity of one retry-safe Attention condition.
#[derive(Clone, Debug, Deserialize, Ord, PartialEq, Eq, PartialOrd, Serialize)]
#[serde(deny_unknown_fields)]
pub struct AttentionKey {
    /// Kind of subject carrying the condition.
    pub subject_kind: AttentionSubjectKind,
    /// Session identifier, canonical Run UUID, or canonical nonzero operator UID for Supply.
    pub subject_id: String,
    /// Typed condition.
    pub kind: AttentionKind,
    /// Stable UUID for the source lifecycle operation.
    pub source_operation_id: String,
}

/// The random controller and Session incarnation to which a card points.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct AttentionPhoneControl {
    /// Receiver-issued controller identity.
    pub controller_id: String,
    /// The controller's identity for this Session incarnation.
    pub subject_id: String,
}

/// Validated operator-authored Attention data before persistence.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct AttentionDraft {
    /// Kind of subject carrying the condition.
    pub subject_kind: AttentionSubjectKind,
    /// Session identifier, canonical Run UUID, or canonical nonzero operator UID for Supply.
    pub subject_id: String,
    /// Optional inert Session display name, bounded to 256 UTF-8 bytes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_name: Option<String>,
    /// Exact live phone-control target, when the controller was attached.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub phone_control: Option<Box<AttentionPhoneControl>>,
    /// Typed condition.
    pub kind: AttentionKind,
    /// Stable UUID for the source lifecycle operation.
    pub source_operation_id: String,
    /// Unix epoch milliseconds when the condition became unresolved.
    pub created_at_ms: u64,
    /// Optional linked Run for a Session condition.
    pub linked_run_id: Option<String>,
    /// Optional bounded workflow stage name.
    pub stage: Option<String>,
    /// Optional closed detail code; required for Skill conditions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<AttentionCode>,
    /// Bounded evidence required only for a supply Endorsement withdrawal.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub withdrawal: Option<AttentionWithdrawal>,
    /// Exact private saved-result identifier; present only for `promotion_pending`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_id: Option<String>,
}

impl AttentionDraft {
    fn key(&self) -> AttentionKey {
        AttentionKey {
            subject_kind: self.subject_kind,
            subject_id: self.subject_id.clone(),
            kind: self.kind,
            source_operation_id: self.source_operation_id.clone(),
        }
    }
}

/// One unresolved, deterministic Attention card.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct AttentionItem {
    /// Kind of subject carrying the condition.
    pub subject_kind: AttentionSubjectKind,
    /// Session identifier, canonical Run UUID, or canonical nonzero operator UID for Supply.
    pub subject_id: String,
    /// Optional inert Session display name, bounded to 256 UTF-8 bytes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_name: Option<String>,
    /// Original phone-control navigation hint; never authority by itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub phone_control: Option<Box<AttentionPhoneControl>>,
    /// Typed condition.
    pub kind: AttentionKind,
    /// Stable UUID for the source lifecycle operation.
    pub source_operation_id: String,
    /// Unix epoch milliseconds when the condition became unresolved.
    pub created_at_ms: u64,
    /// Whether delivery may proceed for this item.
    pub eligible: bool,
    /// The exact source turn has verified exit or previous-boot evidence.
    #[serde(default, skip_serializing_if = "is_false")]
    pub stopped: bool,
    /// Fixed display label derived from `kind`.
    pub reason: String,
    /// Optional linked Run for a Session condition.
    pub linked_run_id: Option<String>,
    /// Optional bounded workflow stage name.
    pub stage: Option<String>,
    /// Optional closed detail code; required for Skill conditions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<AttentionCode>,
    /// Bounded evidence required only for a supply Endorsement withdrawal.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub withdrawal: Option<AttentionWithdrawal>,
    /// Exact private saved-result identifier, never source or verification payloads.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result_id: Option<String>,
}

impl AttentionItem {
    fn key(&self) -> AttentionKey {
        AttentionKey {
            subject_kind: self.subject_kind,
            subject_id: self.subject_id.clone(),
            kind: self.kind,
            source_operation_id: self.source_operation_id.clone(),
        }
    }
}

/// Authenticated snapshot exposed to local and paired-device readers.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct AttentionSnapshot {
    /// Monotonic change generation, including changes after the inbox empties.
    pub generation: u64,
    /// Current unresolved items in deterministic order.
    pub items: Vec<AttentionItem>,
}

/// Concise machine-readable Attention health.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct AttentionSummary {
    /// Monotonic change generation.
    pub generation: u64,
    /// Number of unresolved items.
    pub unresolved_count: usize,
    /// Unresolved count by fixed kind.
    pub kinds: BTreeMap<AttentionKind, usize>,
}

/// Durable Attention-store failure.
#[derive(Debug, Error)]
pub enum AttentionError {
    /// Input or persisted state violates the closed Attention contract.
    #[error("invalid Attention state: {0}")]
    Invalid(String),
    /// Attention filesystem operation failed.
    #[error("Attention storage failed: {0}")]
    Io(#[from] io::Error),
    /// Persisted Attention JSON is malformed.
    #[error("Attention data is malformed: {0}")]
    Json(#[from] serde_json::Error),
    /// Authoritative Run state could not be read or validated.
    #[error("Attention Run reconciliation failed: {0}")]
    Run(#[from] RunStoreError),
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct PersistedAttention {
    schema_version: u8,
    generation: u64,
    items: Vec<AttentionItem>,
    // Session and operation IDs alone identify a dismissed Session turn_ready.
    // No expiry: an offline source can replay the turn after any delay.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    dismissed_turns: BTreeSet<(String, String)>,
    // A delayed handoff must also match the dismissed proof's Agent and project.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    dismissed_proofs: BTreeSet<String>,
    // Only unfinished cleanup needs the identity of the verified file.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    retiring_stops: BTreeMap<String, [u8; 32]>,
    #[serde(default)]
    broker_projection: Option<projection::ProjectionCursor>,
}

impl PersistedAttention {
    fn dismissed(&self, key: &AttentionKey) -> bool {
        key.subject_kind == AttentionSubjectKind::Session
            && key.kind == AttentionKind::TurnReady
            && self
                .dismissed_turns
                .contains(&(key.subject_id.clone(), key.source_operation_id.clone()))
    }
}

/// Filesystem-backed owner of unresolved Attention state.
#[derive(Clone, Debug)]
pub struct AttentionStore {
    root: PathBuf,
    runs: Option<RunStore>,
    local_boot: Option<origin::LocalBoot>,
}

impl AttentionStore {
    /// Open or initialize Attention, optionally reconciling local Run conditions.
    /// Create missing directories privately and restore mode 0700 on the store
    /// directory. A symlink at the store root is refused.
    /// Without Run support, retain Run alerts rather than inferring resolution.
    ///
    /// # Errors
    ///
    /// Returns filesystem or malformed-state errors.
    pub fn new(root: impl AsRef<Path>, runs: Option<RunStore>) -> Result<Self, AttentionError> {
        let store = Self {
            root: root.as_ref().to_path_buf(),
            runs,
            local_boot: origin::LocalBoot::current(),
        };
        // An exiting editor can observe the directory before permission repair.
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&store.root)?;
        store
            .open_root()?
            .set_permissions(fs::Permissions::from_mode(0o700))?;
        store.with_lock(|store| {
            reject_symlink(&store.state_path(), "Attention state")?;
            if store.state_path().exists() {
                store.load()
            } else {
                let state = PersistedAttention {
                    schema_version: SCHEMA_VERSION,
                    generation: 0,
                    items: Vec::new(),
                    dismissed_turns: BTreeSet::new(),
                    dismissed_proofs: BTreeSet::new(),
                    retiring_stops: BTreeMap::new(),
                    broker_projection: None,
                };
                store.persist(&state).map(|()| state)
            }
        })?;
        Ok(store)
    }

    /// Read current conditions, durably clearing resolved local Park alerts.
    ///
    /// Broker conditions and delivery eligibility of retained items are unchanged.
    /// This blocking operation may read Run records and advance the generation.
    ///
    /// # Errors
    ///
    /// Returns filesystem or malformed-state errors.
    pub fn snapshot(&self) -> Result<AttentionSnapshot, AttentionError> {
        self.with_lock(|store| store.load().map(snapshot))
    }

    /// Summarize the current snapshot without exposing storage internals.
    ///
    /// # Errors
    ///
    /// Returns filesystem or malformed-state errors.
    pub fn summary(&self) -> Result<AttentionSummary, AttentionError> {
        let snapshot = self.snapshot()?;
        let mut kinds = BTreeMap::new();
        for item in &snapshot.items {
            *kinds.entry(item.kind).or_insert(0) += 1;
        }
        Ok(AttentionSummary {
            generation: snapshot.generation,
            unresolved_count: snapshot.items.len(),
            kinds,
        })
    }

    /// Add or update one condition; repeating identical data is a no-op.
    /// Local Park replays retain the unresolved condition's original creation time.
    /// Late updates for resolved local Parks or dismissed Session turns are no-ops.
    ///
    /// # Errors
    ///
    /// Rejects unbounded or contradictory fields before changing state.
    pub fn upsert(&self, draft: AttentionDraft) -> Result<AttentionSnapshot, AttentionError> {
        self.upsert_local(draft, None)
    }

    pub(crate) fn upsert_local(
        &self,
        draft: AttentionDraft,
        local: Option<LocalTurn>,
    ) -> Result<AttentionSnapshot, AttentionError> {
        validate_draft(&draft)?;
        if draft.kind == AttentionKind::PromotionPending {
            return Err(AttentionError::Invalid(
                "saved results require an ordered broker projection".into(),
            ));
        }
        self.with_lock(|store| {
            let mut state = store.load()?;
            let key = draft.key();
            if state.dismissed(&key) || store.local_park_resolved(&key)? {
                return Ok(snapshot(state));
            }
            let mut item = AttentionItem {
                subject_kind: draft.subject_kind,
                subject_id: draft.subject_id,
                session_name: draft.session_name,
                phone_control: draft.phone_control,
                kind: draft.kind,
                source_operation_id: draft.source_operation_id,
                created_at_ms: draft.created_at_ms,
                eligible: false,
                stopped: false,
                reason: draft.kind.reason().to_owned(),
                linked_run_id: draft.linked_run_id,
                stage: draft.stage,
                code: draft.code,
                withdrawal: draft.withdrawal,
                result_id: draft.result_id,
            };
            let changed = if let Some(current) =
                state.items.iter_mut().find(|current| current.key() == key)
            {
                item.stopped = current.stopped;
                if run_conditions::is_local_park(&key) {
                    // Another editor may discover this same unresolved Park later.
                    item.created_at_ms = current.created_at_ms;
                }
                if same_content(current, &item) {
                    false
                } else {
                    let eligible = current.eligible;
                    *current = item;
                    current.eligible = eligible;
                    true
                }
            } else {
                if let Some(local) = local {
                    store.record_origin(&key, local)?;
                }
                state.items.push(item);
                true
            };
            if changed {
                advance_generation(&mut state)?;
                sort_items(&mut state.items);
                store.persist(&state)?;
            }
            Ok(snapshot(state))
        })
    }

    /// Set delivery eligibility for one condition.
    /// A delayed timer for a dismissed turn is a no-op.
    ///
    /// # Errors
    ///
    /// Rejects an invalid key and reports missing conditions explicitly.
    pub fn set_eligible(
        &self,
        key: &AttentionKey,
        eligible: bool,
    ) -> Result<AttentionSnapshot, AttentionError> {
        validate_key(key)?;
        self.with_lock(|store| {
            let mut state = store.load()?;
            if state.dismissed(key) {
                return Ok(snapshot(state));
            }
            let item = state
                .items
                .iter_mut()
                .find(|item| item.key() == *key)
                .ok_or_else(|| {
                    AttentionError::Invalid("Attention item was not found".to_owned())
                })?;
            if item.eligible != eligible {
                item.eligible = eligible;
                advance_generation(&mut state)?;
                store.persist(&state)?;
            }
            Ok(snapshot(state))
        })
    }

    /// Clear one condition; repeating a clear is a no-op.
    ///
    /// # Errors
    ///
    /// Rejects an invalid key and reports persistence failures.
    pub fn clear(&self, key: &AttentionKey) -> Result<AttentionSnapshot, AttentionError> {
        validate_key(key)?;
        if key.kind == AttentionKind::PromotionPending {
            return Err(AttentionError::Invalid(
                "saved results resolve only through their broker decision".into(),
            ));
        }
        self.with_lock(|store| {
            let mut state = store.load()?;
            let previous = state.items.len();
            state.items.retain(|item| item.key() != *key);
            if state.items.len() != previous {
                advance_generation(&mut state)?;
                store.persist(&state)?;
            }
            Ok(snapshot(state))
        })
    }

    /// Clear displayed Session turn results only while their snapshot is current.
    ///
    /// The caller is the trusted local controller responsible for displaying
    /// the exact results before requesting this mutation.
    ///
    /// # Errors
    ///
    /// Rejects stale snapshots, missing or duplicate keys, unrelated kinds, and
    /// persistence failures without partially clearing the requested items.
    pub fn clear_seen(
        &self,
        expected_generation: u64,
        keys: &[AttentionKey],
    ) -> Result<AttentionSnapshot, AttentionError> {
        self.clear_turns(expected_generation, keys, false, None, None)
    }

    /// Permanently dismiss exact Session turns only while their stop records remain valid.
    ///
    /// # Errors
    ///
    /// Refuses stale snapshots, unknown or changed stops, unrelated kinds, and
    /// persistence failures without partially clearing the requested items.
    pub fn clear_stopped(
        &self,
        expected_generation: u64,
        keys: &[AttentionKey],
    ) -> Result<AttentionSnapshot, AttentionError> {
        self.clear_turns(expected_generation, keys, true, None, None)
    }

    pub(crate) fn stopped_records(&self, current: &AttentionSnapshot) -> Option<Vec<StopRecord>> {
        // Never shrink a bulk selection if proof disappears during scope lookup.
        current
            .items
            .iter()
            .filter(|item| item.stopped)
            .map(|item| self.stop_record(&item.key()))
            .collect()
    }

    pub(crate) fn clear_scoped_stopped(
        &self,
        expected_generation: u64,
        records: &[StopRecord],
    ) -> Result<AttentionSnapshot, AttentionError> {
        let keys: Vec<_> = records.iter().map(|record| record.key.clone()).collect();
        self.clear_turns(expected_generation, &keys, true, Some(records), None)
    }

    pub(crate) fn clear_checked_seen(
        &self,
        expected_generation: u64,
        keys: &[AttentionKey],
        evidence_unchanged: &dyn Fn() -> bool,
    ) -> Result<AttentionSnapshot, AttentionError> {
        self.clear_turns(
            expected_generation,
            keys,
            false,
            None,
            Some(evidence_unchanged),
        )
    }

    fn clear_turns(
        &self,
        expected_generation: u64,
        keys: &[AttentionKey],
        require_stopped: bool,
        expected_records: Option<&[StopRecord]>,
        evidence_unchanged: Option<&dyn Fn() -> bool>,
    ) -> Result<AttentionSnapshot, AttentionError> {
        if require_stopped && keys.is_empty() {
            return Err(AttentionError::Invalid(
                "select at least one stopped turn".into(),
            ));
        }
        if !require_stopped && !(1..=50).contains(&keys.len()) {
            return Err(AttentionError::Invalid(
                "select between 1 and 50 turn_ready items".into(),
            ));
        }
        let mut selected = BTreeSet::new();
        for key in keys {
            validate_key(key)?;
            if key.subject_kind != AttentionSubjectKind::Session
                || key.kind != AttentionKind::TurnReady
            {
                return Err(AttentionError::Invalid(
                    "only Session turn_ready items can be cleared as seen".into(),
                ));
            }
            if !selected.insert(key.clone()) {
                return Err(AttentionError::Invalid("duplicate turn_ready item".into()));
            }
        }
        self.with_lock(|store| {
            let mut state = store.load()?;
            if state.generation != expected_generation {
                return Err(AttentionError::Invalid(
                    "Attention changed; refresh the displayed results".into(),
                ));
            }
            let current: BTreeMap<_, _> = state
                .items
                .iter()
                .map(|item| (item.key(), item.stopped))
                .collect();
            for key in &selected {
                let Some(stopped) = current.get(key) else {
                    return Err(AttentionError::Invalid(
                        "displayed turn_ready item is unavailable".into(),
                    ));
                };
                if require_stopped {
                    let Some((record, identity)) = store.verified_stop(key).filter(|_| *stopped)
                    else {
                        return Err(AttentionError::Invalid(
                            "Session stop has not been verified".into(),
                        ));
                    };
                    state.dismissed_proofs.insert(record.digest());
                    if let Some(identity) = identity {
                        state
                            .retiring_stops
                            .insert(key.source_operation_id.clone(), identity);
                    }
                }
            }
            if expected_records.is_some_and(|records| {
                records
                    .iter()
                    .any(|record| store.stop_record(&record.key).as_ref() != Some(record))
            }) {
                return Err(AttentionError::Invalid(
                    "Session stop record changed".into(),
                ));
            }
            if evidence_unchanged.is_some_and(|check| !check()) {
                return Err(AttentionError::Invalid(
                    "recorded Session evidence changed".into(),
                ));
            }
            state.items.retain(|item| !selected.contains(&item.key()));
            if require_stopped {
                state.dismissed_turns.extend(
                    selected
                        .into_iter()
                        .map(|key| (key.subject_id, key.source_operation_id)),
                );
            }
            advance_generation(&mut state)?;
            store.write_state(&state, require_stopped)?;
            if require_stopped {
                store.retire_stops(&mut state);
            }
            Ok(snapshot(state))
        })
    }

    /// Clear one condition kind for a Session; repeating a clear is a no-op.
    ///
    /// # Errors
    ///
    /// Rejects an invalid Session identifier and reports persistence failures.
    pub fn clear_session_kind(
        &self,
        session_id: &str,
        kind: AttentionKind,
    ) -> Result<AttentionSnapshot, AttentionError> {
        validate_subject_id(session_id)?;
        self.with_lock(|store| {
            let mut state = store.load()?;
            let previous = state.items.len();
            state.items.retain(|item| {
                item.subject_kind != AttentionSubjectKind::Session
                    || item.subject_id != session_id
                    || item.kind != kind
            });
            if state.items.len() != previous {
                advance_generation(&mut state)?;
                store.persist(&state)?;
            }
            Ok(snapshot(state))
        })
    }

    /// Clear every condition belonging to one Session; repeating a clear is a no-op.
    ///
    /// # Errors
    ///
    /// Rejects an invalid Session identifier and reports persistence failures.
    pub fn clear_session(&self, session_id: &str) -> Result<AttentionSnapshot, AttentionError> {
        validate_subject_id(session_id)?;
        self.with_lock(|store| {
            let mut state = store.load()?;
            let previous = state.items.len();
            state.items.retain(|item| {
                item.subject_kind != AttentionSubjectKind::Session || item.subject_id != session_id
            });
            if state.items.len() != previous {
                advance_generation(&mut state)?;
                store.persist(&state)?;
            }
            Ok(snapshot(state))
        })
    }

    fn state_path(&self) -> PathBuf {
        self.root.join("attention.json")
    }

    fn lock_path(&self) -> PathBuf {
        self.root.join("attention.lock")
    }

    fn with_lock<T>(
        &self,
        operation: impl FnOnce(&Self) -> Result<T, AttentionError>,
    ) -> Result<T, AttentionError> {
        reject_symlink(&self.lock_path(), "Attention lock")?;
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(self.lock_path())?;
        set_private_permissions(&self.lock_path(), false)?;
        lock.lock_exclusive()?;
        let result = operation(self);
        FileExt::unlock(&lock)?;
        result
    }

    fn load(&self) -> Result<PersistedAttention, AttentionError> {
        let mut state: PersistedAttention =
            serde_json::from_reader(BufReader::new(File::open(self.state_path())?))?;
        validate_state(&state)?;
        self.reconcile_local_parks(&mut state)?;
        self.reconcile_stopped(&mut state)?;
        Ok(state)
    }

    fn persist(&self, state: &PersistedAttention) -> Result<(), AttentionError> {
        self.write_state(state, false)
    }

    fn write_state(
        &self,
        state: &PersistedAttention,
        dismissal: bool,
    ) -> Result<(), AttentionError> {
        use rustix::fs::{CWD, RenameFlags, renameat_with};

        // Acquire the directory sync handle before publishing any change.
        let directory = File::open(&self.root)?;
        let temporary = self.root.join(format!(".attention-{}.tmp", Uuid::new_v4()));
        let path = self.state_path();
        let file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&temporary)?;
        let result = (|| {
            set_private_permissions(&temporary, false)?;
            let mut writer = BufWriter::new(file);
            serde_json::to_writer_pretty(&mut writer, state)?;
            writer.write_all(b"\n")?;
            writer.flush()?;
            writer.get_ref().sync_all()?;
            if dismissal {
                // Keep the old image until the dismissal is durable. All readers
                // take attention.lock, so none can observe a rolled-back clear.
                renameat_with(CWD, &temporary, CWD, &path, RenameFlags::EXCHANGE)
                    .map_err(io::Error::from)?;
            } else {
                fs::rename(&temporary, &path)?;
            }
            Ok::<_, AttentionError>(())
        })();
        if result.is_ok()
            && let Err(error) = directory.sync_all()
        {
            if dismissal {
                // Leave the prior image at the temporary name if restoration itself fails.
                fs::rename(&temporary, &path)?;
                directory.sync_all()?;
            }
            return Err(error.into());
        }
        if dismissal || result.is_err() {
            // Unpublished or superseded private images are never loaded.
            let _ = fs::remove_file(temporary);
        }
        result
    }
}

fn snapshot(state: PersistedAttention) -> AttentionSnapshot {
    AttentionSnapshot {
        generation: state.generation,
        items: state.items,
    }
}

fn validate_state(state: &PersistedAttention) -> Result<(), AttentionError> {
    if let Some(cursor) = &state.broker_projection {
        cursor.validate()?;
    }
    if state.schema_version != SCHEMA_VERSION {
        return Err(AttentionError::Invalid(
            "Attention schema version is unsupported".to_owned(),
        ));
    }
    if state.dismissed_proofs.len() > state.dismissed_turns.len()
        || state.dismissed_proofs.iter().any(|digest| {
            digest.len() != 64
                || !digest
                    .bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        })
    {
        return Err(AttentionError::Invalid(
            "invalid dismissed proof digest".into(),
        ));
    }
    for operation in state.retiring_stops.keys() {
        validate_uuid(operation, "source_operation_id")?;
        if !state.dismissed_turns.iter().any(|(_, id)| id == operation) {
            return Err(AttentionError::Invalid("missing stop dismissal".into()));
        }
    }
    for (session, operation) in &state.dismissed_turns {
        validate_subject_id(session)?;
        validate_uuid(operation, "source_operation_id")?;
    }
    for item in &state.items {
        validate_item(item)?;
        if state.dismissed(&item.key()) {
            return Err(AttentionError::Invalid(
                "dismissed turn is still unresolved".into(),
            ));
        }
    }
    let mut sorted = state.items.clone();
    sort_items(&mut sorted);
    if sorted
        .windows(2)
        .any(|items| items[0].key() == items[1].key())
    {
        return Err(AttentionError::Invalid(
            "Attention state contains duplicate keys".to_owned(),
        ));
    }
    if sorted != state.items {
        return Err(AttentionError::Invalid(
            "Attention items are not deterministically ordered".to_owned(),
        ));
    }
    Ok(())
}

fn reject_symlink(path: &Path, label: &str) -> Result<(), AttentionError> {
    if fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_symlink()) {
        return Err(AttentionError::Invalid(format!("{label} is a symlink")));
    }
    Ok(())
}

fn validate_draft(draft: &AttentionDraft) -> Result<(), AttentionError> {
    validate_key(&draft.key())?;
    validate_session_name(draft.subject_kind, draft.session_name.as_deref())?;
    validate_phone_control(draft.subject_kind, draft.phone_control.as_deref())?;
    if draft.created_at_ms == 0 {
        return Err(AttentionError::Invalid(
            "created_at_ms must be positive".to_owned(),
        ));
    }
    validate_context(
        draft.subject_kind,
        draft.linked_run_id.as_deref(),
        draft.stage.as_deref(),
    )?;
    validate_code(draft.kind, draft.code, draft.stage.as_deref())?;
    withdrawal::validate(draft.kind, draft.withdrawal.as_ref())?;
    validate_result(
        draft.kind,
        draft.subject_kind,
        draft.result_id.as_deref(),
        draft.stage.as_deref(),
        draft.linked_run_id.as_deref(),
    )
}

fn validate_item(item: &AttentionItem) -> Result<(), AttentionError> {
    validate_key(&item.key())?;
    validate_session_name(item.subject_kind, item.session_name.as_deref())?;
    validate_phone_control(item.subject_kind, item.phone_control.as_deref())?;
    if item.stopped
        && (item.subject_kind != AttentionSubjectKind::Session
            || item.kind != AttentionKind::TurnReady)
    {
        return Err(AttentionError::Invalid(
            "stopped requires a Session turn_ready".into(),
        ));
    }
    if item.created_at_ms == 0 {
        return Err(AttentionError::Invalid(
            "created_at_ms must be positive".to_owned(),
        ));
    }
    if item.reason != item.kind.reason() {
        return Err(AttentionError::Invalid(
            "Attention reason does not match kind".to_owned(),
        ));
    }
    validate_context(
        item.subject_kind,
        item.linked_run_id.as_deref(),
        item.stage.as_deref(),
    )?;
    validate_code(item.kind, item.code, item.stage.as_deref())?;
    withdrawal::validate(item.kind, item.withdrawal.as_ref())?;
    validate_result(
        item.kind,
        item.subject_kind,
        item.result_id.as_deref(),
        item.stage.as_deref(),
        item.linked_run_id.as_deref(),
    )
}

#[expect(
    clippy::trivially_copy_pass_by_ref,
    reason = "Serde passes a field by reference"
)]
fn is_false(value: &bool) -> bool {
    !value
}

fn validate_phone_control(
    kind: AttentionSubjectKind,
    target: Option<&AttentionPhoneControl>,
) -> Result<(), AttentionError> {
    if let Some(target) = target {
        let valid = |id: &str| {
            id.len() == 32
                && id
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        };
        if kind != AttentionSubjectKind::Session
            || !valid(&target.controller_id)
            || !valid(&target.subject_id)
        {
            return Err(AttentionError::Invalid(
                "invalid phone-control target".into(),
            ));
        }
    }
    Ok(())
}

fn validate_result(
    kind: AttentionKind,
    subject: AttentionSubjectKind,
    result: Option<&str>,
    stage: Option<&str>,
    linked_run: Option<&str>,
) -> Result<(), AttentionError> {
    let valid = if kind == AttentionKind::PromotionPending {
        subject == AttentionSubjectKind::Run
            && stage.is_none()
            && linked_run.is_none()
            && result.is_some_and(|id| {
                !id.is_empty()
                    && id.len() <= 128
                    && id
                        .bytes()
                        .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
            })
    } else {
        result.is_none()
    };
    if !valid {
        return Err(AttentionError::Invalid(
            "saved-result metadata does not match condition".into(),
        ));
    }
    Ok(())
}

fn validate_session_name(
    subject_kind: AttentionSubjectKind,
    name: Option<&str>,
) -> Result<(), AttentionError> {
    let Some(name) = name else { return Ok(()) };
    if subject_kind != AttentionSubjectKind::Session
        || name.trim().is_empty()
        || name.len() > 256
        || name
            .chars()
            .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
    {
        return Err(AttentionError::Invalid(
            "session_name must be bounded single-line text on a Session".to_owned(),
        ));
    }
    Ok(())
}

fn validate_code(
    kind: AttentionKind,
    code: Option<AttentionCode>,
    stage: Option<&str>,
) -> Result<(), AttentionError> {
    let valid = match kind {
        AttentionKind::SkillApprovalPending => code == Some(AttentionCode::AdmissionRequired),
        AttentionKind::SkillUnverified => {
            code.is_some_and(|value| value != AttentionCode::AdmissionRequired)
        }
        _ => code.is_none(),
    };
    if !valid {
        return Err(AttentionError::Invalid(
            "Attention code does not match kind".to_owned(),
        ));
    }
    if matches!(
        kind,
        AttentionKind::SkillApprovalPending | AttentionKind::SkillUnverified
    ) && stage.is_some()
    {
        return Err(AttentionError::Invalid(
            "Skill Attention conditions cannot carry stage text".to_owned(),
        ));
    }
    Ok(())
}

fn validate_key(key: &AttentionKey) -> Result<(), AttentionError> {
    validate_subject_id(&key.subject_id)?;
    if key.kind == AttentionKind::PromotionPending && key.subject_kind != AttentionSubjectKind::Run
    {
        return Err(AttentionError::Invalid(
            "saved-result conditions require a Run subject".into(),
        ));
    }
    if key.subject_kind == AttentionSubjectKind::Run {
        validate_uuid(&key.subject_id, "Run subject_id")?;
    }
    if key.subject_kind == AttentionSubjectKind::Supply {
        if !key
            .subject_id
            .parse::<u32>()
            .is_ok_and(|uid| uid != 0 && uid.to_string() == key.subject_id)
        {
            return Err(AttentionError::Invalid(
                "Supply subject_id must be a canonical nonzero operator UID".into(),
            ));
        }
        if !matches!(
            key.kind,
            AttentionKind::SkillApprovalPending | AttentionKind::EndorsementWithdrawn
        ) {
            return Err(AttentionError::Invalid(
                "Supply condition kind must be skill_approval_pending or endorsement_withdrawn"
                    .into(),
            ));
        }
    }
    if key.kind == AttentionKind::EndorsementWithdrawn
        && key.subject_kind != AttentionSubjectKind::Supply
    {
        return Err(AttentionError::Invalid(
            "Endorsement withdrawal requires a Supply subject".into(),
        ));
    }
    validate_uuid(&key.source_operation_id, "source_operation_id")
}

fn validate_context(
    subject_kind: AttentionSubjectKind,
    linked_run: Option<&str>,
    stage: Option<&str>,
) -> Result<(), AttentionError> {
    if subject_kind == AttentionSubjectKind::Supply && (linked_run.is_some() || stage.is_some()) {
        return Err(AttentionError::Invalid(
            "Supply conditions cannot carry Run or stage context".into(),
        ));
    }
    validate_linked_run(linked_run)?;
    validate_stage(stage)
}

fn validate_subject_id(subject_id: &str) -> Result<(), AttentionError> {
    if subject_id.is_empty()
        || subject_id.len() > MAX_SESSION_ID_BYTES
        || subject_id
            .chars()
            .any(|character| character.is_control() || character.is_whitespace())
    {
        return Err(AttentionError::Invalid(
            "subject_id is empty, too long, or contains whitespace".to_owned(),
        ));
    }
    Ok(())
}

fn validate_linked_run(value: Option<&str>) -> Result<(), AttentionError> {
    if let Some(value) = value {
        validate_uuid(value, "linked_run_id")?;
    }
    Ok(())
}

fn validate_stage(value: Option<&str>) -> Result<(), AttentionError> {
    let Some(value) = value else { return Ok(()) };
    if value.is_empty()
        || value.len() > MAX_STAGE_BYTES
        || value
            .bytes()
            .any(|byte| !(byte.is_ascii_alphanumeric() || b"._/-".contains(&byte)))
    {
        return Err(AttentionError::Invalid(
            "stage is empty, too long, or contains unsupported characters".to_owned(),
        ));
    }
    Ok(())
}

fn validate_uuid(value: &str, field: &str) -> Result<(), AttentionError> {
    let parsed = Uuid::parse_str(value)
        .map_err(|_| AttentionError::Invalid(format!("{field} must be a UUID")))?;
    if parsed.to_string() != value {
        return Err(AttentionError::Invalid(format!(
            "{field} must use canonical UUID text"
        )));
    }
    Ok(())
}

fn sort_items(items: &mut [AttentionItem]) {
    items.sort_by(|left, right| {
        left.created_at_ms
            .cmp(&right.created_at_ms)
            .then_with(|| left.subject_kind.cmp(&right.subject_kind))
            .then_with(|| left.subject_id.cmp(&right.subject_id))
            .then_with(|| left.kind.cmp(&right.kind))
            .then_with(|| left.source_operation_id.cmp(&right.source_operation_id))
    });
}

fn same_content(left: &AttentionItem, right: &AttentionItem) -> bool {
    left.subject_kind == right.subject_kind
        && left.subject_id == right.subject_id
        && left.session_name == right.session_name
        && left.phone_control == right.phone_control
        && left.kind == right.kind
        && left.source_operation_id == right.source_operation_id
        && left.created_at_ms == right.created_at_ms
        && left.reason == right.reason
        && left.linked_run_id == right.linked_run_id
        && left.stage == right.stage
        && left.code == right.code
        && left.withdrawal == right.withdrawal
        && left.result_id == right.result_id
}

fn advance_generation(state: &mut PersistedAttention) -> Result<(), AttentionError> {
    state.generation = state
        .generation
        .checked_add(1)
        .ok_or_else(|| AttentionError::Invalid("Attention generation overflowed".to_owned()))?;
    Ok(())
}
