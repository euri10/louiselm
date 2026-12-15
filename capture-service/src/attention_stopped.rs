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

// The editor only creates .pending. Move it to Capture's .received name
// after durable publication so a replacement cannot be unlinked as an ACK.
// Both names are recoverable after a crash. Neither authorizes dismissal.
fn receive(root: &File, name: &str, operation: &str) -> Option<String> {
    let (record, _, bytes) = read_record(root, name, operation)?;
    match mkdirat(root, "stopped", Mode::RWXU) {
        Ok(()) | Err(Errno::EXIST) => (),
        Err(_) => return None,
    }
    let directory = stopped_directory(root)?;
    let permanent = format!("{operation}.json");
    if absent(&directory, &permanent) {
        publish(&directory, &permanent, &bytes).ok()?;
    }
    let (saved, file, _) = read_record(&directory, &permanent, operation)?;
    if saved != record {
        return None;
    }
    // A previous attempt can have published the file but failed either sync.
    file.sync_all().ok()?;
    directory.sync_all().ok()?;
    root.sync_all().ok()?;
    let received = format!("{operation}.received");
    if name != received {
        renameat_with(root, name, root, &received, RenameFlags::NOREPLACE).ok()?;
    }
    let (current, named, _) = read_record(&stopped_directory(root)?, &permanent, operation)?;
    let synced = file.metadata().ok()?;
    let named = named.metadata().ok()?;
    if current != record
        || named.dev() != synced.dev()
        || named.ino() != synced.ino()
        || read_record(root, &received, operation)?.0 != record
    {
        return None;
    }
    Some(received)
}

impl AttentionStore {
    fn stop_root(&self) -> Option<File> {
        let root = File::from(open(&self.root, DIRECTORY, Mode::empty()).ok()?);
        if root.metadata().ok()?.mode() & 0o077 != 0 {
            return None;
        }
        Some(root)
    }

    fn receive_stops(&self) -> Result<(), AttentionError> {
        let Some(root) = self.stop_root() else {
            return Ok(());
        };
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
            // Failed receipts stay queued. Only that operation becomes unknown.
            if let Some(received) = receive(&root, name, operation) {
                unlinkat(&root, &received, AtFlags::empty()).map_err(io::Error::from)?;
                root.sync_all()?;
            }
        }
        Ok(())
    }

    /// A missing, changed, non-private, malformed or mismatched record is unknown.
    pub(crate) fn stop_record(&self, key: &AttentionKey) -> Option<StopRecord> {
        if key.subject_kind != AttentionSubjectKind::Session || key.kind != AttentionKind::TurnReady
        {
            return None;
        }
        let root = self.stop_root()?;
        let operation = &key.source_operation_id;
        if !absent(&root, &format!("{operation}.pending"))
            || !absent(&root, &format!("{operation}.received"))
        {
            return None;
        }
        let record = read_record(
            &stopped_directory(&root)?,
            &format!("{operation}.json"),
            operation,
        )?
        .0;
        (record.key == *key).then_some(record)
    }

    pub(super) fn reconcile_stopped(
        &self,
        state: &mut PersistedAttention,
    ) -> Result<(), AttentionError> {
        self.receive_stops()?;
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
