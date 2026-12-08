//! Reconcile exact, owner-written Session stop records after a normal editor exit.

use std::{
    fs::File,
    io::Read,
    os::unix::fs::MetadataExt,
    path::{Component, Path},
};

use rustix::fs::{Mode, OFlags, open, openat};
use serde::Deserialize;

use super::{
    AttentionError, AttentionKey, AttentionKind, AttentionStore, AttentionSubjectKind,
    PersistedAttention, advance_generation,
};

#[derive(Clone, Debug, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub(crate) struct StopRecord {
    version: u8,
    pub(crate) key: AttentionKey,
    pub(crate) agent: String,
    pub(crate) working_dir: String,
}

impl AttentionStore {
    /// A missing, changed, non-private, malformed or mismatched record is unknown.
    pub(crate) fn stop_record(&self, key: &AttentionKey) -> Option<StopRecord> {
        if key.subject_kind != AttentionSubjectKind::Session || key.kind != AttentionKind::TurnReady
        {
            return None;
        }
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let root = File::from(open(&self.root, flags, Mode::empty()).ok()?);
        let root_metadata = root.metadata().ok()?;
        let directory = File::from(openat(&root, "stopped", flags, Mode::empty()).ok()?);
        let directory_metadata = directory.metadata().ok()?;
        if directory_metadata.uid() != root_metadata.uid() || directory_metadata.mode() & 0o077 != 0
        {
            return None;
        }
        let name = format!("{}.json", key.source_operation_id);
        let file = File::from(
            openat(
                &directory,
                name.as_str(),
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .ok()?,
        );
        let before = file.metadata().ok()?;
        if !before.is_file()
            || before.uid() != root_metadata.uid()
            || before.mode() & 0o077 != 0
            || before.nlink() != 1
            || before.len() > 16_384
        {
            return None;
        }
        let mut bytes = Vec::new();
        file.try_clone()
            .ok()?
            .take(16_385)
            .read_to_end(&mut bytes)
            .ok()?;
        let after = file.metadata().ok()?;
        if bytes.len() > 16_384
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
            || record.key != *key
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
        Some(record)
    }

    pub(super) fn reconcile_stopped(
        &self,
        state: &mut PersistedAttention,
    ) -> Result<(), AttentionError> {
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
