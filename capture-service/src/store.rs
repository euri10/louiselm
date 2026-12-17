use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufReader, BufWriter, Read, Write},
    path::{Path, PathBuf},
};

use rustix::fs::{CWD, Mode, OFlags, RenameFlags, open, renameat_with};
use sha2::{Digest, Sha256};
use thiserror::Error;
use uuid::Uuid;

use crate::hex::lower_hex;
use crate::permissions::set_private_permissions;

use crate::{CaptureDraft, CaptureRecord, CaptureState, Transcript};

/// Maximum accepted original audio size: 20 MiB.
pub const MAX_CAPTURE_BYTES: u64 = 20 * 1024 * 1024;

/// Result of retry-safe capture ingestion.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IngestOutcome {
    /// A new immutable capture was created.
    Created,
    /// The same UUID and audio digest already existed.
    Existing,
}

/// A capture loaded from the filesystem store.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Capture {
    /// Immutable manifest.
    pub record: CaptureRecord,
    /// Mutable processing state.
    pub state: CaptureState,
    /// Path to the immutable original audio.
    pub audio_path: PathBuf,
}

/// Durable capture-store failure.
#[derive(Debug, Error)]
pub enum StoreError {
    /// The audio or capture metadata is invalid or unsupported.
    #[error("invalid capture: {0}")]
    InvalidCapture(String),
    /// The audio exceeds [`MAX_CAPTURE_BYTES`].
    #[error("capture is too large: limit {limit} bytes, received at least {received} bytes")]
    TooLarge {
        /// Configured maximum.
        limit: u64,
        /// Bytes observed before aborting.
        received: u64,
    },
    /// The UUID exists with different audio.
    #[error("capture conflicts with existing UUID: {0}")]
    Conflict(String),
    /// The requested capture does not exist.
    #[error("capture not found: {0}")]
    NotFound(String),
    /// Filesystem operation failed.
    #[error("capture storage failed: {0}")]
    Io(#[from] io::Error),
    /// Persisted JSON could not be decoded.
    #[error("capture data is malformed")]
    Json(#[from] serde_json::Error),
}

/// Filesystem-backed owner of immutable audio and capture manifests.
#[derive(Clone, Debug)]
pub struct Store {
    root: PathBuf,
}

pub(crate) struct Inventory {
    pub captures: Vec<Capture>,
    pub unavailable: Vec<(String, StoreError)>,
}

impl Store {
    /// Open or create a capture root.
    ///
    /// # Errors
    ///
    /// Returns an I/O error when the root cannot be created.
    pub fn new(root: impl AsRef<Path>) -> Result<Self, StoreError> {
        fs::create_dir_all(root.as_ref())?;
        set_private_permissions(root.as_ref(), true)?;
        Ok(Self {
            root: root.as_ref().to_path_buf(),
        })
    }

    /// Atomically ingest one original audio stream.
    ///
    /// # Errors
    ///
    /// Rejects unsafe metadata, empty or oversized audio, conflicting UUID reuse, read
    /// failures, and filesystem failures. Partial incoming directories are
    /// removed before returning.
    pub fn ingest(
        &self,
        draft: &CaptureDraft,
        mut audio: impl Read,
    ) -> Result<IngestOutcome, StoreError> {
        let extension = validate_draft(draft)?;
        let incoming = self.root.join(format!(".incoming-{}", Uuid::new_v4()));
        fs::create_dir(&incoming)?;
        set_private_permissions(&incoming, true)?;

        let result = self.ingest_into(draft, extension, &mut audio, &incoming);
        if result.is_err() || incoming.exists() {
            let _ = fs::remove_dir_all(&incoming);
        }
        result
    }

    fn ingest_into(
        &self,
        draft: &CaptureDraft,
        extension: &str,
        audio: &mut impl Read,
        incoming: &Path,
    ) -> Result<IngestOutcome, StoreError> {
        let audio_name = format!("audio.{extension}");
        let audio_path = incoming.join(&audio_name);
        let audio_file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&audio_path)?;
        set_private_permissions(&audio_path, false)?;
        let mut writer = BufWriter::new(audio_file);
        let mut hasher = Sha256::new();
        let mut bytes = 0_u64;
        let mut buffer = [0_u8; 16 * 1024];

        loop {
            let read = audio.read(&mut buffer)?;
            if read == 0 {
                break;
            }
            bytes += read as u64;
            if bytes > MAX_CAPTURE_BYTES {
                return Err(StoreError::TooLarge {
                    limit: MAX_CAPTURE_BYTES,
                    received: bytes,
                });
            }
            writer.write_all(&buffer[..read])?;
            hasher.update(&buffer[..read]);
        }
        if bytes == 0 {
            return Err(StoreError::InvalidCapture(
                "audio is empty. Check the recorder and record again".into(),
            ));
        }
        writer.flush()?;
        writer.get_ref().sync_all()?;

        let record = CaptureRecord {
            schema_version: 1,
            id: draft.id.clone(),
            source: draft.source,
            recorded_at_ms: draft.recorded_at_ms,
            duration_ms: draft.duration_ms,
            mime_type: draft.mime_type.clone(),
            bytes,
            sha256: lower_hex(&hasher.finalize()),
        };
        let destination = self.root.join(&draft.id);
        if destination.exists() {
            let existing = self.capture(&draft.id)?;
            return if existing.record == record {
                Ok(IngestOutcome::Existing)
            } else {
                Err(StoreError::Conflict(draft.id.clone()))
            };
        }

        write_json(&incoming.join("capture.json"), &record)?;
        write_json(&incoming.join("state.json"), &CaptureState::default())?;
        File::open(incoming)?.sync_all()?;
        if let Err(error) = fs::rename(incoming, &destination) {
            if destination.is_dir() {
                let existing = self.capture(&draft.id)?;
                return if existing.record == record {
                    Ok(IngestOutcome::Existing)
                } else {
                    Err(StoreError::Conflict(draft.id.clone()))
                };
            }
            return Err(StoreError::Io(error));
        }
        File::open(&self.root)?.sync_all()?;
        Ok(IngestOutcome::Created)
    }

    /// Load one capture and resolve its original audio path.
    ///
    /// # Errors
    ///
    /// Returns `NotFound` for an unknown or invalid UUID, and reports malformed
    /// or unreadable persisted data explicitly.
    pub fn capture(&self, id: &str) -> Result<Capture, StoreError> {
        validate_id(id).map_err(|_| StoreError::NotFound(id.to_owned()))?;
        let directory = self.root.join(id);
        if !directory.is_dir() || directory.is_symlink() {
            return Err(StoreError::NotFound(id.to_owned()));
        }
        let record: CaptureRecord = read_json(open_record(&directory.join("capture.json"))?)?;
        let state: CaptureState = read_json(open_record(&directory.join("state.json"))?)?;
        if record.id != id
            || record.schema_version != 1
            || state.schema_version != 1
            || !matches!(
                state.transcription.status.as_str(),
                "pending" | "submitting" | "completed" | "retrying" | "failed"
            )
            || (state.transcription.status == "retrying")
                != state.transcription.next_attempt_at_ms.is_some()
        {
            return Err(StoreError::InvalidCapture(
                "capture metadata is invalid".into(),
            ));
        }
        let extension = extension_for_mime(&record.mime_type).ok_or_else(|| {
            StoreError::InvalidCapture("stored MIME type is unsupported".to_owned())
        })?;
        let audio_path = directory.join(format!("audio.{extension}"));
        if !fs::symlink_metadata(&audio_path)?.is_file() {
            return Err(StoreError::Io(io::Error::new(
                io::ErrorKind::NotFound,
                "original audio is missing",
            )));
        }
        Ok(Capture {
            record,
            state,
            audio_path,
        })
    }

    /// List every durable capture in recording order with UUID tie-breaking.
    ///
    /// # Errors
    ///
    /// Returns an error when the root or a capture cannot be read.
    pub fn list(&self) -> Result<Vec<Capture>, StoreError> {
        let inventory = self.scan()?;
        if let Some((_, error)) = inventory.unavailable.into_iter().next() {
            return Err(error);
        }
        Ok(inventory.captures)
    }

    pub(crate) fn scan(&self) -> Result<Inventory, StoreError> {
        let mut captures = Vec::new();
        let mut unavailable = Vec::new();
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            let name = entry.file_name();
            let Some(id) = name.to_str() else { continue };
            if validate_id(id).is_err() {
                continue;
            }
            match self.capture(id) {
                Ok(capture) => captures.push(capture),
                Err(error) => unavailable.push((id.to_owned(), error)),
            }
        }
        unavailable.sort_by(|a, b| a.0.cmp(&b.0));
        captures.sort_by(|left, right| {
            left.record
                .recorded_at_ms
                .cmp(&right.record.recorded_at_ms)
                .then_with(|| left.record.id.cmp(&right.record.id))
        });
        Ok(Inventory {
            captures,
            unavailable,
        })
    }

    /// Load an immutable successful transcript.
    ///
    /// # Errors
    ///
    /// Returns `NotFound` until a transcript exists and reports malformed data.
    pub fn transcript(&self, id: &str) -> Result<Transcript, StoreError> {
        validate_id(id).map_err(|_| StoreError::NotFound(id.to_owned()))?;
        let path = self.root.join(id).join("transcript.json");
        let transcript = match open_record(&path) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                return Err(StoreError::NotFound(id.into()));
            }
            result => read_json(result?)?,
        };
        validate_transcript(id, &transcript)?;
        Ok(transcript)
    }

    // Only absence permits a new request. Never expose parser details from private records.
    pub(crate) fn result_for(&self, capture: &Capture) -> Result<Option<Transcript>, &'static str> {
        match self.transcript(&capture.record.id) {
            Ok(transcript) => Ok(Some(transcript)),
            Err(StoreError::NotFound(_)) if capture.state.transcription.status == "completed" => {
                Err("completed transcript is missing")
            }
            Err(StoreError::NotFound(_)) => Ok(None),
            Err(StoreError::Io(_)) => Err("transcript is unreadable"),
            Err(_) => Err("transcript is invalid"),
        }
    }

    /// Persist a transcript once and mark its capture completed.
    ///
    /// # Errors
    ///
    /// Rejects mismatched metadata and attempts to rewrite an existing
    /// transcript. Filesystem and serialization failures are returned.
    pub fn complete_transcription(
        &self,
        id: &str,
        transcript: &Transcript,
    ) -> Result<(), StoreError> {
        self.capture(id)?;
        validate_transcript(id, transcript)?;
        let directory = self.root.join(id);
        let path = directory.join("transcript.json");
        match write_json_atomic(&path, transcript, RenameFlags::NOREPLACE) {
            Err(StoreError::Io(error)) if error.kind() == io::ErrorKind::AlreadyExists => {
                if self.transcript(id)? != *transcript {
                    return Err(StoreError::Conflict(id.to_owned()));
                }
            }
            result => result?,
        }
        File::open(directory)?.sync_all()?;
        self.mark_completed(id)
    }

    /// Reset a failed or retrying capture after explicit operator action.
    ///
    /// # Errors
    ///
    /// Refuses busy captures and damaged results. Returns storage failures.
    pub fn retry_transcription(&self, id: &str) -> Result<(), StoreError> {
        self.with_capture(id, |capture| {
            if self
                .result_for(&capture)
                .map_err(|message| StoreError::InvalidCapture(message.into()))?
                .is_some()
            {
                return self.mark_completed(id);
            }
            let mut state = capture.state;
            "pending".clone_into(&mut state.transcription.status);
            state.transcription.last_error = None;
            state.transcription.next_attempt_at_ms = None;
            self.write_state(id, &state)
        })?
        .ok_or_else(|| StoreError::InvalidCapture("transcription is busy".into()))
    }

    // Serialize the read/submit/acknowledge sequence with other workers and retry.
    // The directory stays stable across atomic state file replacements.
    pub(crate) fn with_capture<T>(
        &self,
        id: &str,
        action: impl FnOnce(Capture) -> Result<T, StoreError>,
    ) -> Result<Option<T>, StoreError> {
        validate_id(id)?;
        let lock = File::from(
            open(
                self.root.join(id),
                OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::RDONLY | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(io::Error::from)?,
        );
        try_locked(&lock, || self.capture(id).and_then(action))
    }

    pub(crate) fn record_failure(
        &self,
        id: &str,
        now_ms: u64,
        message: &str,
        retry: bool,
    ) -> Result<(), StoreError> {
        let capture = self.capture(id)?;
        let mut state = capture.state;
        if retry {
            state.transcription.last_error = Some(message.to_owned());
            let shift = state.transcription.attempts.saturating_sub(1).min(9);
            let delay_ms = 5_000_u64.saturating_mul(1_u64 << shift);
            "retrying".clone_into(&mut state.transcription.status);
            state.transcription.next_attempt_at_ms = Some(now_ms.saturating_add(delay_ms));
        } else {
            state.transcription.fail(message);
        }
        self.write_state(id, &state)
    }

    pub(crate) fn mark_completed(&self, id: &str) -> Result<(), StoreError> {
        let capture = self.capture(id)?;
        let mut state = capture.state;
        "completed".clone_into(&mut state.transcription.status);
        state.transcription.last_error = None;
        state.transcription.next_attempt_at_ms = None;
        self.write_state(id, &state)
    }

    pub(crate) fn write_state(&self, id: &str, state: &CaptureState) -> Result<(), StoreError> {
        let directory = self.root.join(id);
        write_json_atomic(&directory.join("state.json"), state, RenameFlags::empty())?;
        File::open(directory)?.sync_all()?;
        Ok(())
    }
}

fn try_locked<T>(
    lock: &File,
    action: impl FnOnce() -> Result<T, StoreError>,
) -> Result<Option<T>, StoreError> {
    match lock.try_lock() {
        Ok(()) => {}
        Err(std::fs::TryLockError::WouldBlock) => return Ok(None),
        Err(std::fs::TryLockError::Error(error)) => return Err(error.into()),
    }
    let result = action();
    lock.unlock()?;
    result.map(Some)
}

fn validate_transcript(id: &str, transcript: &Transcript) -> Result<(), StoreError> {
    if transcript.capture_id != id
        || transcript.schema_version != 1
        || transcript.provider.trim().is_empty()
        || transcript.model.trim().is_empty()
        || transcript.text.trim().is_empty()
        || transcript.created_at_ms == 0
    {
        return Err(StoreError::InvalidCapture(
            "transcript metadata is invalid".into(),
        ));
    }
    Ok(())
}

fn validate_draft(draft: &CaptureDraft) -> Result<&'static str, StoreError> {
    validate_id(&draft.id)?;
    if draft.recorded_at_ms == 0 {
        return Err(StoreError::InvalidCapture(
            "recorded_at_ms must be positive".to_owned(),
        ));
    }
    if draft.duration_ms == 0 {
        return Err(StoreError::InvalidCapture(
            "duration_ms must be positive".to_owned(),
        ));
    }
    extension_for_mime(&draft.mime_type).ok_or_else(|| {
        StoreError::InvalidCapture(format!("unsupported audio MIME type: {}", draft.mime_type))
    })
}

fn validate_id(id: &str) -> Result<(), StoreError> {
    let parsed = Uuid::parse_str(id)
        .map_err(|_| StoreError::InvalidCapture("id must be a UUID".to_owned()))?;
    if parsed.to_string() != id.to_ascii_lowercase() {
        return Err(StoreError::InvalidCapture(
            "id must use canonical UUID text".to_owned(),
        ));
    }
    Ok(())
}

fn extension_for_mime(mime_type: &str) -> Option<&'static str> {
    match mime_type {
        "audio/mp4" => Some("m4a"),
        "audio/ogg" => Some("ogg"),
        "audio/wav" | "audio/x-wav" => Some("wav"),
        "audio/webm" => Some("webm"),
        _ => None,
    }
}

fn write_json(path: &Path, value: &impl serde::Serialize) -> Result<(), StoreError> {
    let file = File::create_new(path)?;
    write_record(file, path, value)
}

fn write_record(file: File, path: &Path, value: &impl serde::Serialize) -> Result<(), StoreError> {
    set_private_permissions(path, false)?;
    let mut writer = BufWriter::new(file);
    serde_json::to_writer_pretty(&mut writer, value)?;
    writer.write_all(b"\n")?;
    writer.flush()?;
    writer.get_ref().sync_all()?;
    Ok(())
}

fn write_json_atomic(
    path: &Path,
    value: &impl serde::Serialize,
    flags: RenameFlags,
) -> Result<(), StoreError> {
    let file_name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(|| StoreError::InvalidCapture("state path is invalid".to_owned()))?;
    let temporary = path.with_file_name(format!(".{file_name}.{}", Uuid::new_v4()));
    let file = File::create_new(&temporary)?;
    let result = (|| {
        write_record(file, &temporary, value)?;
        renameat_with(CWD, &temporary, CWD, path, flags).map_err(io::Error::from)?;
        Ok(())
    })();
    if result.is_err() {
        // Best effort: private staging names are never read as published results.
        let _ = fs::remove_file(temporary);
    }
    result
}

fn open_record(path: &Path) -> io::Result<File> {
    Ok(File::from(
        open(
            path,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(io::Error::from)?,
    ))
}

fn read_json<T: serde::de::DeserializeOwned>(file: File) -> Result<T, StoreError> {
    if !file.metadata()?.is_file() {
        return Err(io::Error::other("expected a regular file").into());
    }
    serde_json::from_reader(BufReader::new(file)).map_err(|error| {
        if error.is_io() {
            StoreError::Io(error.into())
        } else {
            StoreError::Json(error)
        }
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used, reason = "Test fixtures abort on setup failures.")]
mod tests {
    use super::*;

    #[test]
    fn failed_serialization_never_publishes_partial_json() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("transcript.json");
        // JSON rejects a compound map key after the first element was serialized.
        let broken = ("partial", std::collections::BTreeMap::from([((1, 2), 3)]));
        assert!(
            matches!(write_json_atomic(&path, &broken, RenameFlags::NOREPLACE), Err(StoreError::Json(error)) if error.is_data() || error.is_syntax())
        );
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 0);
    }

    #[test]
    fn failed_attempt_releases_lock_even_with_inherited_descriptor() {
        let root = tempfile::tempdir().unwrap();
        let file = File::open(root.path()).unwrap();
        let inherited = file.try_clone().unwrap();
        let next = File::open(root.path()).unwrap();
        let result = try_locked(&file, || {
            assert_eq!(try_locked(&next, || Ok(()))?, None);
            Err::<(), _>(StoreError::Conflict("test".into()))
        });
        assert!(matches!(result, Err(StoreError::Conflict(_))));
        drop(file);
        next.try_lock().unwrap();
        next.unlock().unwrap();
        drop(inherited);
    }
}
