//! Payload-free, durable evidence for phone actions.

#[cfg(all(test, target_os = "linux"))]
#[path = "evidence_lock_tests.rs"]
mod lock_tests;

#[cfg(test)]
#[path = "evidence_cleanup_tests.rs"]
mod cleanup_tests;

#[path = "evidence_init.rs"]
pub(crate) mod first_init;

use std::{
    collections::BTreeMap,
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Component, Path, PathBuf},
    sync::Mutex,
    time::Duration,
};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use thiserror::Error;

use super::{
    MAX_INTEGER,
    barrier::{Barrier, BarrierBinding},
    fixed, owner_journal, personal_startup, valid_string,
};
use crate::{
    hex::lower_hex,
    permissions::set_private_permissions,
    phone_lock::{FileIdentity, PHONE_LOCKS, PhoneLock},
};

// ponytail: one bounded snapshot; partition records if 16 MiB becomes limiting.
// Exhaustion refuses new writes; it never evicts unresolved or finished records.
const MAX_STORE_BYTES: u64 = 16 * 1024 * 1024;
const LOCK_TIMEOUT: Duration = Duration::from_secs(2);

/// Signed action identity and the native owner's locally established scope.
///
/// Callers must obtain `project` and `agent` from the exact native owner, never
/// from a phone claim, and validate the request and current authority first.
/// All identifiers and hashes use the phone-control wire's lowercase hex form.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ActionIdentity {
    /// Original, unique action identifier.
    pub operation_id: String,
    /// Receiver-key identity.
    pub receiver_identity: String,
    /// Exact controller incarnation.
    pub controller_id: String,
    /// Exact subject incarnation.
    pub subject_id: String,
    /// Versioned action number; reads 1 and 2 cannot be reserved here.
    pub action: u8,
    /// Digest of the exact request payload, not the payload itself.
    pub payload_hash: String,
    /// Grant used by the original action.
    pub grant_id: String,
    /// Original grant revision.
    pub grant_revision: u64,
    /// Original working-period identifier.
    pub period_id: String,
    /// Original expected native-owner revision.
    pub expected_revision: u64,
    /// Canonical absolute project path established by the owner.
    pub project: String,
    /// Configured Agent name established by the owner.
    pub agent: String,
    /// Computer timestamp when this identity was first reserved.
    pub recorded_at_ms: u64,
}

/// Payload-free linkage between a replacement dispatch and its original Stop.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ReplacementLink {
    /// Exact turn reviewed for cancellation.
    pub target_turn_id: String,
    /// Frozen replacement entry named by the dispatch action.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub entry_id: Option<String>,
    /// Original Stop-and-send operation named by the dispatch action.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub original_operation_id: Option<String>,
}

/// The owner's last proven outcome or an explicit archive-only removal marker.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum ActionOutcome {
    /// The Agent ended the dispatched prompt with cancellation or an error. Past effects are unknown.
    Interrupted {
        /// Digest of the terminal native observation.
        evidence: String,
    },
    /// Delivery or admission is not proven.
    Unknown,
    /// The owner reports acceptance, with an opaque evidence digest.
    Accepted {
        /// Digest identifying the owner's evidence.
        evidence: String,
    },
    /// The native owner durably admitted the instruction to its Session queue.
    Queued {
        /// Digest identifying the owner's queue admission evidence.
        evidence: String,
    },
    /// The native transport accepted the prompt; peer receipt is not proven.
    Dispatched {
        /// Digest identifying the owner's dispatch evidence.
        evidence: String,
    },
    /// The native Session reported a terminal outcome for the action.
    Completed {
        /// Digest identifying the owner's completion evidence.
        evidence: String,
    },
    /// An admitted queued Send was removed before any dispatch.
    Removed {
        /// Digest identifying the owner's durable queue removal.
        evidence: String,
    },
    /// The owner reports rejection, with an opaque evidence digest.
    Rejected {
        /// Digest identifying the owner's evidence.
        evidence: String,
    },
    /// The owner proved no effect and durably fenced the original attempt.
    FencedNoEffect {
        /// Digest identifying that owner's proof and durable fence.
        evidence: String,
    },
    /// Archive details were removed after a supported terminal outcome.
    DetailsRemoved,
}

/// A retained action identity and owner report or archive-only removal marker.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ActionEvidence {
    /// Immutable request bindings and locally established scope.
    pub identity: ActionIdentity,
    /// Reviewed replacement identities, never the replacement text.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replacement: Option<ReplacementLink>,
    /// The last proven outcome, never inferred from a missing response.
    pub outcome: ActionOutcome,
    /// Proven admission, dispatch, and completion evidence in owner order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub phases: Vec<ActionOutcome>,
    /// Computer timestamp of the retained report, or of the reservation.
    pub updated_at_ms: u64,
}

#[derive(Clone, Copy)]
enum Reservation<'a> {
    Archive,
    Prompt {
        independent: &'a [String],
        replacement: Option<&'a ReplacementLink>,
    },
    Begin,
    Fence {
        evidence: &'a str,
        at_ms: u64,
    },
}

/// Whether a request acquired a new durable reservation.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ActionReservation {
    /// The identity and replay guard are durable; a caller may continue admission.
    New,
    /// This identity was already reserved and must not be forwarded again.
    Existing,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum DetailRemoval {
    Removed,
    NotCompleted,
    Unsupported,
}

/// A closed evidence-store refusal.
#[derive(Clone, Copy, Debug, Eq, Error, PartialEq)]
pub enum ActionEvidenceError {
    /// A field or owner report is malformed.
    #[error("malformed action evidence")]
    Malformed,
    /// An existing identity or outcome conflicts with the submitted one.
    #[error("conflicting action evidence")]
    Conflict,
    /// An uncertain action for this exact Session must be reconciled first.
    #[error("an action for this Session is unresolved")]
    Unresolved,
    /// Evidence is absent, damaged, locked, or cannot be durably stored.
    #[error("action evidence unavailable")]
    Unavailable,
}

/// The distinct owner journal and capture-side evidence archive.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ActionEvidenceKind {
    /// Native-owner reservations and proven outcomes.
    Owner,
    /// Capture-side archival evidence, never native-owner proof.
    Archive,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Snapshot {
    v: u8,
    actions: BTreeMap<String, ActionEvidence>,
    // No action identity exists if a request never reached reservation.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    excluded: BTreeMap<String, u64>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Seal {
    v: u8,
    bytes: u64,
    sha256: String,
}

#[derive(Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
struct ReceiverGuard {
    v: u8,
    kind: ActionEvidenceKind,
    receiver_identity: String,
    generation: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    barrier: Option<BarrierBinding>,
    bytes: u64,
    sha256: String,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_pending"
    )]
    pending: Option<PendingUpdate>,
}

#[derive(Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
struct PendingUpdate {
    bytes: u64,
    sha256: String,
}

fn deserialize_pending<'de, D>(deserializer: D) -> Result<Option<PendingUpdate>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    PendingUpdate::deserialize(deserializer).map(Some)
}

struct GuardBinding {
    path: PathBuf,
    receiver: String,
    generation: String,
    barrier: Option<BarrierBinding>,
    kind: ActionEvidenceKind,
}

struct StoreLock(PhoneLock);

/// Exclusive, synchronous filesystem owner of durable action evidence.
///
/// Run its methods off asynchronous executor threads. Keep one instance for
/// the service lifetime; its advisory lock is explicitly released on drop.
pub struct ActionEvidenceStore {
    directory: PathBuf,
    lock: StoreLock,
    failed: Mutex<bool>,
    delivering: Mutex<std::collections::BTreeSet<String>>,
    guard: Option<GuardBinding>,
    guard_lock: Option<StoreLock>,
}

// Enrol before publishing the reservation. The archive is exclusively held
// for the receiver lifetime, so a restart cannot inherit a live delivery.
pub(super) struct Delivery<'a> {
    store: &'a ActionEvidenceStore,
    operation: &'a str,
}

impl Drop for Delivery<'_> {
    fn drop(&mut self) {
        self.store
            .delivering
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(self.operation);
    }
}

impl ActionEvidenceStore {
    pub(super) fn delivering<'a>(
        &'a self,
        operation: &'a str,
    ) -> Result<Delivery<'a>, ActionEvidenceError> {
        if !self
            .delivering
            .lock()
            .map_err(|_| ActionEvidenceError::Unavailable)?
            .insert(operation.to_owned())
        {
            return Err(ActionEvidenceError::Conflict);
        }
        Ok(Delivery {
            store: self,
            operation,
        })
    }

    // A signed lookup of a never-reserved ID can only return no effect
    // after excluding both a delayed HTTP request and native admission.
    pub(super) fn exclude_unreserved(
        &self,
        id: &str,
    ) -> Result<(u64, String), ActionEvidenceError> {
        fixed::<16>(id).map_err(|_| ActionEvidenceError::Malformed)?;
        if self
            .delivering
            .lock()
            .map_err(|_| ActionEvidenceError::Unavailable)?
            .contains(id)
        {
            return Err(ActionEvidenceError::Unresolved);
        }
        let path = self
            .owner_journal_path()
            .ok_or(ActionEvidenceError::Unavailable)?;
        let generation = self
            .bound_generation()
            .ok_or(ActionEvidenceError::Unavailable)?;
        let at = owner_journal::with_generation(&path, Some(generation), |journal| {
            if journal.is_reserved(id)? {
                return Err(ActionEvidenceError::Conflict);
            }
            self.access(|snapshot| {
                if snapshot.actions.contains_key(id) {
                    return Err(ActionEvidenceError::Conflict);
                }
                if let Some(at) = snapshot.excluded.get(id) {
                    return Ok((*at, false));
                }
                let at = crate::time::now_ms();
                snapshot.excluded.insert(id.to_owned(), at);
                Ok((at, true))
            })
        })?;
        let mut digest = Sha256::new();
        digest.update(b"louiselm-phone-excluded-v1\0");
        digest.update(generation);
        digest.update(id);
        digest.update(at.to_be_bytes());
        Ok((at, lower_hex(&digest.finalize())))
    }

    pub(super) fn recover_missing(
        &self,
        identity: &ActionIdentity,
    ) -> Result<(), ActionEvidenceError> {
        if self
            .delivering
            .lock()
            .map_err(|_| ActionEvidenceError::Unavailable)?
            .contains(&identity.operation_id)
        {
            return Ok(());
        }
        let path = self
            .owner_journal_path()
            .ok_or(ActionEvidenceError::Unavailable)?;
        let generation = self
            .bound_generation()
            .ok_or(ActionEvidenceError::Unavailable)?;
        // No authority, registry, delivery or journal mutex held on entry.
        // Match native begin's generation barrier and retain it through both writes.
        owner_journal::with_generation(&path, Some(generation), |journal| {
            let current = self.lookup(&identity.operation_id)?;
            if current.outcome != ActionOutcome::Unknown
                || !current.phases.is_empty()
                || !same_identity(identity, &current.identity)
            {
                return Ok(());
            }
            let at = crate::time::now_ms().max(current.updated_at_ms);
            if let owner_journal::Fence::Fenced(evidence) = journal.fence(identity, at)? {
                self.report_under_barrier(
                    identity,
                    &ActionOutcome::FencedNoEffect { evidence },
                    at,
                )?;
            }
            Ok(())
        })
    }

    pub(super) fn bound_generation(&self) -> Option<&str> {
        self.guard.as_ref().map(|guard| guard.generation.as_str())
    }

    pub(super) fn bound_barrier(&self) -> Option<&BarrierBinding> {
        self.guard.as_ref().and_then(|guard| guard.barrier.as_ref())
    }

    pub(super) fn verify_available(&self, receiver: &str) -> Result<(), ActionEvidenceError> {
        self.check_receiver(receiver)?;
        self.access(|_| Ok(((), false)))
    }

    pub(super) fn owner_journal_path(&self) -> Option<PathBuf> {
        let phone = self.directory.parent()?;
        let capture = phone.parent()?;
        let root = capture.parent()?;
        if self.directory.file_name()? != "action-evidence"
            || phone.file_name()? != "phone-control"
            || capture.file_name()? != "capture"
            || root.file_name()? != "louiselm"
        {
            return None;
        }
        Some(root.join("workflow/phone-action-owner"))
    }

    /// Open a receiver-bound, already initialized private evidence store.
    ///
    /// `receiver` must be read from the local receiver key, not from a request.
    /// The guard is retained with that key, outside the evidence directory and
    /// its lock. Missing or inconsistent initialization is unavailable.
    /// Detected damage at a personal receiver path also disables new reservations
    /// across restarts. A healthy store remains readable for reconciliation.
    ///
    /// # Errors
    ///
    /// Returns [`ActionEvidenceError::Unavailable`] if storage cannot be
    /// locked, verified, or durably synchronized.
    pub fn open_bound(
        directory: impl AsRef<Path>,
        guard: impl AsRef<Path>,
        receiver: &str,
        kind: ActionEvidenceKind,
    ) -> Result<Self, ActionEvidenceError> {
        fixed::<32>(receiver).map_err(|_| ActionEvidenceError::Unavailable)?;
        let directory = directory.as_ref();
        let guard = guard.as_ref();
        let record = read_guard(guard, receiver, kind)?;
        if record.pending.is_some() {
            let binding = record.barrier.ok_or(ActionEvidenceError::Unavailable)?;
            let tls = guard.parent().ok_or(ActionEvidenceError::Unavailable)?;
            let barrier = Barrier::existing(tls, receiver, binding.clone()).map_err(unavailable)?;
            return barrier
                .with_generation(&record.generation, || {
                    Self::open_bound_under_barrier(
                        directory,
                        guard,
                        receiver,
                        kind,
                        &record.generation,
                        &binding,
                    )
                })
                .map_err(unavailable)?;
        }
        Self::open_bound_inner(directory, guard, receiver, kind, None)
    }

    pub(super) fn open_bound_under_barrier(
        directory: &Path,
        guard: &Path,
        receiver: &str,
        kind: ActionEvidenceKind,
        generation: &str,
        binding: &BarrierBinding,
    ) -> Result<Self, ActionEvidenceError> {
        Self::open_bound_inner(
            directory,
            guard,
            receiver,
            kind,
            Some((generation, binding)),
        )
    }

    fn open_bound_inner(
        directory: &Path,
        guard: &Path,
        receiver: &str,
        kind: ActionEvidenceKind,
        held: Option<(&str, &BarrierBinding)>,
    ) -> Result<Self, ActionEvidenceError> {
        let guard_lock_path = guard_lock_path(guard);
        let guard_identity = FileIdentity::at(&guard_lock_path).map_err(|_| damaged(guard))?;
        FileIdentity::at(&directory.with_extension("lock")).map_err(|_| damaged(guard))?;
        let guard_lock = StoreLock(
            PHONE_LOCKS
                .acquire(&guard_lock_path, guard_identity, LOCK_TIMEOUT)
                .map_err(unavailable)?,
        );
        let mut store = Self::open_inner(directory)?;
        store.guard_lock = Some(guard_lock);
        store.verify_lock()?;
        let record = read_guard(guard, receiver, kind)?;
        if held.is_some_and(|(generation, binding)| {
            record.generation != generation || record.barrier.as_ref() != Some(binding)
        }) {
            return Err(damaged(guard));
        }
        if record.pending.is_some() {
            if held.is_none() {
                return Err(ActionEvidenceError::Unavailable);
            }
            recover_update(&store.directory, guard, receiver, record)?;
        }
        let (_, record) = load_bound(directory, guard, receiver, kind)?;
        // A previous guard rename may have succeeded even if its directory
        // sync failed. Seal that rename before discarding recovery images.
        File::open(guard.parent().ok_or(ActionEvidenceError::Unavailable)?)
            .and_then(|file| file.sync_all())
            .map_err(unavailable)?;
        clear_staged(&store.directory)?;
        store.guard = Some(GuardBinding {
            path: guard.to_owned(),
            receiver: receiver.to_owned(),
            generation: record.generation,
            barrier: record.barrier,
            kind,
        });
        Ok(store)
    }

    #[cfg(test)]
    pub(super) fn create_fixture(directory: impl AsRef<Path>) -> Result<Self, ActionEvidenceError> {
        let directory = directory.as_ref();
        let parent = directory.parent().ok_or(ActionEvidenceError::Unavailable)?;
        fs::create_dir_all(parent).map_err(unavailable)?;
        set_private_permissions(parent, true).map_err(unavailable)?;
        let lock = directory.with_extension("lock");
        drop(PHONE_LOCKS.open_rw(&lock, true).map_err(unavailable)?);
        set_private_permissions(&lock, false).map_err(unavailable)?;
        fs::create_dir(directory).map_err(unavailable)?;
        set_private_permissions(directory, true).map_err(unavailable)?;
        File::open(parent)
            .and_then(|file| file.sync_all())
            .map_err(unavailable)?;
        persist_bytes(
            directory,
            &snapshot_bytes(&Snapshot {
                v: 1,
                actions: BTreeMap::new(),
                excluded: BTreeMap::new(),
            })?,
        )?;
        Self::open_existing(directory)
    }

    #[cfg(test)]
    pub(super) fn open_existing(directory: &Path) -> Result<Self, ActionEvidenceError> {
        let store = Self::open_inner(directory)?;
        load(&store.directory)?;
        Ok(store)
    }

    fn open_inner(directory: &Path) -> Result<Self, ActionEvidenceError> {
        let lock_path = directory.with_extension("lock");
        let lock_identity = FileIdentity::at(&lock_path).map_err(unavailable)?;
        let lock = StoreLock(
            PHONE_LOCKS
                .acquire(&lock_path, lock_identity, LOCK_TIMEOUT)
                .map_err(unavailable)?,
        );
        Ok(Self {
            directory: directory.to_owned(),
            lock,
            failed: Mutex::new(false),
            delivering: Mutex::default(),
            guard: None,
            guard_lock: None,
        })
    }

    // The caller holds the owner barrier across this durable reservation.
    pub(super) fn reserve_owner(
        &self,
        identity: &ActionIdentity,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        self.reserve_inner(identity, Reservation::Begin)
    }

    // A fresh fence must publish its proof in the reservation itself. A
    // separate report could strand an Unknown if only the first write fits.
    pub(super) fn reserve_fence(
        &self,
        identity: &ActionIdentity,
        evidence: &str,
        at_ms: u64,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        if at_ms < identity.recorded_at_ms || at_ms > MAX_INTEGER {
            return Err(ActionEvidenceError::Malformed);
        }
        fixed::<32>(evidence).map_err(|_| ActionEvidenceError::Malformed)?;
        self.reserve_inner(identity, Reservation::Fence { evidence, at_ms })
    }

    /// Reserve an authenticated action before forwarding or effect.
    ///
    /// `generation` must be bound to the original controller. A Session prompt
    /// additionally needs the unresolved-action checks in `reserve_session_prompt`.
    /// Existing reservations must not be forwarded again; changed bindings
    /// conflict even under a different grant. Callers must check authority.
    ///
    /// # Errors
    ///
    /// Returns a malformed, conflicting, or unavailable refusal.
    pub fn reserve(
        &self,
        generation: &str,
        identity: &ActionIdentity,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        self.with_archive_generation(generation, || {
            self.reserve_inner(identity, Reservation::Archive)
        })
    }

    #[cfg(test)]
    pub(super) fn reserve_fixture(
        &self,
        identity: &ActionIdentity,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        self.reserve_inner(identity, Reservation::Archive)
    }

    /// Reserve a Session prompt or Answer only after conflicting actions are accounted for.
    ///
    /// The caller must supply the generation bound to the original controller,
    /// authenticate the request and resolve the subject's scope
    /// through the native owner. `independent` contains only operation IDs the
    /// native owner has proved independent of this exact prompt; a different
    /// controller or subject ID alone does not establish independence. This
    /// guard never expires or removes evidence.
    ///
    /// # Errors
    ///
    /// Returns an unresolved, malformed, conflicting, or unavailable refusal.
    pub fn reserve_session_prompt(
        &self,
        generation: &str,
        identity: &ActionIdentity,
        independent: &[String],
    ) -> Result<ActionReservation, ActionEvidenceError> {
        self.with_archive_generation(generation, || {
            self.reserve_session_prompt_inner(identity, independent)
        })
    }

    pub(super) fn reserve_replacement_prompt(
        &self,
        generation: &str,
        identity: &ActionIdentity,
        independent: &[String],
        replacement: &ReplacementLink,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        if !valid_replacement(identity, Some(replacement)) {
            return Err(ActionEvidenceError::Malformed);
        }
        self.with_archive_generation(generation, || {
            self.reserve_session_prompt_linked(identity, independent, Some(replacement))
        })
    }

    /// Reserve a creation without allowing an uncertain attempt for the same choice to be bypassed.
    ///
    /// # Errors
    /// Refuses conflicting, unresolved, malformed, or unavailable evidence.
    pub fn reserve_session_creation(
        &self,
        generation: &str,
        identity: &ActionIdentity,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        self.with_archive_generation(generation, || self.reserve_creation_inner(identity))
    }

    fn reserve_creation_inner(
        &self,
        identity: &ActionIdentity,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        if identity.action != 51 {
            return Err(ActionEvidenceError::Malformed);
        }
        self.reserve_inner(identity, Reservation::Archive)
    }

    fn with_archive_generation<T>(
        &self,
        generation: &str,
        operation: impl FnOnce() -> Result<T, ActionEvidenceError>,
    ) -> Result<T, ActionEvidenceError> {
        let guard = self
            .guard
            .as_ref()
            .ok_or(ActionEvidenceError::Unavailable)?;
        if guard.kind != ActionEvidenceKind::Archive || guard.generation != generation {
            return Err(ActionEvidenceError::Unavailable);
        }
        let binding = guard
            .barrier
            .clone()
            .ok_or(ActionEvidenceError::Unavailable)?;
        let tls = guard
            .path
            .parent()
            .ok_or(ActionEvidenceError::Unavailable)?;
        let barrier = Barrier::existing(tls, &guard.receiver, binding).map_err(unavailable)?;
        barrier
            .with_generation(generation, operation)
            .map_err(unavailable)?
    }

    fn reserve_session_prompt_inner(
        &self,
        identity: &ActionIdentity,
        independent: &[String],
    ) -> Result<ActionReservation, ActionEvidenceError> {
        self.reserve_session_prompt_linked(identity, independent, None)
    }

    fn reserve_session_prompt_linked(
        &self,
        identity: &ActionIdentity,
        independent: &[String],
        replacement: Option<&ReplacementLink>,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        if !matches!(identity.action, 3..=11 | 13 | 14) {
            return Err(ActionEvidenceError::Malformed);
        }
        for operation in independent {
            fixed::<16>(operation).map_err(|_| ActionEvidenceError::Malformed)?;
        }
        self.reserve_inner(
            identity,
            Reservation::Prompt {
                independent,
                replacement,
            },
        )
    }

    fn reserve_inner(
        &self,
        identity: &ActionIdentity,
        reservation: Reservation<'_>,
    ) -> Result<ActionReservation, ActionEvidenceError> {
        let (independent, replacement) = match reservation {
            Reservation::Prompt {
                independent,
                replacement,
            } => (Some(independent), replacement),
            Reservation::Archive => (None, None),
            Reservation::Begin | Reservation::Fence { .. } => {
                if self
                    .guard
                    .as_ref()
                    .is_some_and(|guard| guard.kind != ActionEvidenceKind::Owner)
                {
                    return Err(ActionEvidenceError::Unavailable);
                }
                (None, None)
            }
        };
        validate_identity(identity)?;
        self.check_receiver(&identity.receiver_identity)?;
        self.access(|snapshot| {
            if snapshot.excluded.contains_key(&identity.operation_id) {
                return Err(ActionEvidenceError::Conflict);
            }
            if let Some(existing) = snapshot.actions.get(&identity.operation_id) {
                return if same_identity(&existing.identity, identity)
                    && existing.replacement.as_ref() == replacement
                {
                    Ok((ActionReservation::Existing, false))
                } else {
                    Err(ActionEvidenceError::Conflict)
                };
            }
            // Exact prior reservations are read-only and never dispatch again.
            if let Some(guard) = &self.guard
                && let Some(capture) = personal_startup::capture_for_record(&guard.path)
            {
                personal_startup::require_available(capture)?;
            }
            if identity.action == 51
                && snapshot.actions.values().any(|record| {
                    record.identity.action == 51
                        && record.identity.receiver_identity == identity.receiver_identity
                        && record.identity.project == identity.project
                        && record.identity.agent == identity.agent
                        && record.outcome == ActionOutcome::Unknown
                })
            {
                return Err(ActionEvidenceError::Unresolved);
            }
            if independent.is_some_and(|proved| {
                snapshot.actions.values().any(|record| {
                    record.identity.receiver_identity == identity.receiver_identity
                        && blocks_session_action(record, identity)
                        && !proved.contains(&record.identity.operation_id)
                })
            }) {
                return Err(ActionEvidenceError::Unresolved);
            }
            // A fence only excludes an exact identity. Its project may
            // already have disappeared since the archive reservation.
            if !matches!(reservation, Reservation::Fence { .. }) {
                let project = fs::canonicalize(&identity.project).map_err(unavailable)?;
                if project != Path::new(&identity.project) || !project.is_dir() {
                    return Err(ActionEvidenceError::Malformed);
                }
            }
            let (outcome, updated_at_ms) = match reservation {
                Reservation::Fence { evidence, at_ms } => (
                    ActionOutcome::FencedNoEffect {
                        evidence: evidence.to_owned(),
                    },
                    at_ms,
                ),
                _ => (ActionOutcome::Unknown, identity.recorded_at_ms),
            };
            snapshot.actions.insert(
                identity.operation_id.clone(),
                ActionEvidence {
                    identity: identity.clone(),
                    replacement: replacement.cloned(),
                    outcome,
                    phases: Vec::new(),
                    updated_at_ms,
                },
            );
            Ok((ActionReservation::New, true))
        })
    }

    /// Read evidence for one operation, without interpreting absent data.
    ///
    /// This method does not authorize a phone; its caller must recheck current
    /// pairing, grant, period, and the record's project and Agent scope.
    ///
    /// # Errors
    ///
    /// Returns malformed for an invalid ID and unavailable for missing or
    /// damaged evidence, an unavailable store, or a failed read.
    pub fn lookup(&self, operation_id: &str) -> Result<ActionEvidence, ActionEvidenceError> {
        fixed::<16>(operation_id).map_err(|_| ActionEvidenceError::Malformed)?;
        self.access(|snapshot| {
            snapshot
                .actions
                .get(operation_id)
                .cloned()
                .map(|evidence| (evidence, false))
                .ok_or(ActionEvidenceError::Unavailable)
        })
    }

    // The unchanged identity remains the permanent reservation and read scope.
    pub(super) fn remove_action_details(
        &self,
        operation_id: &str,
    ) -> Result<DetailRemoval, ActionEvidenceError> {
        fixed::<16>(operation_id).map_err(|_| ActionEvidenceError::Malformed)?;
        let guard = self
            .guard
            .as_ref()
            .ok_or(ActionEvidenceError::Unavailable)?;
        self.with_archive_generation(&guard.generation, || {
            self.access(|snapshot| {
                let record = snapshot
                    .actions
                    .get_mut(operation_id)
                    .ok_or(ActionEvidenceError::Unavailable)?;
                if !removable_action(record.identity.action) {
                    return Ok((DetailRemoval::Unsupported, false));
                }
                match record.outcome {
                    ActionOutcome::DetailsRemoved => return Ok((DetailRemoval::Removed, false)),
                    ActionOutcome::Completed { .. } if record.identity.action == 3 => {}
                    ActionOutcome::FencedNoEffect { .. }
                    | ActionOutcome::Completed { .. }
                    | ActionOutcome::Removed { .. } => {
                        if matches!(record.outcome, ActionOutcome::Completed { .. })
                            && !matches!(record.identity.action, 5..=8)
                        {
                            return Ok((DetailRemoval::Unsupported, false));
                        }
                        if matches!(record.outcome, ActionOutcome::Removed { .. })
                            && record.identity.action != 3
                        {
                            return Ok((DetailRemoval::Unsupported, false));
                        }
                        let path = self
                            .owner_journal_path()
                            .ok_or(ActionEvidenceError::Unavailable)?;
                        let binding = guard
                            .barrier
                            .as_ref()
                            .ok_or(ActionEvidenceError::Unavailable)?;
                        let owner = owner_journal::inspect_for_cleanup(
                            &path,
                            &record.identity,
                            &guard.receiver,
                            &guard.generation,
                            binding,
                        )?;
                        if owner.outcome != record.outcome || owner.phases != record.phases {
                            return Err(ActionEvidenceError::Conflict);
                        }
                    }
                    _ => return Ok((DetailRemoval::NotCompleted, false)),
                }
                record.outcome = ActionOutcome::DetailsRemoved;
                record.phases.clear();
                Ok((DetailRemoval::Removed, true))
            })
        })
    }

    pub(super) fn is_reserved(&self, operation_id: &str) -> Result<bool, ActionEvidenceError> {
        fixed::<16>(operation_id).map_err(|_| ActionEvidenceError::Malformed)?;
        self.access(|snapshot| {
            Ok((
                snapshot.actions.contains_key(operation_id)
                    || snapshot.excluded.contains_key(operation_id),
                false,
            ))
        })
    }

    pub(super) fn unresolved(
        &self,
        receiver: &str,
    ) -> Result<Vec<ActionEvidence>, ActionEvidenceError> {
        self.check_receiver(receiver)?;
        self.access(|snapshot| {
            let records: Vec<_> = snapshot
                .actions
                .values()
                .filter(|record| {
                    record.identity.receiver_identity == receiver && blocks_prompt(record)
                })
                .cloned()
                .collect();
            Ok((records, false))
        })
    }

    pub(super) fn page(
        &self,
        after: Option<&str>,
        limit: usize,
        receiver: &str,
        projects: &[String],
        agents: &[String],
    ) -> Result<(Vec<ActionEvidence>, Option<String>), ActionEvidenceError> {
        self.check_receiver(receiver)?;
        self.access(|snapshot| {
            let mut records: Vec<_> = snapshot
                .actions
                .values()
                .filter(|record| {
                    let identity = &record.identity;
                    after.is_none_or(|cursor| identity.operation_id.as_str() > cursor)
                        && identity.receiver_identity == receiver
                        && agents.contains(&identity.agent)
                        && projects
                            .iter()
                            .any(|project| Path::new(&identity.project).starts_with(project))
                })
                .take(limit + 1)
                .cloned()
                .collect();
            let next = if records.len() > limit {
                records.pop();
                records
                    .last()
                    .map(|record| record.identity.operation_id.clone())
            } else {
                None
            };
            Ok(((records, next), false))
        })
    }

    /// Durably archive the exact native owner's report for a reserved action.
    /// The archive's bound generation remains locked through the write.
    ///
    /// The caller must authenticate and serialize the native owner. In
    /// particular, it may report a fence only after that owner has proved no
    /// effect and durably prevented late execution. This store cannot prove
    /// either property. Conflicting terminal reports are never overwritten.
    ///
    /// # Errors
    ///
    /// Returns a malformed, conflicting, or unavailable refusal.
    pub fn report(
        &self,
        identity: &ActionIdentity,
        outcome: &ActionOutcome,
        at_ms: u64,
    ) -> Result<(), ActionEvidenceError> {
        let guard = self
            .guard
            .as_ref()
            .ok_or(ActionEvidenceError::Unavailable)?;
        self.with_archive_generation(&guard.generation, || {
            self.report_under_barrier(identity, outcome, at_ms)
        })
    }

    #[cfg(test)]
    pub(super) fn report_fixture(
        &self,
        identity: &ActionIdentity,
        outcome: &ActionOutcome,
        at_ms: u64,
    ) -> Result<(), ActionEvidenceError> {
        self.report_under_barrier(identity, outcome, at_ms)
    }

    // The caller holds the owner or archive generation barrier through the write.
    pub(super) fn report_under_barrier(
        &self,
        identity: &ActionIdentity,
        outcome: &ActionOutcome,
        at_ms: u64,
    ) -> Result<(), ActionEvidenceError> {
        validate_identity(identity)?;
        self.check_receiver(&identity.receiver_identity)?;
        validate_outcome(outcome)?;
        if matches!(outcome, ActionOutcome::DetailsRemoved) {
            return Err(ActionEvidenceError::Malformed);
        }
        if at_ms > MAX_INTEGER {
            return Err(ActionEvidenceError::Malformed);
        }
        self.access(|snapshot| {
            let record = snapshot
                .actions
                .get_mut(&identity.operation_id)
                .ok_or(ActionEvidenceError::Unavailable)?;
            if !same_identity(&record.identity, identity) {
                return Err(ActionEvidenceError::Conflict);
            }
            if matches!(outcome, ActionOutcome::Queued { .. }) && identity.action != 3 {
                return Err(ActionEvidenceError::Malformed);
            }
            if &record.outcome == outcome || record.phases.contains(outcome) {
                return Ok(((), false));
            }
            if matches!(
                record.outcome,
                ActionOutcome::Completed { .. }
                    | ActionOutcome::Interrupted { .. }
                    | ActionOutcome::Rejected { .. }
                    | ActionOutcome::FencedNoEffect { .. }
                    | ActionOutcome::Removed { .. }
                    | ActionOutcome::DetailsRemoved
            ) {
                return Err(ActionEvidenceError::Conflict);
            }
            if at_ms < record.updated_at_ms {
                return Err(ActionEvidenceError::Malformed);
            }
            if record.phases.is_empty() && phase_rank(&record.outcome).is_some() {
                record.phases.push(record.outcome.clone());
            }
            if let Some(rank) = phase_rank(outcome) {
                if record
                    .phases
                    .last()
                    .and_then(phase_rank)
                    .is_some_and(|last| rank <= last)
                {
                    return Err(ActionEvidenceError::Conflict);
                }
                record.phases.push(outcome.clone());
            } else if matches!(outcome, ActionOutcome::Interrupted { .. }) {
                if !prompt_dispatch(record) {
                    return Err(ActionEvidenceError::Conflict);
                }
            } else if matches!(outcome, ActionOutcome::Removed { .. }) {
                if identity.action != 3
                    || !matches!(
                        record.outcome,
                        ActionOutcome::Queued { .. } | ActionOutcome::Unknown
                    )
                    || !matches!(record.phases.first(), Some(ActionOutcome::Queued { .. }))
                    || record
                        .phases
                        .iter()
                        .any(|phase| matches!(phase, ActionOutcome::Dispatched { .. }))
                {
                    return Err(ActionEvidenceError::Conflict);
                }
            } else if !matches!(outcome, ActionOutcome::Unknown) && !record.phases.is_empty() {
                return Err(ActionEvidenceError::Conflict);
            }
            record.outcome = outcome.clone();
            record.updated_at_ms = at_ms;
            Ok(((), true))
        })
    }

    fn access<T>(
        &self,
        operation: impl FnOnce(&mut Snapshot) -> Result<(T, bool), ActionEvidenceError>,
    ) -> Result<T, ActionEvidenceError> {
        let mut failed = self
            .failed
            .lock()
            .map_err(|_| ActionEvidenceError::Unavailable)?;
        if *failed {
            return Err(ActionEvidenceError::Unavailable);
        }
        let verified = self.verify_lock().map_err(|error| {
            self.guard
                .as_ref()
                .map_or(error, |guard| damaged(&guard.path))
        });
        let mut snapshot = match verified.and_then(|()| {
            let Some(guard) = &self.guard else {
                return load(&self.directory);
            };
            let (snapshot, current) =
                load_bound(&self.directory, &guard.path, &guard.receiver, guard.kind)?;
            if current.generation != guard.generation || current.barrier != guard.barrier {
                return Err(damaged(&guard.path));
            }
            Ok(snapshot)
        }) {
            Ok(snapshot) => snapshot,
            Err(error) => {
                *failed = true;
                return Err(error);
            }
        };
        let (result, changed) = operation(&mut snapshot)?;
        if changed {
            let bytes = snapshot_bytes(&snapshot)?;
            let persisted = if let Some(guard) = &self.guard {
                read_bounded(&self.directory.join("actions.json"), MAX_STORE_BYTES)
                    .and_then(|previous| stage_update(&self.directory, guard, &previous, &bytes))
                    .and_then(|()| self.verify_lock())
            } else {
                persist_bytes(&self.directory, &bytes)
            };
            if let Err(error) = persisted {
                *failed = true;
                return Err(error);
            }
        }
        Ok(result)
    }

    fn check_receiver(&self, receiver: &str) -> Result<(), ActionEvidenceError> {
        if self
            .guard
            .as_ref()
            .is_some_and(|guard| guard.receiver != receiver)
        {
            return Err(ActionEvidenceError::Unavailable);
        }
        Ok(())
    }

    fn verify_lock(&self) -> Result<(), ActionEvidenceError> {
        verify_lock(&self.lock)?;
        if let Some(lock) = &self.guard_lock {
            verify_lock(lock)?;
        }
        Ok(())
    }
}

fn guard_lock_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(".lock");
    PathBuf::from(name)
}

fn verify_lock(lock: &StoreLock) -> Result<(), ActionEvidenceError> {
    lock.0.validate().map_err(unavailable)
}

fn damaged(guard: &Path) -> ActionEvidenceError {
    personal_startup::capture_for_record(guard)
        .map_or(ActionEvidenceError::Unavailable, personal_startup::damaged)
}

// The receiver keeps both archive locks for its lifetime. The owner helper
// already holds the common generation barrier, which excludes every writer.
// Validate the committed image without competing for the receiver's locks.
pub(super) fn check_archive_under_barrier(
    capture: &Path,
    receiver: &str,
    generation: &str,
    binding: &BarrierBinding,
) -> Result<BTreeMap<String, u64>, ActionEvidenceError> {
    let directory = capture.join("phone-control/action-evidence");
    let guard = capture.join("tls/phone-action-evidence.json");
    FileIdentity::at(&directory.with_extension("lock")).map_err(|_| damaged(&guard))?;
    FileIdentity::at(&guard_lock_path(&guard)).map_err(|_| damaged(&guard))?;
    if read_guard(&guard, receiver, ActionEvidenceKind::Archive)?
        .pending
        .is_some()
    {
        // Only the archive owner can finish a proven staged update.
        return Err(ActionEvidenceError::Unavailable);
    }
    let (snapshot, current) =
        load_bound(&directory, &guard, receiver, ActionEvidenceKind::Archive)?;
    if current.generation != generation || current.barrier.as_ref() != Some(binding) {
        return Err(damaged(&guard));
    }
    Ok(snapshot.excluded)
}

fn load_bound(
    directory: &Path,
    guard: &Path,
    receiver: &str,
    kind: ActionEvidenceKind,
) -> Result<(Snapshot, ReceiverGuard), ActionEvidenceError> {
    let bytes = read_bounded(&directory.join("actions.json"), MAX_STORE_BYTES)
        .map_err(|_| damaged(guard))?;
    let record = verify_guard(guard, receiver, kind, &bytes).map_err(|_| damaged(guard))?;
    let snapshot = load_sealed(directory, &bytes).map_err(|_| damaged(guard))?;
    if snapshot.actions.values().any(|entry| {
        entry.identity.receiver_identity != receiver
            || (kind == ActionEvidenceKind::Owner && entry.outcome == ActionOutcome::DetailsRemoved)
    }) {
        return Err(damaged(guard));
    }
    Ok((snapshot, record))
}

fn verify_guard(
    path: &Path,
    receiver: &str,
    kind: ActionEvidenceKind,
    bytes: &[u8],
) -> Result<ReceiverGuard, ActionEvidenceError> {
    let record = read_guard(path, receiver, kind)?;
    if record.pending.is_some()
        || record.bytes != bytes.len() as u64
        || record.sha256 != lower_hex(&Sha256::digest(bytes))
    {
        return Err(ActionEvidenceError::Unavailable);
    }
    Ok(record)
}

fn read_guard(
    path: &Path,
    receiver: &str,
    kind: ActionEvidenceKind,
) -> Result<ReceiverGuard, ActionEvidenceError> {
    let bytes = read_bounded(path, 1024).map_err(|error| {
        // A never-initialized pairing has no guards to lose.
        if let Some(capture) = personal_startup::capture_for_record(path)
            && !matches!(personal_startup::has_artifacts(capture), Ok(false))
        {
            return damaged(path);
        }
        error
    })?;
    let record: ReceiverGuard = serde_json::from_slice(&bytes).map_err(|_| damaged(path))?;
    if record.v != 1
        || record.kind != kind
        || record.receiver_identity != receiver
        || fixed::<16>(&record.generation).is_err()
        || record.bytes > MAX_STORE_BYTES
        || fixed::<32>(&record.sha256).is_err()
        || record.pending.as_ref().is_some_and(|pending| {
            pending.bytes > MAX_STORE_BYTES || fixed::<32>(&pending.sha256).is_err()
        })
    {
        return Err(damaged(path));
    }
    Ok(record)
}

pub(super) fn receiver_barrier_state(
    path: &Path,
    receiver: &str,
    kind: ActionEvidenceKind,
) -> Result<(String, BarrierBinding), ActionEvidenceError> {
    let record = read_guard(path, receiver, kind)?;
    Ok((
        record.generation,
        record.barrier.ok_or_else(|| damaged(path))?,
    ))
}

fn write_guard(guard: &GuardBinding, bytes: &[u8]) -> Result<(), ActionEvidenceError> {
    let record = ReceiverGuard {
        v: 1,
        kind: guard.kind,
        receiver_identity: guard.receiver.clone(),
        generation: guard.generation.clone(),
        barrier: guard.barrier.clone(),
        bytes: bytes.len() as u64,
        sha256: lower_hex(&Sha256::digest(bytes)),
        pending: None,
    };
    put_guard(&guard.path, &record)
}

fn put_guard(path: &Path, record: &ReceiverGuard) -> Result<(), ActionEvidenceError> {
    let parent = path.parent().ok_or(ActionEvidenceError::Unavailable)?;
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(ActionEvidenceError::Unavailable)?;
    let bytes = serde_json::to_vec(record).map_err(|_| ActionEvidenceError::Unavailable)?;
    replace(parent, name, &bytes)
}

fn stage_update(
    directory: &Path,
    guard: &GuardBinding,
    previous: &[u8],
    next: &[u8],
) -> Result<(), ActionEvidenceError> {
    let mut record = verify_guard(&guard.path, &guard.receiver, guard.kind, previous)?;
    if record.generation != guard.generation || record.barrier != guard.barrier {
        return Err(ActionEvidenceError::Unavailable);
    }
    // The guard's pending digest commits these bounded images before replacement.
    replace(directory, "pending-before.json", previous)?;
    replace(directory, "pending-after.json", next)?;
    if verify_guard(&guard.path, &guard.receiver, guard.kind, previous)? != record {
        return Err(ActionEvidenceError::Unavailable);
    }
    record.pending = Some(PendingUpdate {
        bytes: next.len() as u64,
        sha256: lower_hex(&Sha256::digest(next)),
    });
    put_guard(&guard.path, &record)?;
    persist_bytes(directory, next)?;
    if read_guard(&guard.path, &guard.receiver, guard.kind)? != record {
        return Err(ActionEvidenceError::Unavailable);
    }
    write_guard(guard, next)?;
    clear_staged(directory)
}

fn clear_staged(directory: &Path) -> Result<(), ActionEvidenceError> {
    for name in ["pending-before.json", "pending-after.json"] {
        match fs::remove_file(directory.join(name)) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(unavailable(error)),
        }
    }
    File::open(directory)
        .and_then(|file| file.sync_all())
        .map_err(unavailable)
}

fn recover_update(
    directory: &Path,
    guard_path: &Path,
    receiver: &str,
    record: ReceiverGuard,
) -> Result<(), ActionEvidenceError> {
    let next = proven_update(directory, receiver, &record).map_err(|_| damaged(guard_path))?;
    persist_bytes(directory, &next)?;
    if read_guard(guard_path, receiver, record.kind)? != record {
        return Err(ActionEvidenceError::Unavailable);
    }
    write_guard(
        &GuardBinding {
            path: guard_path.to_owned(),
            receiver: receiver.to_owned(),
            generation: record.generation,
            barrier: record.barrier,
            kind: record.kind,
        },
        &next,
    )
}

fn proven_update(
    directory: &Path,
    receiver: &str,
    record: &ReceiverGuard,
) -> Result<Vec<u8>, ActionEvidenceError> {
    let pending = record
        .pending
        .as_ref()
        .ok_or(ActionEvidenceError::Unavailable)?;
    let previous = read_bounded(&directory.join("pending-before.json"), MAX_STORE_BYTES)?;
    let next = read_bounded(&directory.join("pending-after.json"), MAX_STORE_BYTES)?;
    if record.bytes != previous.len() as u64
        || record.sha256 != lower_hex(&Sha256::digest(&previous))
        || pending.bytes != next.len() as u64
        || pending.sha256 != lower_hex(&Sha256::digest(&next))
    {
        return Err(ActionEvidenceError::Unavailable);
    }
    let before = parse_snapshot(&previous)?;
    let after = parse_snapshot(&next)?;
    if !preserves_evidence(&before, &after, receiver, record.kind) {
        return Err(ActionEvidenceError::Unavailable);
    }
    let current = read_bounded(&directory.join("actions.json"), MAX_STORE_BYTES)?;
    let seal: Seal = serde_json::from_slice(&read_bounded(&directory.join("seal.json"), 512)?)
        .map_err(|_| ActionEvidenceError::Unavailable)?;
    if !((current == previous && seal_matches(&seal, &previous))
        || (current == next && (seal_matches(&seal, &previous) || seal_matches(&seal, &next))))
    {
        return Err(ActionEvidenceError::Unavailable);
    }
    Ok(next)
}

fn preserves_evidence(
    before: &Snapshot,
    after: &Snapshot,
    receiver: &str,
    kind: ActionEvidenceKind,
) -> bool {
    if after
        .actions
        .values()
        .any(|record| record.identity.receiver_identity != receiver)
    {
        return false;
    }
    if after.actions.iter().any(|(id, new)| {
        new.outcome == ActionOutcome::DetailsRemoved && !before.actions.contains_key(id)
    }) {
        return false;
    }
    before.actions.iter().all(|(id, old)| {
        let Some(new) = after.actions.get(id) else {
            return false;
        };
        if old.identity != new.identity
            || old.replacement != new.replacement
            || old.updated_at_ms > new.updated_at_ms
        {
            return false;
        }
        if new.outcome == ActionOutcome::DetailsRemoved {
            return kind == ActionEvidenceKind::Archive
                && removable_action(old.identity.action)
                && (old.outcome == ActionOutcome::DetailsRemoved
                    || matches!(old.outcome, ActionOutcome::FencedNoEffect { .. })
                    || (old.identity.action == 3
                        && matches!(
                            old.outcome,
                            ActionOutcome::Completed { .. } | ActionOutcome::Removed { .. }
                        ))
                    || (matches!(old.identity.action, 5..=8)
                        && matches!(old.outcome, ActionOutcome::Completed { .. })))
                && old.updated_at_ms == new.updated_at_ms
                && new.phases.is_empty();
        }
        if old.outcome == ActionOutcome::DetailsRemoved {
            return false;
        }
        if matches!(
            old.outcome,
            ActionOutcome::Rejected { .. }
                | ActionOutcome::FencedNoEffect { .. }
                | ActionOutcome::Completed { .. }
                | ActionOutcome::Removed { .. }
        ) && old.outcome != new.outcome
        {
            return false;
        }
        old.phases
            .iter()
            .chain(phase_rank(&old.outcome).map(|_| &old.outcome))
            .all(|phase| new.phases.contains(phase) || new.outcome == *phase)
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used, reason = "test fixture")]
pub(super) fn initialize_receiver_fixture(directory: &Path, guard: &Path, receiver: &str) {
    fs::create_dir_all(guard.parent().unwrap()).unwrap();
    fs::write(guard_lock_path(guard), b"").unwrap();
    drop(ActionEvidenceStore::create_fixture(directory).unwrap());
    let bytes = fs::read(directory.join("actions.json")).unwrap();
    write_guard(
        &GuardBinding {
            path: guard.to_owned(),
            receiver: receiver.to_owned(),
            generation: "09".repeat(16),
            barrier: None,
            kind: ActionEvidenceKind::Archive,
        },
        &bytes,
    )
    .unwrap();
}

#[cfg(test)]
#[allow(clippy::unwrap_used, reason = "test fixture")]
pub(super) fn bind_receiver_fixture(
    directory: &Path,
    guard: &Path,
    receiver: &str,
    generation: &str,
) {
    let anchor: serde_json::Value = serde_json::from_slice(
        &fs::read(guard.parent().unwrap().join("phone-admission-barrier.json")).unwrap(),
    )
    .unwrap();
    let body = &anchor["body"];
    let binding: BarrierBinding = serde_json::from_value(serde_json::json!({
        "anchor":body["anchor"], "lock":body["lock"], "lock_nonce":body["lock_nonce"],
        "registrar":body["registrar"], "registrar_nonce":body["registrar_nonce"],
        "cutoff":body["cutoff"], "cutoff_nonce":body["cutoff_nonce"]
    }))
    .unwrap();
    write_guard(
        &GuardBinding {
            path: guard.to_owned(),
            receiver: receiver.to_owned(),
            generation: generation.to_owned(),
            barrier: Some(binding),
            kind: ActionEvidenceKind::Archive,
        },
        &fs::read(directory.join("actions.json")).unwrap(),
    )
    .unwrap();
}

pub(super) fn same_identity(left: &ActionIdentity, right: &ActionIdentity) -> bool {
    let mut right = right.clone();
    right.recorded_at_ms = left.recorded_at_ms;
    left == &right
}

pub(super) fn validate_identity(value: &ActionIdentity) -> Result<(), ActionEvidenceError> {
    for id in [
        &value.operation_id,
        &value.controller_id,
        &value.subject_id,
        &value.grant_id,
        &value.period_id,
    ] {
        fixed::<16>(id).map_err(|_| ActionEvidenceError::Malformed)?;
    }
    for digest in [&value.receiver_identity, &value.payload_hash] {
        fixed::<32>(digest).map_err(|_| ActionEvidenceError::Malformed)?;
    }
    let path = Path::new(&value.project);
    if value.action < 3
        || value.grant_revision == 0
        || value.grant_revision > MAX_INTEGER
        || value.expected_revision > MAX_INTEGER
        || value.recorded_at_ms > MAX_INTEGER
        || !valid_string(&value.project)
        || !path.is_absolute()
        || path
            .components()
            .any(|part| matches!(part, Component::CurDir | Component::ParentDir))
        || value.agent.is_empty()
        || !valid_string(&value.agent)
    {
        return Err(ActionEvidenceError::Malformed);
    }
    Ok(())
}

fn validate_outcome(outcome: &ActionOutcome) -> Result<(), ActionEvidenceError> {
    match outcome {
        ActionOutcome::Unknown | ActionOutcome::DetailsRemoved => Ok(()),
        ActionOutcome::Accepted { evidence }
        | ActionOutcome::Queued { evidence }
        | ActionOutcome::Dispatched { evidence }
        | ActionOutcome::Completed { evidence }
        | ActionOutcome::Interrupted { evidence }
        | ActionOutcome::Removed { evidence }
        | ActionOutcome::Rejected { evidence }
        | ActionOutcome::FencedNoEffect { evidence } => fixed::<32>(evidence)
            .map(|_| ())
            .map_err(|_| ActionEvidenceError::Malformed),
    }
}

fn phase_rank(outcome: &ActionOutcome) -> Option<u8> {
    match outcome {
        ActionOutcome::Accepted { .. } | ActionOutcome::Queued { .. } => Some(1),
        ActionOutcome::Dispatched { .. } => Some(2),
        ActionOutcome::Completed { .. } => Some(3),
        _ => None,
    }
}

fn removable_action(action: u8) -> bool {
    matches!(action, 3..=9 | 51)
}

fn blocks_prompt(record: &ActionEvidence) -> bool {
    record.outcome == ActionOutcome::Unknown
        || (matches!(record.identity.action, 3 | 13 | 14)
            && matches!(
                record.outcome,
                ActionOutcome::Accepted { .. } | ActionOutcome::Dispatched { .. }
            ))
}

fn blocks_session_action(record: &ActionEvidence, identity: &ActionIdentity) -> bool {
    if record.identity.action == 51 {
        return record.outcome == ActionOutcome::Unknown
            && record.identity.controller_id == identity.controller_id
            && record.identity.subject_id == identity.subject_id;
    }
    record.outcome == ActionOutcome::Unknown
        || (matches!(record.identity.action, 13 | 14)
            && matches!(
                record.outcome,
                ActionOutcome::Accepted { .. } | ActionOutcome::Dispatched { .. }
            ))
}

pub(super) fn phase_evidence(record: &ActionEvidence) -> (&str, &str, &str) {
    let (mut accepted, mut dispatched, mut completed) = ("", "", "");
    for phase in record.phases.iter().chain(std::iter::once(&record.outcome)) {
        match phase {
            ActionOutcome::Accepted { evidence } | ActionOutcome::Queued { evidence } => {
                accepted = evidence;
            }
            ActionOutcome::Dispatched { evidence } => dispatched = evidence,
            ActionOutcome::Completed { evidence } => completed = evidence,
            _ => {}
        }
    }
    (accepted, dispatched, completed)
}

fn prompt_dispatch(record: &ActionEvidence) -> bool {
    matches!(
        (record.identity.action, record.phases.as_slice()),
        (
            3,
            [
                ActionOutcome::Accepted { .. } | ActionOutcome::Queued { .. },
                ActionOutcome::Dispatched { .. }
            ]
        ) | (11, [ActionOutcome::Dispatched { .. }])
    )
}

fn valid_phases(record: &ActionEvidence) -> bool {
    if !valid_replacement(&record.identity, record.replacement.as_ref()) {
        return false;
    }
    if record.identity.action != 3
        && (matches!(record.outcome, ActionOutcome::Queued { .. })
            || record
                .phases
                .iter()
                .any(|phase| matches!(phase, ActionOutcome::Queued { .. })))
    {
        return false;
    }
    let mut previous = 0;
    for phase in &record.phases {
        let Some(rank) = phase_rank(phase) else {
            return false;
        };
        if rank <= previous || validate_outcome(phase).is_err() {
            return false;
        }
        previous = rank;
    }
    match &record.outcome {
        ActionOutcome::Unknown => previous < 3,
        ActionOutcome::Interrupted { .. } => prompt_dispatch(record),
        ActionOutcome::DetailsRemoved => {
            removable_action(record.identity.action) && record.phases.is_empty()
        }
        ActionOutcome::Rejected { .. } | ActionOutcome::FencedNoEffect { .. } => previous == 0,
        ActionOutcome::Removed { .. } => {
            record.identity.action == 3
                && previous == 1
                && matches!(record.phases.first(), Some(ActionOutcome::Queued { .. }))
        }
        outcome => record.phases.is_empty() || record.phases.last() == Some(outcome),
    }
}

fn valid_replacement(identity: &ActionIdentity, replacement: Option<&ReplacementLink>) -> bool {
    let Some(replacement) = replacement else {
        return true;
    };
    let Ok(target) = fixed::<16>(&replacement.target_turn_id) else {
        return false;
    };
    if target == [0; 16] {
        return false;
    }
    match identity.action {
        10 => replacement.entry_id.is_none() && replacement.original_operation_id.is_none(),
        11 => {
            let Some(entry) = replacement
                .entry_id
                .as_deref()
                .and_then(|value| fixed::<16>(value).ok())
            else {
                return false;
            };
            let Some(original) = replacement
                .original_operation_id
                .as_deref()
                .and_then(|value| fixed::<16>(value).ok())
            else {
                return false;
            };
            if entry == [0; 16] || original == [0; 16] {
                return false;
            }
            let mut payload = Vec::with_capacity(49);
            payload.push(1);
            payload.extend(target);
            payload.extend(entry);
            payload.extend(original);
            lower_hex(&Sha256::digest(payload)) == identity.payload_hash
        }
        _ => false,
    }
}

fn load(directory: &Path) -> Result<Snapshot, ActionEvidenceError> {
    let bytes = read_bounded(&directory.join("actions.json"), MAX_STORE_BYTES)?;
    load_sealed(directory, &bytes)
}

fn load_sealed(directory: &Path, bytes: &[u8]) -> Result<Snapshot, ActionEvidenceError> {
    let seal_bytes = read_bounded(&directory.join("seal.json"), 512)?;
    let seal: Seal =
        serde_json::from_slice(&seal_bytes).map_err(|_| ActionEvidenceError::Unavailable)?;
    if !seal_matches(&seal, bytes) {
        return Err(ActionEvidenceError::Unavailable);
    }
    parse_snapshot(bytes)
}

fn seal_matches(seal: &Seal, bytes: &[u8]) -> bool {
    seal.v == 1
        && seal.bytes == bytes.len() as u64
        && seal.sha256 == lower_hex(&Sha256::digest(bytes))
}

fn parse_snapshot(bytes: &[u8]) -> Result<Snapshot, ActionEvidenceError> {
    let snapshot: Snapshot =
        serde_json::from_slice(bytes).map_err(|_| ActionEvidenceError::Unavailable)?;
    if snapshot.v != 1
        || snapshot.excluded.iter().any(|(id, at)| {
            fixed::<16>(id).is_err() || *at > MAX_INTEGER || snapshot.actions.contains_key(id)
        })
        || snapshot.actions.iter().any(|(id, record)| {
            id != &record.identity.operation_id
                || validate_identity(&record.identity).is_err()
                || validate_outcome(&record.outcome).is_err()
                || !valid_phases(record)
                || record.updated_at_ms > MAX_INTEGER
                || record.updated_at_ms < record.identity.recorded_at_ms
        })
    {
        return Err(ActionEvidenceError::Unavailable);
    }
    Ok(snapshot)
}

fn read_bounded(path: &Path, limit: u64) -> Result<Vec<u8>, ActionEvidenceError> {
    let mut bytes = Vec::new();
    let mut file = PHONE_LOCKS.open_read(path).map_err(unavailable)?;
    file.file_mut()
        .map_err(unavailable)?
        .take(limit + 1)
        .read_to_end(&mut bytes)
        .map_err(unavailable)?;
    if bytes.len() as u64 > limit {
        return Err(ActionEvidenceError::Unavailable);
    }
    Ok(bytes)
}

fn snapshot_bytes(snapshot: &Snapshot) -> Result<Vec<u8>, ActionEvidenceError> {
    let bytes = serde_json::to_vec(snapshot).map_err(|_| ActionEvidenceError::Unavailable)?;
    if bytes.len() as u64 > MAX_STORE_BYTES {
        return Err(ActionEvidenceError::Unavailable);
    }
    Ok(bytes)
}

fn persist_bytes(directory: &Path, bytes: &[u8]) -> Result<(), ActionEvidenceError> {
    let seal = serde_json::to_vec(&Seal {
        v: 1,
        bytes: bytes.len() as u64,
        sha256: lower_hex(&Sha256::digest(bytes)),
    })
    .map_err(|_| ActionEvidenceError::Unavailable)?;
    replace(directory, "actions.json", bytes)?;
    replace(directory, "seal.json", &seal)
}

fn replace(directory: &Path, name: &str, bytes: &[u8]) -> Result<(), ActionEvidenceError> {
    let temporary = directory.join(format!(".action-{}", uuid::Uuid::new_v4()));
    let result = (|| -> io::Result<()> {
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&temporary)?;
        set_private_permissions(&temporary, false)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&temporary, directory.join(name))?;
        File::open(directory)?.sync_all()
    })();
    if temporary.exists() {
        // Temporary bytes are never consulted as evidence after a failure.
        let _ = fs::remove_file(temporary);
    }
    result.map_err(unavailable)
}

fn unavailable(_: io::Error) -> ActionEvidenceError {
    ActionEvidenceError::Unavailable
}

#[cfg(test)]
#[path = "evidence_tests.rs"]
#[allow(clippy::unwrap_used, reason = "test fixtures and assertions")]
mod tests;
