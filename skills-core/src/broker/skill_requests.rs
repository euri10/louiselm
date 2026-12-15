//! Broker-owned request identity, durable outcomes and recoverable projection intent.

use super::attention::{
    AttentionCondition, AttentionReason, AttentionSubject, Outbox, ProjectionChange, RunLifecycle,
    RunState,
};
use super::{BrokerError, corrupt, lock, read_record, sync_directory, write_new_record};
use crate::{
    Digest,
    skill_request::{
        ApprovedSkillRequests, PendingProfile, ProfileCandidate, SkillRequest, SkillRequestOutcome,
        SkillRequestStatus, SkillSubject,
    },
};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Mutex,
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Binding {
    pub session_id: String,
    pub run_id: String,
    pub envelope_revision: u64,
    pub controller_uid: u32,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Record {
    pub binding: Binding,
    pub request: SkillRequest,
    pub operation_id: String,
    pub created_at_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    profile_digest: Option<String>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SigningReservation {
    operation_id: String,
    sources: Vec<String>,
}

impl SigningReservation {
    fn valid(&self) -> bool {
        super::attention::canonical_uuid(&self.operation_id)
            && self.sources.len() <= 32
            && self.sources.windows(2).all(|pair| pair[0] < pair[1])
            && self.sources.iter().all(|source| {
                source != &self.operation_id && super::attention::canonical_uuid(source)
            })
    }
}

impl Record {
    pub(super) fn subject(&self) -> AttentionSubject {
        match self.request.subject {
            SkillSubject::Session => AttentionSubject::Session(self.binding.session_id.clone()),
            SkillSubject::Run => AttentionSubject::Run(self.binding.run_id.clone()),
            SkillSubject::Supply => {
                AttentionSubject::Supply(self.binding.controller_uid.to_string())
            }
        }
    }

    fn condition(&self) -> AttentionCondition {
        AttentionCondition {
            linked_run_id: None,
            subject: self.subject(),
            operation_id: self.operation_id.clone(),
            created_at_ms: self.created_at_ms,
            reason: AttentionReason::SkillApprovalPending,
        }
    }

    fn valid(&self) -> bool {
        self.request.valid()
            && self.profile_digest.as_ref().is_none_or(|digest| {
                self.request.subject == SkillSubject::Supply
                    && self.request.packages.contains(digest)
            })
            && self.created_at_ms > 0
            && self.binding.controller_uid != 0
            && super::is_record_identifier(&self.binding.session_id)
            && super::is_record_identifier(&self.binding.run_id)
            && super::attention::canonical_uuid(&self.operation_id)
            && (self.request.subject != SkillSubject::Run
                || super::attention::canonical_uuid(&self.binding.run_id))
    }
}

pub(super) struct SkillRequests {
    root: PathBuf,
    writing: Mutex<()>,
}

impl SkillRequests {
    pub(super) fn open(root: &Path) -> Result<Self, BrokerError> {
        for directory in [
            "requests",
            "outcomes",
            "ended",
            "runs",
            "admissions",
            "signing",
        ] {
            fs::create_dir_all(root.join(directory)).map_err(BrokerError::Storage)?;
        }
        let profiles = root.join("profiles");
        fs::DirBuilder::new()
            .mode(0o700)
            .recursive(true)
            .create(&profiles)
            .map_err(BrokerError::Storage)?;
        let metadata = fs::symlink_metadata(&profiles).map_err(BrokerError::Storage)?;
        if !metadata.is_dir()
            || metadata.uid() != rustix::process::geteuid().as_raw()
            || metadata.mode() & 0o777 != 0o700
        {
            return Err(corrupt("invalid private profile directory"));
        }
        sync_directory(root)?;
        if let Some(parent) = root.parent() {
            sync_directory(parent)?;
        }
        Ok(Self {
            root: root.into(),
            writing: Mutex::new(()),
        })
    }

    pub(super) fn accept(
        &self,
        binding: &Binding,
        request: &SkillRequest,
        profile: Option<&ProfileCandidate>,
        permission: Option<&ApprovedSkillRequests>,
        now_ms: u64,
        outbox: &Outbox,
    ) -> Result<SkillRequestStatus, BrokerError> {
        let clock = std::time::Instant::now();
        let _guard = lock(&self.writing);
        let current = || {
            now_ms.saturating_add(u64::try_from(clock.elapsed().as_millis()).unwrap_or(u64::MAX))
        };
        let grant = permission
            .filter(|grant| grant.permits(request, current()))
            .ok_or(BrokerError::InvalidGrant)?;
        let profile_digest = profile
            .map(|value| {
                value
                    .requested_package(request)
                    .ok_or(BrokerError::InvalidGrant)
            })
            .transpose()?;
        let path = self.request_path(&binding.session_id, &request.request_id);
        if let Some(record) = read_record::<Record>(&path)? {
            if !record.valid()
                || record.binding != *binding
                || record.request != *request
                || record.profile_digest != profile_digest
            {
                return Err(BrokerError::RequestMismatch);
            }
            sync_file(&path)?;
            if let Some(expected) = profile
                && self.result(&record)?.outcome == SkillRequestOutcome::Pending
                && self.read_profile(&record)? != *expected
            {
                return Err(BrokerError::RequestMismatch);
            }
            if !grant.valid(current()) {
                return Err(BrokerError::InvalidGrant);
            }
            self.project(&record, outbox)?;
            return self.result(&record);
        }
        let record = Record {
            binding: binding.clone(),
            request: request.clone(),
            operation_id: operation_uuid()?,
            created_at_ms: now_ms,
            profile_digest,
        };
        if !record.valid()
            || self.ended(&AttentionSubject::Session(binding.session_id.clone()))?
            || self.ended(&record.subject())?
            || self.records()?.len() >= 4096
        {
            return Err(BrokerError::InvalidGrant);
        }
        if request.subject == SkillSubject::Run {
            let observed: RunLifecycle =
                read_record(&self.run_path(&binding.run_id))?.ok_or(BrokerError::InvalidGrant)?;
            if observed.run_id != binding.run_id
                || observed.revision == 0
                || observed.state == RunState::Disposed
            {
                return Err(BrokerError::InvalidGrant);
            }
        }
        // Until the request is published, a crashed write is only an orphan.
        if let Some(profile) = profile {
            let directory = self.root.join("profiles");
            let mut file = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(directory.join(&record.operation_id))
                .map_err(BrokerError::Storage)?;
            file.write_all(profile.0.as_bytes())
                .and_then(|()| file.sync_all())
                .map_err(BrokerError::Storage)?;
            sync_directory(&directory)?;
        }
        if !grant.valid(current()) {
            return Err(BrokerError::InvalidGrant);
        }
        super::publish_record(&self.root, &path, &record)?;
        self.project(&record, outbox)?;
        self.result(&record)
    }

    pub(super) fn finish(
        &self,
        operator_uid: u32,
        operation_id: &str,
        outcome: SkillRequestOutcome,
        outbox: &Outbox,
    ) -> Result<SkillRequestStatus, BrokerError> {
        let _guard = lock(&self.writing);
        let record = self.record(operation_id)?;
        if operator_uid != record.binding.controller_uid
            || !matches!(
                outcome,
                SkillRequestOutcome::Rejected | SkillRequestOutcome::Cancelled
            )
        {
            return Err(BrokerError::ControllerMismatch);
        }
        self.finish_pending(&record, outcome)?;
        self.project(&record, outbox)?;
        self.result(&record)
    }

    pub(super) fn reserve_signing(
        &self,
        operator_uid: u32,
        operation_id: &str,
        sources: &[String],
        admission_source: Option<&super::admission_source::AdmissionSource>,
    ) -> Result<SkillRequestStatus, BrokerError> {
        let _guard = lock(&self.writing);
        let record = self.record(operation_id)?;
        if operator_uid != record.binding.controller_uid {
            return Err(BrokerError::ControllerMismatch);
        }
        let reservation = SigningReservation {
            operation_id: operation_id.into(),
            sources: sources.to_vec(),
        };
        if !reservation.valid()
            || (!sources.is_empty() && record.request.subject != SkillSubject::Supply)
            || self.result(&record)?.outcome != SkillRequestOutcome::Pending
            || self.ended(&record.subject())?
            || self.signing(&record)?.is_some()
        {
            return Err(BrokerError::RequestMismatch);
        }
        if record.profile_digest.is_some() {
            self.read_profile(&record)?;
        }
        if let Some(source) = admission_source {
            if source.operator_uid != operator_uid {
                return Err(BrokerError::ControllerMismatch);
            }
            if source
                .verify(&record.operation_id, &record.request)?
                .is_some()
            {
                return Err(BrokerError::RequestMismatch);
            }
        }
        for operation in sources {
            let source = self.record(operation)?;
            if source.binding.controller_uid != operator_uid
                || source.request.subject != SkillSubject::Supply
                || self.result(&source)?.outcome != SkillRequestOutcome::Pending
                || self.signing(&source)?.is_some()
            {
                return Err(BrokerError::RequestMismatch);
            }
            if source.profile_digest.is_some() {
                self.read_profile(&source)?;
            }
            if let Some(admission_source) = admission_source
                && admission_source
                    .verify(&source.operation_id, &source.request)?
                    .is_some()
            {
                return Err(BrokerError::RequestMismatch);
            }
        }
        // Publish the complete source set atomically. A lost reply or uncertain
        // directory sync cannot authorize a second attempt after restart.
        super::publish_record(
            &self.root,
            &self.signing_path(&record.operation_id),
            &reservation,
        )?;
        self.result(&record)
    }

    pub(super) fn profile(
        &self,
        operator_uid: u32,
        operation_id: &str,
    ) -> Result<PendingProfile, BrokerError> {
        let _guard = lock(&self.writing);
        let record = self.record(operation_id)?;
        if operator_uid != record.binding.controller_uid {
            return Err(BrokerError::ControllerMismatch);
        }
        let status = self.result(&record)?;
        if status.outcome != SkillRequestOutcome::Pending {
            return Err(BrokerError::RequestMismatch);
        }
        Ok(PendingProfile {
            status,
            profile: self.read_profile(&record)?,
        })
    }

    fn read_profile(&self, record: &Record) -> Result<ProfileCandidate, BrokerError> {
        use rustix::fs::OFlags;
        let expected = record
            .profile_digest
            .as_ref()
            .ok_or(BrokerError::RequestMismatch)?;
        let file = fs::OpenOptions::new()
            .read(true)
            .custom_flags((OFlags::NOFOLLOW | OFlags::NONBLOCK).bits().cast_signed())
            .open(self.root.join("profiles").join(&record.operation_id))
            .map_err(BrokerError::Storage)?;
        let metadata = file.metadata().map_err(BrokerError::Storage)?;
        if !metadata.is_file()
            || metadata.nlink() != 1
            || metadata.uid() != rustix::process::geteuid().as_raw()
            || metadata.mode() & 0o777 != 0o600
        {
            return Err(BrokerError::RequestMismatch);
        }
        let mut text = String::new();
        file.take(crate::inspect::MAX_PROFILE_BYTES as u64 + 1)
            .read_to_string(&mut text)
            .map_err(BrokerError::Storage)?;
        let candidate = ProfileCandidate(text);
        if candidate
            .package()
            .is_none_or(|digest| digest.to_string() != *expected)
        {
            return Err(BrokerError::RequestMismatch);
        }
        Ok(candidate)
    }

    pub(super) fn inspect_signing(
        &self,
        operator_uid: u32,
        operation_id: &str,
        sources: &[String],
    ) -> Result<SkillRequestStatus, BrokerError> {
        let _guard = lock(&self.writing);
        let record = self.record(operation_id)?;
        if operator_uid != record.binding.controller_uid {
            return Err(BrokerError::ControllerMismatch);
        }
        match self.signing(&record)? {
            Some(reservation)
                if reservation.operation_id == operation_id && reservation.sources == sources =>
            {
                self.result(&record)
            }
            // Older signed operations may predate reservations; they cannot
            // acquire a new source set during recovery.
            None if sources.is_empty() => self.result(&record),
            _ => Err(BrokerError::RequestMismatch),
        }
    }

    pub(super) fn status(&self, operation_id: &str) -> Result<SkillRequestStatus, BrokerError> {
        let _guard = lock(&self.writing);
        self.result(&self.record(operation_id)?)
    }

    pub(super) fn inspect(
        &self,
        operator_uid: u32,
        operation_id: &str,
    ) -> Result<SkillRequestStatus, BrokerError> {
        let _guard = lock(&self.writing);
        let record = self.record(operation_id)?;
        if operator_uid != record.binding.controller_uid {
            return Err(BrokerError::ControllerMismatch);
        }
        self.result(&record)
    }

    pub(super) fn contains(
        &self,
        binding: &Binding,
        request: &SkillRequest,
    ) -> Result<bool, BrokerError> {
        let _guard = lock(&self.writing);
        match read_record::<Record>(&self.request_path(&binding.session_id, &request.request_id))? {
            Some(prior)
                if prior.valid() && prior.binding == *binding && prior.request == *request =>
            {
                Ok(true)
            }
            Some(_) => Err(BrokerError::RequestMismatch),
            None => Ok(false),
        }
    }

    pub(super) fn records(&self) -> Result<Vec<Record>, BrokerError> {
        let entries = fs::read_dir(self.root.join("requests"))
            .map_err(BrokerError::Storage)?
            .take(4097)
            .collect::<Result<Vec<_>, _>>()
            .map_err(BrokerError::Storage)?;
        if entries.len() > 4096 {
            return Err(corrupt("skill request bound exceeded"));
        }
        // A broker can exit after publishing a complete request but before
        // syncing its name. Confirm the scanned entries before replay or use.
        sync_directory(&self.root.join("requests"))?;
        entries
            .into_iter()
            .map(|entry| {
                let record: Record =
                    read_record(&entry.path())?.ok_or(BrokerError::InvalidGrant)?;
                if !record.valid()
                    || entry.path()
                        != self.request_path(&record.binding.session_id, &record.request.request_id)
                {
                    return Err(corrupt("skill request binding changed"));
                }
                Ok(record)
            })
            .collect()
    }

    fn record(&self, operation_id: &str) -> Result<Record, BrokerError> {
        self.records()?
            .into_iter()
            .find(|record| record.operation_id == operation_id)
            .ok_or(BrokerError::InvalidGrant)
    }

    fn result(&self, record: &Record) -> Result<SkillRequestStatus, BrokerError> {
        let path = self.outcome_path(&record.operation_id);
        let outcome = match read_record(&path)? {
            Some(SkillRequestOutcome::Pending) => return Err(BrokerError::InvalidGrant),
            Some(outcome) => {
                sync_file(&path)?;
                outcome
            }
            None => SkillRequestOutcome::Pending,
        };
        Ok(SkillRequestStatus {
            request_id: record.request.request_id.clone(),
            operation_id: record.operation_id.clone(),
            subject: record.request.subject,
            session_id: record.binding.session_id.clone(),
            run_id: record.binding.run_id.clone(),
            outcome,
            packages: record.request.packages.clone(),
            agents: record.request.agents.clone(),
            admission: if matches!(
                outcome,
                SkillRequestOutcome::Approved | SkillRequestOutcome::Superseded
            ) {
                let path = self.root.join("admissions").join(&record.operation_id);
                let digest: String = read_record(&path)?.ok_or(BrokerError::InvalidGrant)?;
                if Digest::parse(&digest).is_err() {
                    return Err(BrokerError::InvalidGrant);
                }
                sync_file(&path)?;
                Some(digest)
            } else {
                None
            },
        })
    }

    pub(super) fn resolve(
        &self,
        record: &Record,
        source: &super::admission_source::AdmissionSource,
        outbox: &Outbox,
    ) -> Result<(), BrokerError> {
        let _guard = lock(&self.writing);
        if self.result(record)?.outcome != SkillRequestOutcome::Pending {
            return self.project(record, outbox);
        }
        let reservation = self.signing(record)?;
        let target = match &reservation {
            Some(reservation) if reservation.operation_id != record.operation_id => {
                let target = self.record(&reservation.operation_id)?;
                if target.binding.controller_uid != record.binding.controller_uid
                    || target.request.subject != SkillSubject::Supply
                    || record.request.subject != SkillSubject::Supply
                {
                    return Err(BrokerError::RequestMismatch);
                }
                target
            }
            _ => record.clone(),
        };
        if let Some(generation) = source.verify(&target.operation_id, &target.request)? {
            if target.operation_id == record.operation_id {
                self.admit_result(record, &generation, SkillRequestOutcome::Approved)?;
            } else {
                let target_status = self.result(&target)?;
                if target_status.outcome == SkillRequestOutcome::Pending {
                    self.admit_result(&target, &generation, SkillRequestOutcome::Approved)?;
                    self.project(&target, outbox)?;
                } else if target_status.outcome != SkillRequestOutcome::Approved
                    || target_status.admission.as_deref() != Some(generation.as_str())
                {
                    return Err(BrokerError::RequestMismatch);
                }
                self.admit_result(record, &generation, SkillRequestOutcome::Superseded)?;
            }
        } else if self.ended(&record.subject())? && reservation.is_none() {
            self.finish_record(record, SkillRequestOutcome::Cancelled)?;
        }
        self.project(record, outbox)
    }

    fn admit_result(
        &self,
        record: &Record,
        generation: &str,
        outcome: SkillRequestOutcome,
    ) -> Result<(), BrokerError> {
        let path = self.root.join("admissions").join(&record.operation_id);
        match read_record::<String>(&path)? {
            Some(prior) if prior == generation => sync_file(&path)?,
            Some(_) => return Err(BrokerError::RequestMismatch),
            None => super::publish_record(&self.root, &path, &generation)?,
        }
        self.finish_record(record, outcome)
    }

    fn finish_pending(
        &self,
        record: &Record,
        outcome: SkillRequestOutcome,
    ) -> Result<(), BrokerError> {
        if self.result(record)?.outcome != SkillRequestOutcome::Pending {
            return self.finish_record(record, outcome);
        }
        if self.signing(record)?.is_some() {
            return Ok(());
        }
        let source =
            super::admission_source::AdmissionSource::installed().map_err(BrokerError::Storage)?;
        if let Some(source) = source {
            if source.operator_uid != record.binding.controller_uid {
                return Err(BrokerError::ControllerMismatch);
            }
            if let Some(generation) = source.verify(&record.operation_id, &record.request)? {
                return self.admit_result(record, &generation, SkillRequestOutcome::Approved);
            }
        }
        self.finish_record(record, outcome)
    }

    fn signing(&self, record: &Record) -> Result<Option<SigningReservation>, BrokerError> {
        // ponytail: bounded linear scan; add a durable index if request volume warrants it.
        let entries = fs::read_dir(self.root.join("signing"))
            .map_err(BrokerError::Storage)?
            .take(4097)
            .collect::<Result<Vec<_>, _>>()
            .map_err(BrokerError::Storage)?;
        if entries.len() > 4096 {
            return Err(corrupt("signing reservation bound exceeded"));
        }
        let mut found = None;
        for entry in entries {
            let reservation: SigningReservation =
                read_record(&entry.path())?.ok_or(BrokerError::InvalidGrant)?;
            if !reservation.valid() || entry.path() != self.signing_path(&reservation.operation_id)
            {
                return Err(BrokerError::RequestMismatch);
            }
            if reservation.operation_id == record.operation_id
                || reservation.sources.contains(&record.operation_id)
            {
                if found.is_some() {
                    return Err(BrokerError::RequestMismatch);
                }
                sync_file(&entry.path())?;
                found = Some(reservation);
            }
        }
        Ok(found)
    }

    fn finish_record(
        &self,
        record: &Record,
        outcome: SkillRequestOutcome,
    ) -> Result<(), BrokerError> {
        let path = self.outcome_path(&record.operation_id);
        if let Some(prior) = read_record::<SkillRequestOutcome>(&path)? {
            if prior != outcome {
                return Err(BrokerError::RequestMismatch);
            }
            return sync_file(&path);
        }
        super::publish_record(&self.root, &path, &outcome)
    }

    fn project(&self, record: &Record, outbox: &Outbox) -> Result<(), BrokerError> {
        let terminal = self.result(record)?.outcome != SkillRequestOutcome::Pending;
        if terminal && record.profile_digest.is_some() {
            let directory = self.root.join("profiles");
            match fs::remove_file(directory.join(&record.operation_id)) {
                Ok(()) => sync_directory(&directory)?,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(BrokerError::Storage(error)),
            }
        }
        // Immutable intent precedes either projection; replay always preserves ordering.
        outbox.enqueue(
            &format!("skill-pending-{}", record.operation_id),
            ProjectionChange::Upsert(record.condition()),
        )?;
        if terminal {
            outbox.enqueue(
                &format!("skill-finished-{}", record.operation_id),
                ProjectionChange::Clear(record.condition()),
            )?;
        }
        Ok(())
    }

    pub(super) fn end_subject(
        &self,
        subject: &AttentionSubject,
        outbox: &Outbox,
    ) -> Result<(), BrokerError> {
        let _guard = lock(&self.writing);
        self.end_locked(subject, outbox)
    }

    pub(super) fn terminal_receipt<T>(
        &self,
        subject: &AttentionSubject,
        outbox: &Outbox,
        append: impl FnOnce() -> Result<T, BrokerError>,
    ) -> Result<T, BrokerError> {
        // Receipt publication and request cancellation share approval's lock.
        // A verified terminal receipt can never become durable between the
        // approval end-check and its terminal outcome publication.
        let _guard = lock(&self.writing);
        let acknowledgement = append()?;
        self.end_locked(subject, outbox)?;
        Ok(acknowledgement)
    }

    fn end_locked(&self, subject: &AttentionSubject, outbox: &Outbox) -> Result<(), BrokerError> {
        if matches!(subject, AttentionSubject::Supply(_)) {
            return Err(BrokerError::InvalidGrant);
        }
        let path = self.ended_path(subject);
        match read_record::<AttentionSubject>(&path)? {
            Some(prior) if prior == *subject => sync_file(&path)?,
            Some(_) => return Err(BrokerError::InvalidGrant),
            None => write_new_record(&path, subject)?,
        }
        for record in self
            .records()?
            .iter()
            .filter(|record| record.subject() == *subject)
        {
            if self.result(record)?.outcome == SkillRequestOutcome::Pending {
                self.finish_pending(record, SkillRequestOutcome::Cancelled)?;
            }
            self.project(record, outbox)?;
        }
        Ok(())
    }

    fn ended(&self, subject: &AttentionSubject) -> Result<bool, BrokerError> {
        if matches!(subject, AttentionSubject::Supply(_)) {
            return Ok(false);
        }
        match read_record::<AttentionSubject>(&self.ended_path(subject))? {
            Some(prior) if prior == *subject => Ok(true),
            Some(_) => Err(BrokerError::InvalidGrant),
            None => Ok(false),
        }
    }

    pub(super) fn reconcile(&self, outbox: &Outbox) -> Result<(), BrokerError> {
        let _guard = lock(&self.writing);
        let records = self.records()?;
        let directory = self.root.join("profiles");
        let retained: std::collections::BTreeSet<_> = records
            .iter()
            .filter(|record| record.profile_digest.is_some())
            .map(|record| directory.join(&record.operation_id))
            .collect();
        // A crash before atomic request publication leaves no binding or intent.
        for entry in fs::read_dir(&directory).map_err(BrokerError::Storage)? {
            let path = entry.map_err(BrokerError::Storage)?.path();
            if !retained.contains(&path) {
                fs::remove_file(path).map_err(BrokerError::Storage)?;
            }
        }
        sync_directory(&directory)?;
        for record in records {
            if let AttentionSubject::Run(id) = record.subject() {
                let observed: Option<RunLifecycle> = read_record(&self.run_path(&id))?;
                if observed.is_some_and(|fact| {
                    fact.run_id == id && fact.revision > 0 && fact.state == RunState::Disposed
                }) {
                    self.end_locked(&AttentionSubject::Run(id), outbox)?;
                }
            }
            if self.ended(&record.subject())?
                && self.result(&record)?.outcome == SkillRequestOutcome::Pending
            {
                self.finish_pending(&record, SkillRequestOutcome::Cancelled)?;
            }
            self.project(&record, outbox)?;
        }
        Ok(())
    }

    pub(super) fn observe_run(
        &self,
        observed: &RunLifecycle,
        outbox: &Outbox,
    ) -> Result<(), BrokerError> {
        if !super::attention::canonical_uuid(&observed.run_id) || observed.revision == 0 {
            return Err(BrokerError::InvalidGrant);
        }
        let _guard = lock(&self.writing);
        let path = self.run_path(&observed.run_id);
        if let Some(prior) = read_record::<RunLifecycle>(&path)?
            && (prior.run_id != observed.run_id
                || observed.revision < prior.revision
                || (observed.revision == prior.revision && *observed != prior)
                || (prior.state == RunState::Disposed && observed.state != RunState::Disposed))
        {
            return Err(BrokerError::RequestMismatch);
        }
        let mut temporary = tempfile::NamedTempFile::new_in(self.root.join("runs"))
            .map_err(BrokerError::Storage)?;
        serde_json::to_writer(temporary.as_file_mut(), observed)
            .map_err(|_| BrokerError::InvalidGrant)?;
        temporary
            .as_file()
            .sync_all()
            .map_err(BrokerError::Storage)?;
        temporary
            .persist(&path)
            .map_err(|error| BrokerError::Storage(error.error))?;
        sync_directory(&self.root.join("runs"))?;
        if observed.state == RunState::Disposed {
            self.end_locked(&AttentionSubject::Run(observed.run_id.clone()), outbox)?;
        }
        Ok(())
    }

    fn request_path(&self, session: &str, request: &str) -> PathBuf {
        self.root.join("requests").join(format!(
            "{}.json",
            Digest::of(format!("{session}\0{request}").as_bytes()).hex()
        ))
    }
    fn outcome_path(&self, operation: &str) -> PathBuf {
        self.root.join("outcomes").join(format!("{operation}.json"))
    }
    fn signing_path(&self, operation: &str) -> PathBuf {
        self.root.join("signing").join(format!("{operation}.json"))
    }
    fn run_path(&self, run: &str) -> PathBuf {
        self.root.join("runs").join(format!("{run}.json"))
    }
    fn ended_path(&self, subject: &AttentionSubject) -> PathBuf {
        let (kind, id) = subject.parts();
        let identity = format!("{kind}:{id}");
        self.root
            .join("ended")
            .join(format!("{}.json", Digest::of(identity.as_bytes()).hex()))
    }
}

fn sync_file(path: &Path) -> Result<(), BrokerError> {
    fs::File::open(path)
        .and_then(|file| file.sync_all())
        .map_err(BrokerError::Storage)?;
    sync_directory(path.parent().ok_or(BrokerError::InvalidGrant)?)
}

fn operation_uuid() -> Result<String, BrokerError> {
    let mut bytes = [0_u8; 16];
    let mut offset = 0;
    while offset < bytes.len() {
        let count =
            rustix::rand::getrandom(&mut bytes[offset..], rustix::rand::GetRandomFlags::empty())
                .map_err(|error| BrokerError::Storage(error.into()))?;
        if count == 0 {
            return Err(BrokerError::InvalidGrant);
        }
        offset += count;
    }
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    let hex = format!("{:032x}", u128::from_be_bytes(bytes));
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    ))
}

#[cfg(test)]
#[path = "skill_request_tests.rs"]
mod tests;
