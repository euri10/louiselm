//! Signed operation linkage and non-mutating evidence verification.

use super::{
    AdmissionError, AdmissionRequest, GenerationRecord, Store, admit_inner, verify_record,
};
use crate::{
    Digest, Policy,
    dossier::{Dossier, DossierRequest, ReviewDepth},
    generation::{GenerationState, Member},
    inspect::PackageKind,
    trust::{TrustError, TrustStore, persistence::LockedTrust},
};
use std::{fs, path::Path};

/// Validates a linked ceremony, orders it with the broker, then revalidates and signs.
/// The reservation callback must durably order all linked requests against their
/// terminal outcomes, and must not grant a second attempt after an uncertain reply.
/// Existing signed evidence is recovered without calling the reservation callback.
/// New profile Admissions require the operator-reviewed Dossier digest; an
/// already signed retry may omit it. A sole Operator profile request carries
/// the verified predecessor's Skill members unchanged. Explicit batches supply
/// their entire membership and must preserve existing Skills and scopes.
/// # Errors
/// Refuses stale review, unavailable reservation, signing and persistence failures.
pub fn admit_linked(
    store: &Store,
    policy: &Policy,
    request: &AdmissionRequest<'_>,
    operation: &str,
    reviewed_profile: Option<&Digest>,
    reserve: &dyn Fn() -> Result<(), AdmissionError>,
) -> Result<GenerationRecord, AdmissionError> {
    if !crate::broker::attention::canonical_uuid(operation) {
        return Err(AdmissionError::Chain("invalid approval operation".into()));
    }
    admit_inner(
        store,
        policy,
        request,
        Some(operation),
        None,
        reviewed_profile,
        Some(reserve),
    )
}

/// Independently verifies exact signed Admission and confirms its durability.
/// Opens existing files read-only under a shared trust lock. Never creates files,
/// repairs activation, signs, witnesses, activates or changes an Instruction view.
/// A signed `PendingWitness` record is sufficient; this is not a usability claim.
/// # Errors
/// Refuses unsettled recovery, unknown trust, mismatched scope/bytes, invalid
/// signatures, missing approval registration or unconfirmed persistence.
pub fn verify_linked(
    store: &Store,
    policy: &Policy,
    domain: &str,
    operation: &str,
    packages: &[String],
    agents: &[String],
) -> Result<Option<String>, AdmissionError> {
    verify_linked_with(store, policy, domain, operation, packages, agents, &|_| {
        Ok(())
    })
}

pub(crate) fn verify_linked_with(
    store: &Store,
    policy: &Policy,
    domain: &str,
    operation: &str,
    packages: &[String],
    agents: &[String],
    check_tree: &dyn Fn(&Digest) -> Result<(), AdmissionError>,
) -> Result<Option<String>, AdmissionError> {
    if !crate::broker::attention::canonical_uuid(operation)
        || !(crate::skill_request::SkillRequest {
            request_id: "admission".into(),
            subject: crate::skill_request::SkillSubject::Session,
            packages: packages.to_vec(),
            agents: agents.to_vec(),
        })
        .valid()
    {
        return Err(AdmissionError::Chain(
            "invalid linked Admission scope".into(),
        ));
    }
    let locked = LockedTrust::read_only(store)?;
    if store
        .root()
        .join("activation.pending.json")
        .try_exists()
        .map_err(|source| io_error(store.root(), source))?
    {
        return Err(AdmissionError::Chain("activation recovery required".into()));
    }
    let trust = locked.load()?.ok_or(TrustError::NotBootstrapped)?;
    if trust.trust_domain != domain {
        return Err(AdmissionError::Chain(
            "Admission trust domain mismatch".into(),
        ));
    }
    let Some(record) = find(store, operation)? else {
        locked.confirm()?;
        return Ok(None);
    };
    verify_record(store, &record, &trust)?;
    let payload = &record.payload;
    if !trust.approved_admissions.contains(&record.generation)
        || payload.policy_digest != policy.digest().to_string()
    {
        return Err(mismatch());
    }
    let mut profile = None;
    for member in &payload.members {
        let digest = Digest::parse(&member.package_digest)?;
        check_tree(&digest)?;
        if !store.verify(&digest, policy)?.is_intact() {
            return Err(AdmissionError::Chain(
                "Admission package bytes changed".into(),
            ));
        }
        if PackageKind::of(&store.open_package(&digest, policy)?.manifest)
            == PackageKind::OperatorProfile
            && profile.replace(member).is_some()
        {
            return Err(AdmissionError::ProfileTwice);
        }
    }

    let profile_only = profile.is_some_and(|member| {
        packages == std::slice::from_ref(&member.package_digest) && member.agents == agents
    });
    if !profile_only
        && (payload.profile_update.is_some()
            || payload.member_digests() != packages
            || payload.members.iter().any(|member| member.agents != agents))
    {
        return Err(mismatch());
    }
    if let Some(member) = profile {
        let base = predecessor(store, &record)?;
        if let Some(base) = &base {
            check_base(base, &trust)?;
            for prior in &base.payload.members {
                check_tree(&Digest::parse(&prior.package_digest)?)?;
            }
        }
        verify_profile_update(store, policy, &record, member, base.as_ref(), profile_only)?;
    }
    confirm_record(store, &record)?;
    locked.confirm()?;
    Ok(Some(record.generation))
}

fn mismatch() -> AdmissionError {
    AdmissionError::Chain("Admission approval or scope mismatch".into())
}

// verify_record has already authenticated this exact link and the full chain.
pub(super) fn predecessor(
    store: &Store,
    record: &GenerationRecord,
) -> Result<Option<GenerationRecord>, AdmissionError> {
    record
        .payload
        .predecessor
        .as_deref()
        .map(|id| super::load_unlocked(store, &Digest::parse(id)?))
        .transpose()
}

pub(super) fn check_base(
    base: &GenerationRecord,
    trust: &TrustStore,
) -> Result<(), AdmissionError> {
    if !matches!(
        base.state,
        GenerationState::Current | GenerationState::Superseded
    ) || base.witness.is_none()
        || base.payload.schema != crate::generation::GENERATION_SCHEMA
        || !trust.approved_admissions.contains(&base.generation)
    {
        return Err(AdmissionError::Chain(
            "unverified profile update predecessor".into(),
        ));
    }
    Ok(())
}

// profile_in_generation has verified every package and identified the sole profile.
pub(super) fn skills<'a>(
    base: &'a GenerationRecord,
    profile: Option<&Digest>,
) -> impl Iterator<Item = &'a Member> + use<'a> {
    let profile = profile.map(ToString::to_string);
    base.payload
        .members
        .iter()
        .filter(move |m| Some(&m.package_digest) != profile.as_ref())
}

fn verify_profile_update(
    store: &Store,
    policy: &Policy,
    record: &GenerationRecord,
    member: &Member,
    base: Option<&GenerationRecord>,
    profile_only: bool,
) -> Result<(), AdmissionError> {
    let old = super::profile_in_generation(store, policy, base)?;
    let digest = Digest::parse(&member.package_digest)?;
    let depth = ReviewDepth::parse(&member.review_depth).ok_or_else(mismatch)?;
    let mut review = DossierRequest::new(&digest).with_review_depth(depth);
    if let Some(old) = &old {
        review = review.against(old);
    }
    let mut dossier = Dossier::build_portable(store, policy, &review)?;
    dossier
        .base_generation
        .clone_from(&record.payload.predecessor);
    if !dossier.reviewable() || member.dossier_digest != dossier.portable_digest().to_string() {
        return Err(AdmissionError::ProfileReviewChanged);
    }
    let payload = &record.payload;
    let carried = base.into_iter().flat_map(|base| skills(base, old.as_ref()));
    if !profile_only {
        // Explicit batches re-review every requested member. They may add a
        // Skill, but must preserve each prior package and its literal scope.
        for prior in carried {
            if !payload
                .members
                .iter()
                .any(|m| m.package_digest == prior.package_digest && m.agents == prior.agents)
            {
                return Err(AdmissionError::ProfileWouldChangeSkills);
            }
        }
        return Ok(());
    }
    let expected = (payload.members.len() > 1).then_some(&member.package_digest);
    if base.is_some_and(|base| base.payload.policy_digest != payload.policy_digest)
        || payload.profile_update.as_ref() != expected
        || !payload
            .members
            .windows(2)
            .all(|pair| pair[0].package_digest < pair[1].package_digest)
        || !payload
            .members
            .iter()
            .filter(|m| m.package_digest != member.package_digest)
            .eq(carried)
    {
        return Err(AdmissionError::ProfileWouldChangeSkills);
    }
    Ok(())
}

/// Reads the verified package members of one stored Generation without writing.
///
/// Same read-only shared trust lock as [`verify_linked`]: never creates files,
/// repairs activation or changes an Instruction view. The broker uses it to
/// decide which live Sessions a skill quarantine reaches.
/// # Errors
/// Refuses unsettled recovery, unknown trust or domain, an absent, malformed or
/// unverifiable record, or unreadable storage.
pub fn linked_generation_members(
    store: &Store,
    domain: &str,
    generation: &Digest,
) -> Result<Vec<String>, AdmissionError> {
    Ok(verified_generation(store, domain, generation)?
        .payload
        .member_digests())
}

pub(crate) fn verified_generation(
    store: &Store,
    domain: &str,
    generation: &Digest,
) -> Result<GenerationRecord, AdmissionError> {
    let locked = LockedTrust::read_only(store)?;
    if store
        .root()
        .join("activation.pending.json")
        .try_exists()
        .map_err(|source| io_error(store.root(), source))?
    {
        return Err(AdmissionError::Chain("activation recovery required".into()));
    }
    let trust = locked.load()?.ok_or(TrustError::NotBootstrapped)?;
    if trust.trust_domain != domain {
        return Err(AdmissionError::Chain(
            "Admission trust domain mismatch".into(),
        ));
    }
    let record = super::load_unlocked(store, generation)?;
    verify_record(store, &record, &trust)?;
    locked.confirm()?;
    Ok(record)
}

pub(super) fn find(
    store: &Store,
    operation: &str,
) -> Result<Option<GenerationRecord>, AdmissionError> {
    let directory = store.root().join("generations");
    let entries = match fs::read_dir(&directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(source) => return Err(io_error(&directory, source)),
    };
    let mut found = None;
    for (index, entry) in entries.enumerate() {
        if index >= 4096 {
            return Err(AdmissionError::Chain(
                "Generation scan bound exceeded".into(),
            ));
        }
        let path = entry.map_err(|source| io_error(&directory, source))?.path();
        if path.extension().is_none_or(|extension| extension != "json") {
            continue;
        }
        let bytes = fs::read(&path).map_err(|source| io_error(&path, source))?;
        let record: GenerationRecord = serde_json::from_slice(&bytes)
            .map_err(|error| AdmissionError::Malformed(error.to_string()))?;
        if record.payload.approval_operation.as_deref() == Some(operation) {
            if found.is_some()
                || path != super::record_path(store, &Digest::parse(&record.generation)?)
            {
                return Err(AdmissionError::Chain("ambiguous linked Admission".into()));
            }
            found = Some(record);
        }
    }
    Ok(found)
}

pub(super) fn recover(
    store: &Store,
    record: &GenerationRecord,
    payload: &crate::generation::GenerationPayload,
    locked: &LockedTrust,
    trust: &mut crate::trust::TrustStore,
) -> Result<(), AdmissionError> {
    if &record.payload != payload {
        return Err(AdmissionError::Chain(
            "linked Admission request changed".into(),
        ));
    }
    // Only the skills tool repairs registration; the broker merely confirms
    // durability of complete evidence through its read-only descriptors.
    confirm_record(store, record)?;
    trust.approved_admissions.insert(record.generation.clone());
    locked.write(trust)?;
    Ok(())
}

pub(super) fn confirm_record(
    store: &Store,
    record: &GenerationRecord,
) -> Result<(), AdmissionError> {
    for path in [
        super::record_path(store, &record.digest()),
        store.root().join("generations"),
        store.root().to_owned(),
    ] {
        fs::File::open(&path)
            .and_then(|file| file.sync_all())
            .map_err(|source| io_error(&path, source))?;
    }
    Ok(())
}

fn io_error(path: &Path, source: std::io::Error) -> AdmissionError {
    AdmissionError::Io {
        path: path.display().to_string(),
        source,
    }
}
