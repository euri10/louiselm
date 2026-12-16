//! Durable native-owner admission and no-effect fences.
//!
//! `inspect` reads the outcome for an exact identity without creating a store
//! or reserving an absent operation. `begin` only reserves: it is not Session
//! admission. A report of `fenced_no_effect` requires the living owner to have
//! independently proved no effect and excluded any outstanding native gate.

use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::hex::lower_hex;
use crate::phone_control::barrier::Barrier;
use crate::phone_control::evidence::{
    phase_evidence, receiver_barrier_state, same_identity, validate_identity,
};
use crate::phone_control::{
    ActionEvidence, ActionEvidenceError, ActionEvidenceStore, ActionIdentity, ActionOutcome,
    ActionReservation, MAX_FRAME, MAX_INTEGER, barrier::BarrierBinding,
};

#[cfg(test)]
#[path = "owner_journal_tests.rs"]
mod tests;

#[derive(Debug, Eq, PartialEq)]
pub(super) enum Begin {
    /// The owner may attempt this exact operation once.
    New,
    /// The operation was already reserved; it must not execute again.
    Existing(ActionOutcome),
}

#[derive(Debug, Eq, PartialEq)]
pub(super) enum Fence {
    /// The owner durably excluded the operation before it began.
    Fenced(String),
    /// Admission already began, so this journal cannot prove no effect.
    Uncertain,
}

/// Separate native-owner evidence, never the capture-side archive.
pub(super) struct OwnerJournal {
    store: ActionEvidenceStore,
}

pub(super) fn inspect_existing(
    path: &Path,
    identities: &[ActionIdentity],
) -> Result<Vec<Option<ActionEvidence>>, ActionEvidenceError> {
    let journal = OwnerJournal::open(path)?;
    identities
        .iter()
        .map(|identity| match journal.inspect(identity) {
            Ok(record) => Ok(Some(record)),
            // An absent report is not evidence of no effect.
            Err(ActionEvidenceError::Unavailable) => Ok(None),
            Err(error) => Err(error),
        })
        .collect()
}

// The caller holds the shared generation barrier until the archive update is durable.
pub(super) fn inspect_for_cleanup(
    path: &Path,
    identity: &ActionIdentity,
    receiver: &str,
    generation: &str,
    binding: &BarrierBinding,
) -> Result<ActionEvidence, ActionEvidenceError> {
    #[cfg(test)]
    let journal = {
        let _ = (receiver, generation, binding);
        OwnerJournal::open(path)?
    };
    #[cfg(not(test))]
    let journal = OwnerJournal::open_for_generation(path, receiver, generation, binding)?;
    journal.inspect(identity)
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum Command {
    Begin {
        v: u8,
        generation: String,
        identity: ActionIdentity,
    },
    Inspect {
        v: u8,
        identity: ActionIdentity,
    },
    InspectPhases {
        v: u8,
        identity: ActionIdentity,
    },
    Fence {
        v: u8,
        generation: String,
        identity: ActionIdentity,
        at_ms: u64,
    },
    Report {
        v: u8,
        identity: ActionIdentity,
        outcome: ActionOutcome,
        at_ms: u64,
    },
}

pub(crate) fn handle(path: &Path, input: &[u8]) -> Value {
    let mut response_version = 1;
    let result = (|| {
        let line = input.strip_suffix(b"\n").unwrap_or(input);
        if input.len() > MAX_FRAME || line.contains(&b'\n') || line.contains(&b'\r') {
            return Err(ActionEvidenceError::Malformed);
        }
        let command: Command =
            serde_json::from_slice(line).map_err(|_| ActionEvidenceError::Malformed)?;
        let (version, required) = match &command {
            Command::Begin { v, .. } | Command::Fence { v, .. } => (*v, 2),
            Command::Inspect { v, .. }
            | Command::InspectPhases { v, .. }
            | Command::Report { v, .. } => (*v, 1),
        };
        if version != required {
            return Err(ActionEvidenceError::Malformed);
        }
        response_version = version;
        match command {
            Command::Begin {
                generation,
                identity,
                ..
            } => {
                match with_generation(path, Some(&generation), |journal| journal.begin(&identity))?
                {
                    Begin::New => Ok(json!({"v":2,"type":"begun"})),
                    Begin::Existing(outcome) => {
                        Ok(json!({"v":2,"type":"existing","outcome":outcome}))
                    }
                }
            }
            Command::Inspect { identity, .. } => {
                validate_identity(&identity)?;
                let journal = OwnerJournal::open(path)?;
                let record = journal.inspect(&identity)?;
                Ok(json!({"v":1,"type":"existing","outcome":record.outcome}))
            }
            Command::InspectPhases { identity, .. } => {
                validate_identity(&identity)?;
                let journal = OwnerJournal::open(path)?;
                let record = journal.inspect(&identity)?;
                let (accepted, dispatched, completed) = phase_evidence(&record);
                Ok(
                    json!({"v":1,"type":"action_phases","outcome":record.outcome,
                    "accepted_evidence":accepted,"dispatched_evidence":dispatched,"completed_evidence":completed}),
                )
            }
            Command::Fence {
                generation,
                identity,
                at_ms,
                ..
            } => {
                match with_generation(path, Some(&generation), |journal| {
                    journal.fence(&identity, at_ms)
                })? {
                    Fence::Fenced(evidence) => {
                        Ok(json!({"v":2,"type":"fenced","evidence":evidence}))
                    }
                    Fence::Uncertain => Ok(json!({"v":2,"type":"uncertain"})),
                }
            }
            Command::Report {
                identity,
                outcome,
                at_ms,
                ..
            } => {
                with_generation(path, None, |journal| {
                    journal.report(&identity, &outcome, at_ms)
                })?;
                Ok(json!({"v":1,"type":"recorded"}))
            }
        }
    })();
    match result {
        Ok(response) => response,
        Err(error) => json!({"v":response_version,"type":"error","code":match error {
            ActionEvidenceError::Malformed => "malformed",
            ActionEvidenceError::Conflict => "conflict",
            ActionEvidenceError::Unavailable | ActionEvidenceError::Unresolved => "unavailable",
        }}),
    }
}

fn tls_directory(path: &Path) -> Result<PathBuf, ActionEvidenceError> {
    let state = path
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)
        .ok_or(ActionEvidenceError::Unavailable)?;
    Ok(state.join("louiselm/capture/tls"))
}

// A report for a retained identity still belongs in the native journal when
// the archive is unavailable. Begin and fence require both stores.
fn with_generation<T>(
    path: &Path,
    admission_generation: Option<&str>,
    operation: impl FnOnce(&OwnerJournal) -> Result<T, ActionEvidenceError>,
) -> Result<T, ActionEvidenceError> {
    let tls = tls_directory(path)?;
    let receiver = crate::TlsIdentity::existing_public_key_sha256(&tls)
        .map_err(|_| ActionEvidenceError::Unavailable)?;
    let (generation, binding) = receiver_barrier_state(
        &tls.join("phone-action-owner.json"),
        &receiver,
        super::ActionEvidenceKind::Owner,
    )?;
    if admission_generation.is_some_and(|requested| requested != generation) {
        return Err(ActionEvidenceError::Unavailable);
    }
    let barrier = Barrier::existing(&tls, &receiver, binding.clone())
        .map_err(|_| ActionEvidenceError::Unavailable)?;
    barrier
        .with_generation(&generation, || {
            let journal =
                OwnerJournal::open_for_generation(path, &receiver, &generation, &binding)?;
            if admission_generation.is_some() {
                let capture = tls.parent().ok_or(ActionEvidenceError::Unavailable)?;
                super::evidence::check_archive_under_barrier(
                    capture,
                    &receiver,
                    &generation,
                    &binding,
                )?;
                let pairing = crate::PairingRegistry::open_existing(&capture.join("pairing"))
                    .map_err(|_| ActionEvidenceError::Unavailable)?;
                if !pairing
                    .personal_send_ready(&receiver, &generation)
                    .map_err(|_| ActionEvidenceError::Unavailable)?
                {
                    return Err(ActionEvidenceError::Unavailable);
                }
            }
            operation(&journal)
        })
        .map_err(|_| ActionEvidenceError::Unavailable)?
}

impl OwnerJournal {
    fn open_for_generation(
        path: &Path,
        receiver: &str,
        generation: &str,
        binding: &BarrierBinding,
    ) -> Result<Self, ActionEvidenceError> {
        let tls = tls_directory(path)?;
        Ok(Self {
            store: ActionEvidenceStore::open_bound_under_barrier(
                path,
                &tls.join("phone-action-owner.json"),
                receiver,
                super::ActionEvidenceKind::Owner,
                generation,
                binding,
            )?,
        })
    }

    #[cfg(test)]
    pub(super) fn create_fixture(path: impl AsRef<Path>) -> Result<Self, ActionEvidenceError> {
        Ok(Self {
            store: ActionEvidenceStore::create_fixture(path)?,
        })
    }

    #[cfg(not(test))]
    pub(super) fn open(path: impl AsRef<Path>) -> Result<Self, ActionEvidenceError> {
        let path = path.as_ref();
        let tls = tls_directory(path)?;
        let receiver = crate::TlsIdentity::existing_public_key_sha256(&tls)
            .map_err(|_| ActionEvidenceError::Unavailable)?;
        Ok(Self {
            store: ActionEvidenceStore::open_bound(
                path,
                tls.join("phone-action-owner.json"),
                &receiver,
                super::ActionEvidenceKind::Owner,
            )?,
        })
    }

    #[cfg(test)]
    pub(super) fn open(path: impl AsRef<Path>) -> Result<Self, ActionEvidenceError> {
        Ok(Self {
            store: ActionEvidenceStore::open_existing(path.as_ref())?,
        })
    }

    fn inspect(&self, identity: &ActionIdentity) -> Result<ActionEvidence, ActionEvidenceError> {
        validate_identity(identity)?;
        let record = self.store.lookup(&identity.operation_id)?;
        if !same_identity(&record.identity, identity) {
            return Err(ActionEvidenceError::Conflict);
        }
        Ok(record)
    }

    pub(super) fn begin(&self, identity: &ActionIdentity) -> Result<Begin, ActionEvidenceError> {
        match self.store.reserve_owner(identity)? {
            ActionReservation::New => Ok(Begin::New),
            ActionReservation::Existing => Ok(Begin::Existing(
                self.store.lookup(&identity.operation_id)?.outcome,
            )),
        }
    }

    pub(super) fn report(
        &self,
        identity: &ActionIdentity,
        outcome: &ActionOutcome,
        at_ms: u64,
    ) -> Result<(), ActionEvidenceError> {
        self.store.report_under_barrier(identity, outcome, at_ms)
    }

    pub(super) fn fence(
        &self,
        identity: &ActionIdentity,
        at_ms: u64,
    ) -> Result<Fence, ActionEvidenceError> {
        if at_ms < identity.recorded_at_ms || at_ms > MAX_INTEGER {
            return Err(ActionEvidenceError::Malformed);
        }
        match self.store.reserve_owner(identity)? {
            ActionReservation::Existing => {
                match self.store.lookup(&identity.operation_id)?.outcome {
                    ActionOutcome::FencedNoEffect { evidence } => Ok(Fence::Fenced(evidence)),
                    _ => Ok(Fence::Uncertain),
                }
            }
            ActionReservation::New => {
                // Reservation wins against every late begin before this report is written.
                let mut binding = identity.clone();
                binding.recorded_at_ms = 0;
                let bytes =
                    serde_json::to_vec(&binding).map_err(|_| ActionEvidenceError::Unavailable)?;
                let mut digest = Sha256::new();
                digest.update(b"louiselm-phone-owner-fence-v1\0");
                digest.update(bytes);
                let evidence = lower_hex(&digest.finalize());
                self.store.report_under_barrier(
                    identity,
                    &ActionOutcome::FencedNoEffect {
                        evidence: evidence.clone(),
                    },
                    at_ms,
                )?;
                Ok(Fence::Fenced(evidence))
            }
        }
    }
}
