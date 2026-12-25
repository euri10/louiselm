//! Private proof for ordinary editor turns that outlive their local kernel.

use std::{fs::File, io::Read, path::Path};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use super::{AttentionError, AttentionKey, AttentionStore, StopRecord, kernel, stopped};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct LocalTurn {
    boot: String,
    agent: String,
    working_dir: String,
}

#[derive(Clone, Debug)]
pub(super) struct LocalBoot {
    host: String,
    boot: String,
}

impl LocalBoot {
    pub(super) fn current() -> Option<Self> {
        // Never publish the machine ID, even in the private origin file.
        let mut bytes = String::new();
        File::open("/etc/machine-id")
            .ok()?
            .take(34)
            .read_to_string(&mut bytes)
            .ok()?;
        let id = bytes.strip_suffix('\n').unwrap_or(&bytes);
        if id.len() != 32
            || id.bytes().all(|b| b == b'0')
            || !id
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return None;
        }
        Some(Self {
            host: crate::hex::lower_hex(&Sha256::digest(format!("louiselm-attention:{id}"))),
            boot: kernel::boot_id().ok()?,
        })
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Origin {
    host: String,
    boot: String,
    turn: StopRecord,
}

pub(super) fn read_origin(root: &File, operation: &str) -> Option<Origin> {
    let (_, bytes) = stopped::read_private(root, &format!("{operation}.origin"))?;
    let origin: Origin = serde_json::from_slice(&bytes).ok()?;
    origin.turn.valid(operation).then_some(origin)
}

impl AttentionStore {
    // Called only for a new key, under attention.lock. Never attach a later
    // boot to a replay, a broker projection, or an already stored legacy item.
    pub(super) fn record_origin(
        &self,
        key: &AttentionKey,
        local: LocalTurn,
    ) -> Result<(), AttentionError> {
        let Some(current) = &self.local_boot else {
            return Ok(());
        };
        if local.boot != current.boot {
            return Ok(());
        }
        let turn = StopRecord {
            version: 1,
            key: key.clone(),
            agent: local.agent,
            working_dir: local.working_dir,
        };
        if !turn.valid(&key.source_operation_id) {
            return Err(AttentionError::Invalid("invalid local turn origin".into()));
        }
        let cwd = Path::new(&turn.working_dir);
        let Ok(path) = cwd.canonicalize() else {
            return Ok(());
        };
        let Some(directory) = path.to_str() else {
            return Ok(());
        };
        let turn = StopRecord {
            working_dir: directory.into(),
            ..turn
        };
        if !path.is_dir() || !turn.valid(&key.source_operation_id) {
            return Ok(());
        }
        let origin = Origin {
            host: current.host.clone(),
            boot: current.boot.clone(),
            turn,
        };
        let root = self.open_root()?;
        let name = format!("{}.origin", key.source_operation_id);
        let bytes = serde_json::to_vec(&origin)?;
        if bytes.len() <= 16_384 && stopped::absent(&root, &name) {
            stopped::publish(&root, &name, &bytes)?;
            root.sync_all()?;
        }
        Ok(())
    }

    pub(super) fn previous_boot_turn(&self, root: &File, key: &AttentionKey) -> Option<StopRecord> {
        let current = self.local_boot.as_ref()?;
        let origin = read_origin(root, &key.source_operation_id)?;
        let boot = Uuid::parse_str(&origin.boot).ok()?;
        (origin.host == current.host
            && origin.boot != current.boot
            && boot.get_version_num() == 4
            && boot.get_variant() == uuid::Variant::RFC4122
            && boot.to_string() == origin.boot
            && origin.turn.key == *key)
            .then_some(origin.turn)
    }
}
