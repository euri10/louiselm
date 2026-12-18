//! Receive verified editor exits under the Attention lock, independently of card arrival.

use std::{
    fs::File,
    io::{self, Read, Write},
    os::unix::fs::MetadataExt,
    path::{Component, Path},
};

use rustix::fs::{
    AtFlags, Dir, Mode, OFlags, RenameFlags, mkdirat, open, openat, renameat_with, statat, unlinkat,
};
use rustix::io::Errno;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::{
    AttentionError, AttentionKey, AttentionKind, AttentionStore, AttentionSubjectKind,
    PersistedAttention, advance_generation, validate_key, validate_uuid,
};

const DIRECTORY: OFlags = OFlags::RDONLY
    .union(OFlags::DIRECTORY)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);

#[derive(Clone, Debug, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub(crate) struct StopRecord {
    version: u8,
    pub(crate) key: AttentionKey,
    pub(crate) agent: String,
    pub(crate) working_dir: String,
}

impl StopRecord {
    // All v1 Session turn_ready fields that can vary, independent of JSON layout.
    pub(super) fn digest(&self) -> String {
        let mut hash = Sha256::new();
        hash.update([self.version]);
        for field in [
            &self.key.subject_id,
            &self.key.source_operation_id,
            &self.agent,
            &self.working_dir,
        ] {
            hash.update((field.len() as u64).to_le_bytes());
            hash.update(field.as_bytes());
        }
        crate::hex::lower_hex(&hash.finalize())
    }
}

fn stopped_directory(root: &File) -> Option<File> {
    let directory = File::from(openat(root, "stopped", DIRECTORY, Mode::empty()).ok()?);
    let metadata = directory.metadata().ok()?;
    if metadata.uid() != root.metadata().ok()?.uid() || metadata.mode() & 0o077 != 0 {
        return None;
    }
    Some(directory)
}

fn read_record(
    directory: &File,
    name: &str,
    operation: &str,
) -> Option<(StopRecord, File, Vec<u8>)> {
    let file = File::from(
        openat(
            directory,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .ok()?,
    );
    let before = file.metadata().ok()?;
    if !before.is_file()
        || before.uid() != directory.metadata().ok()?.uid()
        || before.mode() & 0o077 != 0
        || before.nlink() != 1
        || before.len() > 16_384
    {
        return None;
    }
    let mut bytes = Vec::new();
    (&file).take(16_385).read_to_end(&mut bytes).ok()?;
    let after = file.metadata().ok()?;
    let named = statat(directory, name, AtFlags::SYMLINK_NOFOLLOW).ok()?;
    if bytes.len() > 16_384
        || named.st_dev != after.dev()
        || named.st_ino != after.ino()
        || before.dev() != after.dev()
        || before.ino() != after.ino()
        || before.len() != after.len()
        || before.mtime() != after.mtime()
        || before.mtime_nsec() != after.mtime_nsec()
        || before.ctime() != after.ctime()
        || before.ctime_nsec() != after.ctime_nsec()
    {
        return None;
    }
    let record: StopRecord = serde_json::from_slice(&bytes).ok()?;
    let path = Path::new(&record.working_dir);
    if record.version != 1
        || record.key.subject_kind != AttentionSubjectKind::Session
        || record.key.kind != AttentionKind::TurnReady
        || record.key.source_operation_id != operation
        || validate_key(&record.key).is_err()
        || record.agent.is_empty()
        || record.agent.len() > 256
        || record.agent.chars().any(char::is_control)
        || record.working_dir.len() > 8_192
        || record.working_dir.chars().any(char::is_control)
        || !path.is_absolute()
        || path
            .components()
            .any(|part| matches!(part, Component::ParentDir))
    {
        return None;
    }
    Some((record, file, bytes))
}

fn absent(directory: &File, name: &str) -> bool {
    matches!(
        statat(directory, name, AtFlags::SYMLINK_NOFOLLOW),
        Err(Errno::NOENT)
    )
}

fn publish(directory: &File, name: &str, bytes: &[u8]) -> io::Result<()> {
    let temporary = format!(".{}.tmp", Uuid::new_v4());
    let mut file = File::from(openat(
        directory,
        &temporary,
        OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC,
        Mode::RUSR | Mode::WUSR,
    )?);
    let result = (|| {
        file.write_all(bytes)?;
        file.sync_all()?;
        renameat_with(
            directory,
            &temporary,
            directory,
            name,
            RenameFlags::NOREPLACE,
        )?;
        Ok(())
    })();
    if result.is_err() {
        unlinkat(directory, &temporary, AtFlags::empty())?;
    }
    result
}

// A key suppresses replay, but only the original file in the original
// directory may be reclaimed after a restart. Rename preserves these IDs.
fn identity(directory: &File, file: &File, bytes: &[u8]) -> Option<[u8; 32]> {
    let mut hash = Sha256::new();
    for entry in [directory, file] {
        let metadata = entry.metadata().ok()?;
        hash.update(metadata.dev().to_le_bytes());
        hash.update(metadata.ino().to_le_bytes());
    }
    hash.update(bytes);
    Some(hash.finalize().into())
}

fn handoff_absent(root: &File, operation: &str) -> bool {
    absent(root, &format!("{operation}.pending")) && absent(root, &format!("{operation}.received"))
}

fn retire(
    root: &File,
    directory: &File,
    state: &PersistedAttention,
    operation: &str,
    expected: &[u8; 32],
) -> Option<()> {
    let permanent = format!("{operation}.json");
    let claimed = format!("{operation}.retiring");
    let matches = |name: &str| {
        read_record(directory, name, operation).is_some_and(|(record, file, bytes)| {
            state.dismissed(&record.key)
                && state.dismissed_proofs.contains(&record.digest())
                && identity(directory, &file, &bytes).as_ref() == Some(expected)
        })
    };
    if absent(directory, &claimed) {
        if absent(directory, &permanent) {
            // Interrupted after unlink but before directory sync.
            return directory.sync_all().ok();
        }
        if !handoff_absent(root, operation) || !matches(&permanent) {
            return None;
        }
        renameat_with(
            directory,
            &permanent,
            directory,
            &claimed,
            RenameFlags::NOREPLACE,
        )
        .ok()?;
    }
    // Never unlink the public name. A replacement could have won the race
    // above. Recovery also starts here if Capture stopped after the rename.
    if !matches(&claimed) || !handoff_absent(root, operation) {
        renameat_with(
            directory,
            &claimed,
            directory,
            &permanent,
            RenameFlags::NOREPLACE,
        )
        .ok()?;
        directory.sync_all().ok()?;
        return None;
    }
    unlinkat(directory, &claimed, AtFlags::empty()).ok()?;
    directory.sync_all().ok()
}

fn agrees_with_evidence(root: &File, operation: &str, record: &StopRecord) -> bool {
    let agrees = |directory: &File, name: &str| {
        absent(directory, name)
            || read_record(directory, name, operation).is_some_and(|(other, _, _)| other == *record)
    };
    agrees(root, &format!("{operation}.pending"))
        && (absent(root, "stopped")
            || stopped_directory(root).is_some_and(|directory| {
                agrees(&directory, &format!("{operation}.json"))
                    && agrees(&directory, &format!("{operation}.retiring"))
            }))
}

fn save_receipt(root: &File, operation: &str, record: &StopRecord, bytes: &[u8]) -> Option<File> {
    match mkdirat(root, "stopped", Mode::RWXU) {
        Ok(()) | Err(Errno::EXIST) => (),
        Err(_) => return None,
    }
    let directory = stopped_directory(root)?;
    let permanent = format!("{operation}.json");
    if !absent(&directory, &format!("{operation}.retiring")) {
        return None;
    }
    if absent(&directory, &permanent) {
        publish(&directory, &permanent, bytes).ok()?;
    }
    let (saved, file, _) = read_record(&directory, &permanent, operation)?;
    if saved != *record {
        return None;
    }
    // A previous attempt can have published the file but failed either sync.
    file.sync_all().ok()?;
    directory.sync_all().ok()?;
    Some(file)
}

// Only Capture writes .received. Claim and recheck before acknowledging
// either a synced permanent copy or an exact prior dismissal.
fn receive(root: &File, name: &str, operation: &str, state: &PersistedAttention) -> Option<String> {
    let (record, _, bytes) = read_record(root, name, operation)?;
    let received = format!("{operation}.received");
    let saved = if state.dismissed(&record.key) {
        if !state.dismissed_proofs.contains(&record.digest())
            || !agrees_with_evidence(root, operation, &record)
        {
            return None;
        }
        None
    } else {
        Some(save_receipt(root, operation, &record, &bytes)?)
    };
    // A restart can follow the state exchange before the directory sync.
    root.sync_all().ok()?;
    if name != received {
        renameat_with(root, name, root, &received, RenameFlags::NOREPLACE).ok()?;
    }
    if read_record(root, &received, operation)?.0 != record {
        return None;
    }
    let Some(file) = saved else {
        return agrees_with_evidence(root, operation, &record).then_some(received);
    };
    let permanent = format!("{operation}.json");
    let (current, named, _) = read_record(&stopped_directory(root)?, &permanent, operation)?;
    let synced = file.metadata().ok()?;
    let named = named.metadata().ok()?;
    if current != record || named.dev() != synced.dev() || named.ino() != synced.ino() {
        return None;
    }
    Some(received)
}

impl AttentionStore {
    pub(super) fn open_root(&self) -> io::Result<File> {
        Ok(File::from(open(&self.root, DIRECTORY, Mode::empty())?))
    }

    fn stop_root(&self) -> Option<File> {
        let root = self.open_root().ok()?;
        if root.metadata().ok()?.mode() & 0o077 != 0 {
            return None;
        }
        Some(root)
    }

    pub(super) fn retire_stops(&self, state: &mut PersistedAttention) {
        if state.retiring_stops.is_empty() {
            return;
        }
        let Some(root) = self.stop_root() else { return };
        let Some(directory) = stopped_directory(&root) else {
            return;
        };
        if root.sync_all().is_err() {
            return;
        }
        let mut pending = std::mem::take(&mut state.retiring_stops);
        let before = pending.len();
        pending.retain(|operation, expected| {
            retire(&root, &directory, state, operation, expected).is_none()
        });
        state.retiring_stops = pending;
        if state.retiring_stops.len() != before {
            // Dismissal is already durable. A failed bookkeeping save only
            // leaves a redundant cleanup request for the next load.
            let _ = self.persist(state);
        }
    }

    fn receive_stops(&self, state: &PersistedAttention) -> Result<(), AttentionError> {
        let Some(root) = self.stop_root() else {
            return Ok(());
        };
        let mut operations = std::collections::BTreeSet::new();
        for entry in Dir::read_from(&root).map_err(io::Error::from)? {
            let entry = entry.map_err(io::Error::from)?;
            let Ok(name) = entry.file_name().to_str() else {
                continue;
            };
            let Some(operation) = name
                .strip_suffix(".pending")
                .or_else(|| name.strip_suffix(".received"))
            else {
                continue;
            };
            if validate_uuid(operation, "source_operation_id").is_err() {
                continue;
            }
            operations.insert(operation.to_owned());
        }
        // Finish a previous ACK before taking the next editor publication,
        // independent of directory iteration order.
        for operation in operations {
            for suffix in ["received", "pending"] {
                let name = format!("{operation}.{suffix}");
                if absent(&root, &name) {
                    continue;
                }
                let Some(received) = receive(&root, &name, &operation, state) else {
                    break;
                };
                unlinkat(&root, &received, AtFlags::empty()).map_err(io::Error::from)?;
                root.sync_all()?;
            }
        }
        Ok(())
    }

    /// A missing, changed, non-private, malformed or mismatched record is unknown.
    pub(crate) fn stop_record(&self, key: &AttentionKey) -> Option<StopRecord> {
        self.verified_stop(key).map(|(record, _)| record)
    }

    pub(super) fn verified_stop(&self, key: &AttentionKey) -> Option<(StopRecord, [u8; 32])> {
        if key.subject_kind != AttentionSubjectKind::Session || key.kind != AttentionKind::TurnReady
        {
            return None;
        }
        let root = self.stop_root()?;
        let operation = &key.source_operation_id;
        let directory = stopped_directory(&root)?;
        if !handoff_absent(&root, operation)
            || !absent(&directory, &format!("{operation}.retiring"))
        {
            return None;
        }
        let (record, file, bytes) =
            read_record(&directory, &format!("{operation}.json"), operation)?;
        (record.key == *key).then_some((record, identity(&directory, &file, &bytes)?))
    }

    pub(super) fn reconcile_stopped(
        &self,
        state: &mut PersistedAttention,
    ) -> Result<(), AttentionError> {
        self.receive_stops(state)?;
        self.retire_stops(state);
        let mut changed = false;
        for item in &mut state.items {
            let verified = self.stop_record(&item.key()).is_some();
            if item.stopped != verified {
                item.stopped = verified;
                changed = true;
            }
        }
        if changed {
            advance_generation(state)?;
            self.persist(state)?;
        }
        Ok(())
    }
}
