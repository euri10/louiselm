//! Owner-only local protocol for Attention mutations and snapshots.

use crate::operator_socket::{
    load_or_create_capability, remove_stale_socket, set_owner_only, token_sha256, verify_capability,
};
use crate::{
    AttentionDraft, AttentionError, AttentionKey, AttentionSnapshot, AttentionStore,
    ProjectionResult,
};
use fs2::FileExt;
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io,
    path::{Path, PathBuf},
    time::Duration,
};
use thiserror::Error;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
};

/// Failure while binding or serving the local Attention socket.
#[derive(Debug, Error)]
pub enum AttentionSocketError {
    /// Unix socket or lock operation failed.
    #[error("Attention socket I/O failed: {0}")]
    Io(#[from] io::Error),
    /// Attention persistence failed.
    #[error(transparent)]
    Attention(#[from] AttentionError),
    /// A framed protocol message was malformed.
    #[error("Attention socket protocol failed: {0}")]
    Json(#[from] serde_json::Error),
}

/// One newline-delimited message from the Attention socket.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AttentionSocketMessage {
    /// Exact durable acknowledgement for the broker's ordered outbox.
    ProjectionResult {
        /// Correlation identifier selected by the sender.
        request_id: String,
        /// Projection-only result, without authorization authority.
        result: ProjectionResult,
    },
    /// Complete current state, without the operator capability.
    Snapshot {
        /// Identity and interface contract of the connected daemon.
        service: crate::compatibility::ServiceMetadata,
        /// Accepts an ordinary editor turn origin alongside a local upsert.
        #[serde(default)]
        local_turn: bool,
        /// Complete current observer state.
        snapshot: AttentionSnapshot,
    },
    /// Invalidation containing only the new generation.
    AttentionChanged {
        /// New generation clients should fetch.
        generation: u64,
    },
    /// Result of one accepted or idempotent mutation.
    MutationResult {
        /// Client-supplied correlation identifier.
        request_id: String,
        /// Authoritative state after the accepted mutation.
        snapshot: AttentionSnapshot,
    },
    /// Rejected mutation with a sanitized message.
    MutationError {
        /// Client-supplied correlation identifier.
        request_id: String,
        /// Sanitized reason the mutation was refused.
        message: String,
    },
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum ClientMessage {
    Snapshot,
    Upsert {
        request_id: String,
        attention: Box<AttentionDraft>,
        local_turn: Option<crate::attention::LocalTurn>,
        capability: String,
    },
    SetEligible {
        request_id: String,
        key: AttentionKey,
        eligible: bool,
        capability: String,
    },
    Clear {
        request_id: String,
        key: AttentionKey,
        capability: String,
    },
    ClearSeen {
        request_id: String,
        expected_generation: u64,
        keys: Vec<AttentionKey>,
        capability: String,
    },
    ClearStopped {
        request_id: String,
        expected_generation: u64,
        keys: Vec<AttentionKey>,
        capability: String,
    },
    ClearSession {
        request_id: String,
        session_id: String,
        capability: String,
    },
    ClearSessionKind {
        request_id: String,
        session_id: String,
        kind: crate::AttentionKind,
        capability: String,
    },
}

/// Single owner of the local Attention listener and operator capability.
pub struct AttentionSocket {
    listener: UnixListener,
    store: AttentionStore,
    operator_token_sha256: String,
    _lock: File,
}

impl AttentionSocket {
    /// Bind an owner-only listener, refusing live or non-socket collisions.
    ///
    /// # Errors
    ///
    /// Returns an error when the socket is already owned or state cannot be read.
    pub async fn bind(
        path: impl AsRef<Path>,
        capability_path: impl AsRef<Path>,
        store: AttentionStore,
    ) -> Result<Self, AttentionSocketError> {
        let path = path.as_ref();
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(PathBuf::from(format!("{}.lock", path.display())))?;
        lock.try_lock_exclusive().map_err(|_| {
            io::Error::new(
                io::ErrorKind::AddrInUse,
                "Attention socket is already owned",
            )
        })?;
        let operator_token = load_or_create_capability(capability_path.as_ref())?;
        if path.exists() {
            if UnixStream::connect(path).await.is_ok() {
                return Err(
                    io::Error::new(io::ErrorKind::AddrInUse, "Attention socket is live").into(),
                );
            }
            remove_stale_socket(path)?;
        }
        let listener = UnixListener::bind(path)?;
        set_owner_only(path)?;
        Ok(Self {
            listener,
            store,
            operator_token_sha256: token_sha256(&operator_token),
            _lock: lock,
        })
    }

    /// Accept clients until the owning task is cancelled.
    ///
    /// # Errors
    /// Returns an I/O error if accepting a client fails. Individual client failures
    /// close that connection without terminating the listener.
    pub async fn serve(self) -> Result<(), AttentionSocketError> {
        loop {
            let (stream, _) = self.listener.accept().await?;
            let store = self.store.clone();
            let operator_token_sha256 = self.operator_token_sha256.clone();
            tokio::spawn(async move {
                let _ = serve_client(stream, store, operator_token_sha256).await;
            });
        }
    }
}

async fn serve_client(
    stream: UnixStream,
    store: AttentionStore,
    operator_hash: String,
) -> Result<(), AttentionSocketError> {
    let (reader, mut writer) = stream.into_split();
    let mut lines = BufReader::new(reader).lines();
    let initial = read_snapshot(&store).await?;
    let mut known_generation = initial.generation;
    write_message(
        &mut writer,
        &AttentionSocketMessage::Snapshot {
            service: crate::compatibility::metadata(),
            local_turn: true,
            snapshot: initial,
        },
    )
    .await?;
    let mut interval = tokio::time::interval(Duration::from_millis(50));
    interval.tick().await;
    loop {
        tokio::select! {
            line = lines.next_line() => {
                let Some(line) = line? else { return Ok(()); };
                match serde_json::from_str::<ClientMessage>(&line)? {
                    ClientMessage::Snapshot => {
                        let snapshot = read_snapshot(&store).await?;
                        known_generation = snapshot.generation;
                        write_message(&mut writer, &AttentionSocketMessage::Snapshot { service: crate::compatibility::metadata(), local_turn: true, snapshot }).await?;
                    }
                    request => handle_mutation(&mut writer, &store, &operator_hash, request).await?,
                }
            }
            _ = interval.tick() => {
                let snapshot = read_snapshot(&store).await?;
                if snapshot.generation != known_generation {
                    write_message(&mut writer, &AttentionSocketMessage::AttentionChanged { generation: snapshot.generation }).await?;
                    known_generation = snapshot.generation;
                }
            }
        }
    }
}

async fn read_snapshot(store: &AttentionStore) -> Result<AttentionSnapshot, AttentionSocketError> {
    let store = store.clone();
    Ok(tokio::task::spawn_blocking(move || store.snapshot())
        .await
        .map_err(io::Error::other)??)
}

async fn handle_mutation(
    writer: &mut tokio::net::unix::OwnedWriteHalf,
    store: &AttentionStore,
    operator_hash: &str,
    request: ClientMessage,
) -> Result<(), AttentionSocketError> {
    let (request_id, capability) = match &request {
        ClientMessage::Upsert {
            request_id,
            capability,
            ..
        }
        | ClientMessage::SetEligible {
            request_id,
            capability,
            ..
        }
        | ClientMessage::Clear {
            request_id,
            capability,
            ..
        }
        | ClientMessage::ClearSeen {
            request_id,
            capability,
            ..
        }
        | ClientMessage::ClearStopped {
            request_id,
            capability,
            ..
        }
        | ClientMessage::ClearSession {
            request_id,
            capability,
            ..
        }
        | ClientMessage::ClearSessionKind {
            request_id,
            capability,
            ..
        } => (request_id.clone(), capability),
        ClientMessage::Snapshot => unreachable!("snapshot handled separately"),
    };
    if request_id.is_empty()
        || request_id.len() > 128
        || !verify_capability(operator_hash, capability)
    {
        return write_message(
            writer,
            &AttentionSocketMessage::MutationError {
                request_id,
                message: "operator capability is invalid".to_owned(),
            },
        )
        .await;
    }
    let store = store.clone();
    let result = tokio::task::spawn_blocking(move || match request {
        ClientMessage::Upsert {
            attention,
            local_turn,
            ..
        } => store.upsert_local(*attention, local_turn),
        ClientMessage::SetEligible { key, eligible, .. } => store.set_eligible(&key, eligible),
        ClientMessage::Clear { key, .. } => store.clear(&key),
        ClientMessage::ClearSeen {
            expected_generation,
            keys,
            ..
        } => store.clear_seen(expected_generation, &keys),
        ClientMessage::ClearStopped {
            expected_generation,
            keys,
            ..
        } => store.clear_stopped(expected_generation, &keys),
        ClientMessage::ClearSession { session_id, .. } => store.clear_session(&session_id),
        ClientMessage::ClearSessionKind {
            session_id, kind, ..
        } => store.clear_session_kind(&session_id, kind),
        ClientMessage::Snapshot => unreachable!("snapshot handled separately"),
    })
    .await
    .map_err(io::Error::other)?;
    let message = match result {
        Ok(snapshot) => AttentionSocketMessage::MutationResult {
            request_id,
            snapshot,
        },
        Err(error) => AttentionSocketMessage::MutationError {
            request_id,
            message: error.to_string(),
        },
    };
    write_message(writer, &message).await
}

async fn write_message(
    writer: &mut tokio::net::unix::OwnedWriteHalf,
    message: &AttentionSocketMessage,
) -> Result<(), AttentionSocketError> {
    writer.write_all(&serde_json::to_vec(message)?).await?;
    writer.write_all(b"\n").await?;
    Ok(())
}
