//! Authenticated local phone-control administration and controller sockets.

#[cfg(test)]
#[path = "socket_cut_tests.rs"]
mod cut_tests;

use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File, OpenOptions},
    io,
    net::Shutdown,
    os::unix::net::UnixStream as StdUnixStream,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use fs2::FileExt;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::{
    io::{AsyncBufRead, AsyncBufReadExt, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    sync::{Notify, mpsc, oneshot},
    task::JoinSet,
};

use super::{
    ActionEvidenceError, ActionEvidenceStore, MAX_FRAME, MAX_INTEGER, Request,
    authority::{Authority, EnrollmentStatus, LegacyScopeApproval, Refusal, Scope, random_hex},
    barrier::{BarrierBinding, CutoffError, ReceiverBarrier},
    barrier_log::CutoffKind,
    evidence::DetailRemoval,
    fixed,
    prepared_owner::{OwnerPreparedError, PreparedAdmission, PreparedOwner, Publication},
    source::PhoneSourceError,
    valid_string,
};
use crate::{
    PairingRegistry,
    operator_socket::{
        load_or_create_capability, remove_stale_socket, set_owner_only, token_sha256,
        verify_capability,
    },
    permissions::set_private_permissions,
    time::now_ms,
};

struct LockedListener {
    listener: UnixListener,
    _lock: SocketLock,
    operator_hash: String,
}

struct SocketLock(File);

impl Drop for SocketLock {
    fn drop(&mut self) {
        if let Err(error) = FileExt::unlock(&self.0) {
            eprintln!("phone-control socket lock release failed: {error}");
        }
    }
}

pub(crate) struct ReservedListener {
    path: PathBuf,
    lock: SocketLock,
    operator_hash: String,
    occupied: bool,
}

pub(crate) fn prepare_listener(path: PathBuf, capability: &Path) -> io::Result<ReservedListener> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("socket has no parent"))?;
    fs::create_dir_all(parent)?;
    set_private_permissions(parent, true)?;
    let lock_path = PathBuf::from(format!("{}.lock", path.display()));
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(&lock_path)?;
    set_private_permissions(&lock_path, false)?;
    lock.try_lock_exclusive()
        .map_err(|_| io::Error::new(io::ErrorKind::AddrInUse, "phone-control socket is owned"))?;
    let lock = SocketLock(lock);
    let token = load_or_create_capability(capability)?;
    let occupied = match fs::symlink_metadata(&path) {
        Ok(_) => true,
        Err(error) if error.kind() == io::ErrorKind::NotFound => false,
        Err(error) => return Err(error),
    };
    Ok(ReservedListener {
        path,
        lock,
        operator_hash: token_sha256(&token),
        occupied,
    })
}

impl ReservedListener {
    pub(super) async fn reserve(path: &Path, capability: &Path) -> io::Result<Self> {
        let path = path.to_owned();
        let capability = capability.to_owned();
        tokio::task::spawn_blocking(move || prepare_listener(path, &capability))
            .await
            .map_err(io::Error::other)?
    }

    async fn bind(self) -> io::Result<LockedListener> {
        let Self {
            path,
            lock,
            operator_hash,
            occupied,
        } = self;
        if occupied {
            if UnixStream::connect(&path).await.is_ok() {
                return Err(io::Error::new(
                    io::ErrorKind::AddrInUse,
                    "phone-control socket is live",
                ));
            }
            let owned_path = path.clone();
            tokio::task::spawn_blocking(move || remove_stale_socket(&owned_path))
                .await
                .map_err(io::Error::other)??;
        }
        let listener = UnixListener::bind(&path)?;
        tokio::task::spawn_blocking(move || set_owner_only(&path))
            .await
            .map_err(io::Error::other)??;
        Ok(LockedListener {
            listener,
            _lock: lock,
            operator_hash,
        })
    }
}

pub(super) struct ControllerRegistry {
    attached: Mutex<BTreeMap<String, ControllerEntry>>,
    barrier: Option<RegistrationBarrier>,
    changed: Notify,
    #[cfg(test)]
    allow_unbound_cutoff: bool,
}

impl Default for ControllerRegistry {
    fn default() -> Self {
        Self {
            attached: Mutex::new(BTreeMap::new()),
            barrier: None,
            changed: Notify::new(),
            #[cfg(test)]
            allow_unbound_cutoff: true,
        }
    }
}

struct RegistrationBarrier {
    generation: String,
    owner: Arc<ReceiverBarrier>,
}

struct ControllerEntry {
    sender: Option<mpsc::Sender<Dispatch>>,
    socket: Option<StdUnixStream>,
    gate_capable: bool,
    gate: Option<GateWitness>,
    used_gates: BTreeSet<String>,
    // A consumed dispatch slot is not a settled native gate. Keep its identity
    // until the exact owner result has been validated or the original socket cut.
    pending_gates: BTreeSet<String>,
}

impl ControllerEntry {
    fn can_register_gate(&self, gate_id: &str) -> bool {
        self.gate_capable
            && self.sender.is_some()
            && self.socket.is_some()
            && self.gate.is_none()
            && !self.used_gates.contains(gate_id)
            && self.used_gates.len() < 65_536
    }

    fn cut(&mut self) -> Result<(), Refusal> {
        // A failed shutdown must not leave the controller discoverable.
        self.sender = None;
        self.gate = None;
        if let Some(socket) = &self.socket {
            socket
                .shutdown(Shutdown::Both)
                .map_err(|_| Refusal::Unavailable)?;
        }
        self.socket = None;
        self.pending_gates.clear();
        Ok(())
    }
}

struct Dispatch {
    frame: Vec<u8>,
    response: oneshot::Sender<Vec<u8>>,
    gate: Option<GateWitness>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ActionCommit {
    v: u64,
    #[serde(rename = "type")]
    kind: String,
    controller_id: String,
    operation_id: String,
    gate_id: String,
    remaining_ms: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct QueuedCommit {
    v: u64,
    #[serde(rename = "type")]
    kind: String,
    controller_id: String,
    subject_id: String,
    operation_id: String,
    gate_id: String,
    remaining_ms: u64,
    grant_id: String,
    grant_revision: u64,
    receiver_identity: String,
}

#[derive(Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
struct GateWitness {
    v: u64,
    #[serde(rename = "type")]
    kind: String,
    controller_id: String,
    operation_id: String,
    gate_id: String,
}

fn dispatch_gate(
    id: &str,
    frame: &[u8],
    kind: Option<&str>,
) -> Result<Option<GateWitness>, Refusal> {
    let (controller_id, operation_id, gate_id) = match kind {
        Some("action_commit") => {
            let commit: ActionCommit =
                serde_json::from_slice(frame).map_err(|_| Refusal::Malformed)?;
            if commit.v != 2
                || commit.kind != "action_commit"
                || commit.controller_id != id
                || fixed::<16>(&commit.operation_id).is_err()
                || fixed::<16>(&commit.gate_id).is_err()
                || commit.gate_id == "00".repeat(16)
                || !(1..=5000).contains(&commit.remaining_ms)
            {
                return Err(Refusal::Malformed);
            }
            (commit.controller_id, commit.operation_id, commit.gate_id)
        }
        Some("queued_commit") => {
            let commit: QueuedCommit =
                serde_json::from_slice(frame).map_err(|_| Refusal::Malformed)?;
            if commit.v != 2
                || commit.kind != "queued_commit"
                || commit.controller_id != id
                || fixed::<16>(&commit.subject_id).is_err()
                || fixed::<16>(&commit.operation_id).is_err()
                || fixed::<16>(&commit.gate_id).is_err()
                || fixed::<16>(&commit.grant_id).is_err()
                || fixed::<32>(&commit.receiver_identity).is_err()
                || commit.grant_revision == 0
                || commit.grant_revision > MAX_INTEGER
                || commit.gate_id == "00".repeat(16)
                || !(1..=5000).contains(&commit.remaining_ms)
            {
                return Err(Refusal::Malformed);
            }
            (commit.controller_id, commit.operation_id, commit.gate_id)
        }
        _ => return Ok(None),
    };
    Ok(Some(GateWitness {
        v: 2,
        kind: "gate_use".into(),
        controller_id,
        operation_id,
        gate_id,
    }))
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum ReadResponse {
    Error {
        v: u64,
        code: String,
    },
    SessionPage {
        v: u64,
        controller_id: String,
        subject_id: String,
        operation_id: String,
        revision: u64,
        status: String,
        #[serde(default, deserialize_with = "deserialize_present")]
        stop_turn_id: Option<String>,
        #[serde(default)]
        settings: Box<ReadSettings>,
        #[serde(default, deserialize_with = "deserialize_permission")]
        current_permission: Option<Box<ReadPermission>>,
        #[serde(default, deserialize_with = "deserialize_current_interactions")]
        current_interactions: Option<Box<ReadCurrentInteractions>>,
        #[serde(default, deserialize_with = "deserialize_present")]
        queue: Option<Box<ReadQueue>>,
        entries: Vec<ReadEntry>,
        next_before: u64,
        complete: bool,
        source: HistorySource,
    },
    SessionSettings {
        v: u64,
        controller_id: String,
        subject_id: String,
        operation_id: String,
        revision: u64,
        options: Vec<ReadSettingChoice>,
        #[serde(default, deserialize_with = "deserialize_present")]
        turn: Option<ReadTurnSettings>,
    },
}

fn deserialize_present<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Deserialize<'de>,
{
    T::deserialize(deserializer).map(Some)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadQueue {
    revision: u64,
    #[serde(rename = "paused")]
    _paused: bool,
    #[serde(rename = "uncertain")]
    _uncertain: bool,
    entries: Vec<ReadQueueEntry>,
    #[serde(default, deserialize_with = "deserialize_present")]
    active: Option<ReadQueueActive>,
    #[serde(default, deserialize_with = "deserialize_present")]
    replacement: Option<ReadQueueReplacement>,
    #[serde(default, deserialize_with = "deserialize_present")]
    stop: Option<ReadQueueStop>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadQueueEntry {
    id: String,
    text: String,
    truncated: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadQueueActive {
    entry: ReadQueueEntry,
    status: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadQueueReplacement {
    entry: ReadQueueEntry,
    status: String,
    cancellation: String,
    #[serde(default, deserialize_with = "deserialize_present")]
    target_turn_id: Option<String>,
    #[serde(default, deserialize_with = "deserialize_present")]
    phone_operation_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadQueueStop {
    target_turn_id: String,
    status: String,
}

impl ReadQueueEntry {
    fn valid(&self) -> bool {
        fixed::<16>(&self.id).is_ok() && valid_string(&self.text) && self.text.len() <= 512
    }
}

impl ReadQueue {
    fn valid(&self, complete: bool) -> bool {
        let mut ids = std::collections::HashSet::new();
        self.revision <= MAX_INTEGER
            && self.stop.as_ref().is_none_or(|stop| {
                matches!(fixed::<16>(&stop.target_turn_id), Ok(bytes) if bytes != [0; 16])
                    && matches!(
                        stop.status.as_str(),
                        "requesting"
                            | "requested"
                            | "acknowledged"
                            | "completed"
                            | "failed"
                            | "not_sent"
                            | "unknown"
                            | "vetoed"
                    )
            })
            && self.entries.len() <= 20
            && self.entries.iter().all(|entry| {
                entry.valid() && (!complete || !entry.truncated) && ids.insert(&entry.id)
            })
            && self.active.as_ref().is_none_or(|active| {
                active.entry.valid()
                    && (!complete || !active.entry.truncated)
                    && !ids.contains(&active.entry.id)
                    && matches!(
                        active.status.as_str(),
                        "admitting" | "dispatched" | "not_sent" | "uncertain"
                    )
            })
            && self.replacement.as_ref().is_none_or(|replacement| {
                replacement.entry.valid()
                    && (!complete || !replacement.entry.truncated)
                    && !ids.contains(&replacement.entry.id)
                    && match (&replacement.target_turn_id, &replacement.phone_operation_id) {
                        (None, None) => true,
                        (Some(target), Some(operation)) => {
                            matches!(fixed::<16>(target), Ok(bytes) if bytes != [0; 16])
                                && matches!(fixed::<16>(operation), Ok(bytes) if bytes != [0; 16])
                        }
                        _ => false,
                    }
                    && matches!(
                        replacement.status.as_str(),
                        "cancelling"
                            | "acknowledged"
                            | "admitting"
                            | "dispatched"
                            | "unsent"
                            | "uncertain"
                    )
                    && matches!(
                        replacement.cancellation.as_str(),
                        "requesting"
                            | "requested"
                            | "acknowledged"
                            | "completed"
                            | "not_sent"
                            | "unknown"
                    )
            })
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadPermission {
    title: String,
    options: Vec<String>,
    incomplete: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadCurrentInteractions {
    entries: Vec<ReadEntry>,
    incomplete: bool,
}

impl ReadCurrentInteractions {
    fn valid(&self, entries: &[ReadEntry], complete: bool) -> bool {
        let mut previous = 0;
        self.entries.len() <= 50
            && (self.incomplete || !self.entries.is_empty())
            && (!complete || !self.incomplete)
            && self.entries.iter().all(|entry| {
                let Some(seq) = entry.valid_sequence() else {
                    return false;
                };
                let valid = entry.is_current_interaction()
                    && (!entry.truncated() || self.incomplete)
                    && seq > previous
                    && !entries
                        .iter()
                        .any(|history| history.valid_sequence() == Some(seq) && history != entry);
                previous = seq;
                valid
            })
    }
}

fn deserialize_current_interactions<'de, D>(
    deserializer: D,
) -> Result<Option<Box<ReadCurrentInteractions>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    ReadCurrentInteractions::deserialize(deserializer).map(|current| Some(Box::new(current)))
}

fn deserialize_permission<'de, D>(deserializer: D) -> Result<Option<Box<ReadPermission>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    ReadPermission::deserialize(deserializer).map(|permission| Some(Box::new(permission)))
}

impl ReadPermission {
    fn valid(&self) -> bool {
        valid_string(&self.title)
            && self.options.len() <= 50
            && self.options.iter().all(|label| valid_string(label))
            && self.options.iter().map(String::len).sum::<usize>() <= 16_384
            && (self.incomplete
                || (!self.title.is_empty()
                    && !self.options.is_empty()
                    && self.options.iter().all(|label| !label.is_empty())))
    }
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadSettings {
    model: String,
    effort: String,
    mode: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadTurnSettings {
    id: String,
    settings: ReadSettings,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadSettingChoice {
    category: String,
    name: String,
    choices: Vec<String>,
    selected: usize,
}

impl ReadSettingChoice {
    fn valid(&self) -> bool {
        let label = |value: &str| {
            !value.is_empty() && value.len() <= 256 && !value.chars().any(|c| c.is_ascii_control())
        };
        let mut seen = std::collections::HashSet::new();
        label(&self.name)
            && (1..=50).contains(&self.choices.len())
            && (1..=self.choices.len()).contains(&self.selected)
            && self
                .choices
                .iter()
                .all(|value| label(value) && seen.insert(value))
    }
}

impl ReadSettings {
    fn valid(&self) -> bool {
        [&self.model, &self.effort, &self.mode]
            .iter()
            .all(|value| value.len() <= 256 && !value.chars().any(|c| c.is_ascii_control()))
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct HistorySource {
    replay: ReplaySource,
    #[serde(rename = "archive")]
    _archive: ArchiveSource,
    redaction: RedactionSource,
    missing: bool,
    truncated: bool,
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum ReplaySource {
    Unverified,
    NotApplicable,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum ArchiveSource {
    Unavailable,
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum RedactionSource {
    Present,
    Unknown,
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum QuestionMode {
    Default,
    Plan,
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum ReadEntry {
    Message {
        seq: u64,
        role: String,
        text: String,
        truncated: bool,
    },
    Tool {
        seq: u64,
        id: String,
        title: String,
        status: String,
        content: String,
        truncated: bool,
    },
    Question {
        seq: u64,
        request_id: String,
        question: String,
        options: Vec<ReadOption>,
        #[serde(rename = "mode")]
        _mode: QuestionMode,
        #[serde(rename = "multi_select")]
        _multi_select: bool,
        truncated: bool,
    },
    Plan {
        seq: u64,
        request_id: String,
        text: String,
        truncated: bool,
    },
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct ReadOption {
    label: String,
    description: String,
    preview: String,
}

impl ReadEntry {
    fn is_current_interaction(&self) -> bool {
        matches!(self, Self::Question { .. } | Self::Plan { .. })
    }

    fn truncated(&self) -> bool {
        match self {
            Self::Message { truncated, .. }
            | Self::Tool { truncated, .. }
            | Self::Question { truncated, .. }
            | Self::Plan { truncated, .. } => *truncated,
        }
    }

    fn valid_sequence(&self) -> Option<u64> {
        let (seq, valid) = match self {
            Self::Message {
                seq, role, text, ..
            } => (
                *seq,
                matches!(role.as_str(), "user" | "assistant") && valid_string(text),
            ),
            Self::Tool {
                seq,
                id,
                title,
                status,
                content,
                ..
            } => (
                *seq,
                valid_string(id)
                    && valid_string(title)
                    && valid_string(content)
                    && matches!(
                        status.as_str(),
                        "pending"
                            | "in_progress"
                            | "completed"
                            | "failed"
                            | "cancelled"
                            | "unknown"
                    ),
            ),
            Self::Question {
                seq,
                request_id,
                question,
                options,
                ..
            } => (
                *seq,
                valid_string(request_id)
                    && valid_string(question)
                    && options.len() <= 50
                    && options.iter().all(|option| {
                        valid_string(&option.label)
                            && valid_string(&option.description)
                            && valid_string(&option.preview)
                    }),
            ),
            Self::Plan {
                seq,
                request_id,
                text,
                ..
            } => (*seq, valid_string(request_id) && valid_string(text)),
        };
        (valid && seq > 0 && seq <= MAX_INTEGER).then_some(seq)
    }
}

fn valid_page_entries(entries: &[ReadEntry], before: u64, limit: usize) -> bool {
    let mut previous = 0;
    entries.len() <= limit
        && entries.iter().all(|entry| {
            let Some(seq) = entry.valid_sequence() else {
                return false;
            };
            let valid = seq > previous && (before == 0 || seq < before);
            previous = seq;
            valid
        })
}

#[allow(clippy::too_many_lines)]
pub(super) fn validate_read_response(bytes: &[u8], request: &Request) -> Result<Value, Refusal> {
    if bytes.len() >= MAX_FRAME {
        return Err(Refusal::Unavailable);
    }
    let response: ReadResponse = serde_json::from_slice(bytes).map_err(|_| Refusal::Unavailable)?;
    match response {
        ReadResponse::Error { v: 1, code } => Err(match code.as_str() {
            "unauthenticated" => Refusal::Unauthenticated,
            "expired" => Refusal::Expired,
            "revoked" => Refusal::Revoked,
            "out_of_scope" => Refusal::OutOfScope,
            "stale_subject" => Refusal::StaleSubject,
            "malformed" => Refusal::Malformed,
            "unsupported" => Refusal::Unsupported,
            _ => Refusal::Unavailable,
        }),
        ReadResponse::SessionPage {
            v: 2,
            controller_id,
            subject_id,
            operation_id,
            revision,
            status,
            stop_turn_id,
            settings,
            current_permission,
            current_interactions,
            queue,
            entries,
            next_before,
            complete,
            source,
        } => {
            let (before, limit) = if request.action == 57 {
                let query = super::run_session_query(request).map_err(|_| Refusal::Unavailable)?;
                (query.before, usize::from(query.limit))
            } else {
                let payload = fixed::<10>(&request.payload).map_err(|_| Refusal::Unavailable)?;
                let mut before_bytes = [0_u8; 8];
                before_bytes.copy_from_slice(&payload[..8]);
                (
                    u64::from_be_bytes(before_bytes),
                    usize::from(u16::from_be_bytes([payload[8], payload[9]])),
                )
            };
            if controller_id != request.controller_id
                || subject_id != request.subject_id
                || operation_id != request.operation_id
                || revision == 0
                || revision > MAX_INTEGER
                || !settings.valid()
                || stop_turn_id.as_ref().is_some_and(|turn| {
                    !matches!(fixed::<16>(turn), Ok(bytes) if bytes != [0; 16])
                        || !matches!(
                            status.as_str(),
                            "admitting"
                                | "preparing"
                                | "prompting"
                                | "running"
                                | "waiting_permission"
                                | "cancelling"
                        )
                })
                || queue.as_ref().is_some_and(|queue| !queue.valid(complete))
                || current_permission.as_ref().is_some_and(|permission| {
                    status != "waiting_permission"
                        || !permission.valid()
                        || (complete && permission.incomplete)
                })
                || current_interactions
                    .as_ref()
                    .is_some_and(|current| !current.valid(&entries, complete))
                || (request.expected_revision != 0 && revision != request.expected_revision)
                || !valid_page_entries(&entries, before, limit)
                || (complete
                    && (source.replay != ReplaySource::NotApplicable
                        || source.redaction != RedactionSource::Unknown
                        || source.missing
                        || source.truncated))
                || next_before > MAX_INTEGER
                || (next_before != 0 && before != 0 && next_before >= before)
                || (next_before != 0
                    && entries
                        .first()
                        .and_then(ReadEntry::valid_sequence)
                        .is_some_and(|seq| next_before > seq))
                || (next_before != 0
                    && !source.missing
                    && entries
                        .first()
                        .and_then(ReadEntry::valid_sequence)
                        .is_none_or(|seq| next_before < seq))
                || !matches!(
                    status.as_str(),
                    "starting"
                        | "ready"
                        | "admitting"
                        | "configuring"
                        | "preparing"
                        | "prompting"
                        | "running"
                        | "waiting_permission"
                        | "cancelling"
                        | "error"
                )
            {
                return Err(Refusal::Unavailable);
            }
            serde_json::from_slice(bytes).map_err(|_| Refusal::Unavailable)
        }
        ReadResponse::SessionSettings {
            v: 1,
            controller_id,
            subject_id,
            operation_id,
            revision,
            options,
            turn,
        } => {
            let mut last = 0;
            if request.action != 12
                || controller_id != request.controller_id
                || subject_id != request.subject_id
                || operation_id != request.operation_id
                || revision == 0
                || revision != request.expected_revision
                || options.len() > 3
                || turn.as_ref().is_some_and(|turn| {
                    !matches!(fixed::<16>(&turn.id), Ok(bytes) if bytes != [0; 16])
                        || !turn.settings.valid()
                })
                || !options.iter().all(|option| {
                    let rank = match option.category.as_str() {
                        "model" => 1,
                        "thought_level" => 2,
                        "mode" => 3,
                        _ => 0,
                    };
                    let valid = rank > last && option.valid();
                    last = rank;
                    valid
                })
            {
                return Err(Refusal::Unavailable);
            }
            serde_json::from_slice(bytes).map_err(|_| Refusal::Unavailable)
        }
        _ => Err(Refusal::Unavailable),
    }
}

impl ControllerRegistry {
    pub(super) fn new(registration: Option<(String, ReceiverBarrier)>) -> Self {
        Self {
            attached: Mutex::new(BTreeMap::new()),
            barrier: registration.map(|(generation, owner)| RegistrationBarrier {
                generation,
                owner: Arc::new(owner),
            }),
            changed: Notify::new(),
            #[cfg(test)]
            allow_unbound_cutoff: false,
        }
    }

    #[cfg(test)]
    fn test_admin() -> Self {
        Self {
            attached: Mutex::new(BTreeMap::new()),
            barrier: None,
            changed: Notify::new(),
            allow_unbound_cutoff: true,
        }
    }

    fn attach(
        &self,
        sender: mpsc::Sender<Dispatch>,
        socket: StdUnixStream,
    ) -> Result<String, Refusal> {
        let insert = || {
            let mut attached = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
            for _ in 0..8 {
                let id = random_hex(16)?;
                if id != "00".repeat(16) && !attached.contains_key(&id) {
                    attached.insert(
                        id.clone(),
                        ControllerEntry {
                            sender: Some(sender),
                            socket: Some(socket),
                            // A read attachment is not a registered admission gate.
                            // Send remains unavailable until .4.5 supplies one.
                            gate_capable: false,
                            gate: None,
                            used_gates: BTreeSet::new(),
                            pending_gates: BTreeSet::new(),
                        },
                    );
                    return Ok(id);
                }
            }
            Err(Refusal::Unavailable)
        };
        match &self.barrier {
            Some(barrier) => barrier
                .owner
                .register(&barrier.generation, insert)
                .map_err(|_| Refusal::Unavailable)?,
            None => insert(),
        }
    }

    fn activate(&self, id: &str) -> Result<String, Refusal> {
        let barrier = self.barrier.as_ref().ok_or(Refusal::Unavailable)?;
        let result = barrier
            .owner
            .register(&barrier.generation, || {
                let mut attached = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
                let entry = attached.get_mut(id).ok_or(Refusal::StaleSubject)?;
                if entry.sender.is_none() || entry.socket.is_none() || entry.gate_capable {
                    return Err(Refusal::Unavailable);
                }
                entry.gate_capable = true;
                Ok(barrier.generation.clone())
            })
            .map_err(|_| Refusal::Unavailable)?;
        if result.is_ok() {
            self.changed.notify_waiters();
        }
        result
    }

    pub(super) fn write_capable(&self, id: &str) -> bool {
        self.attached.lock().is_ok_and(|entries| {
            entries.get(id).is_some_and(|entry| {
                entry.sender.is_some() && entry.socket.is_some() && entry.gate_capable
            })
        })
    }

    pub(super) fn any_write_capable(&self) -> bool {
        self.attached.lock().is_ok_and(|entries| {
            entries
                .values()
                .any(|entry| entry.sender.is_some() && entry.socket.is_some() && entry.gate_capable)
        })
    }

    pub(super) async fn wait_for_write_capable(&self, timeout: Duration) -> bool {
        let deadline = tokio::time::Instant::now() + timeout;
        loop {
            let notified = self.changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.any_write_capable() {
                return true;
            }
            if tokio::time::timeout_at(deadline, notified).await.is_err() {
                return self.any_write_capable();
            }
        }
    }

    pub(super) fn cut_controller(&self, id: &str) -> Result<(), Refusal> {
        let mut attached = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
        attached.get_mut(id).ok_or(Refusal::StaleSubject)?.cut()
    }

    /// Bind one gate to this exact connection while authority is checked under
    /// the same generation exclusion used by invalidation and cutoff.
    pub(super) fn register_gate<T>(
        &self,
        id: &str,
        operation_id: &str,
        gate_id: &str,
        authorize: impl FnOnce(&str, &BarrierBinding) -> Result<T, Refusal>,
    ) -> Result<T, Refusal> {
        if fixed::<16>(operation_id).is_err()
            || fixed::<16>(gate_id).is_err()
            || operation_id == "00".repeat(16)
            || gate_id == "00".repeat(16)
        {
            return Err(Refusal::Malformed);
        }
        let barrier = self.barrier.as_ref().ok_or(Refusal::Unavailable)?;
        let result = barrier.owner.register(&barrier.generation, || {
            let original_sender = {
                let attached = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
                let entry = attached.get(id).ok_or(Refusal::StaleSubject)?;
                if !entry.can_register_gate(gate_id) {
                    return Err(Refusal::Unavailable);
                }
                entry.sender.clone().ok_or(Refusal::Unavailable)?
            };
            // Reads take authority before the registry; do not invert that order.
            let authorized = authorize(&barrier.generation, barrier.owner.binding())?;
            let mut attached = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
            let entry = attached.get_mut(id).ok_or(Refusal::StaleSubject)?;
            if !entry.can_register_gate(gate_id)
                || entry
                    .sender
                    .as_ref()
                    .is_none_or(|sender| !sender.same_channel(&original_sender))
            {
                return Err(Refusal::Unavailable);
            }
            entry.used_gates.insert(gate_id.to_owned());
            entry.pending_gates.insert(gate_id.to_owned());
            entry.gate = Some(GateWitness {
                v: 2,
                kind: "gate_use".into(),
                controller_id: id.to_owned(),
                operation_id: operation_id.to_owned(),
                gate_id: gate_id.to_owned(),
            });
            Ok(authorized)
        });
        if let Ok(result) = result {
            result
        } else {
            // A post-operation barrier validation failure never publishes a gate.
            if let Ok(mut attached) = self.attached.lock()
                && let Some(entry) = attached.get_mut(id)
                && entry
                    .gate
                    .as_ref()
                    .is_some_and(|gate| gate.gate_id == gate_id)
            {
                entry.gate = None;
            }
            Err(Refusal::Unavailable)
        }
    }

    /// The caller has validated the exact final owner result, not merely the
    /// gate-use witness. Retain the one-use replay identity.
    pub(super) fn settle_gate(&self, id: &str, gate_id: &str) -> Result<(), Refusal> {
        let mut attached = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
        let entry = attached.get_mut(id).ok_or(Refusal::StaleSubject)?;
        if !entry.used_gates.contains(gate_id) {
            return Err(Refusal::Unavailable);
        }
        entry.pending_gates.remove(gate_id);
        Ok(())
    }

    pub(super) fn cutoff<T>(
        &self,
        kind: CutoffKind,
        device_id: &str,
        operation: impl FnOnce() -> Result<T, Refusal>,
    ) -> Result<T, Refusal> {
        #[cfg(test)]
        if self.allow_unbound_cutoff {
            self.cut_all()?;
            return operation();
        }
        let barrier = self.barrier.as_ref().ok_or(Refusal::Unavailable)?;
        barrier
            .owner
            .cutoff(
                &barrier.generation,
                kind,
                device_id,
                || self.cut_all(),
                operation,
            )
            .map_err(|error| match error {
                CutoffError::Barrier(_) => Refusal::Unavailable,
                CutoffError::Operation(error) => error,
            })
    }

    pub(super) fn invalidate<T>(
        &self,
        operation: impl FnOnce() -> Result<T, Refusal>,
    ) -> Result<T, Refusal> {
        #[cfg(test)]
        if self.allow_unbound_cutoff {
            self.cut_all()?;
            return operation();
        }
        let barrier = self.barrier.as_ref().ok_or(Refusal::Unavailable)?;
        barrier
            .owner
            .invalidate(&barrier.generation, || self.cut_all(), operation)
            .map_err(|error| match error {
                CutoffError::Barrier(_) => Refusal::Unavailable,
                CutoffError::Operation(error) => error,
            })
    }

    pub(super) fn replace_period_if<T>(
        &self,
        existing: impl FnOnce() -> Result<bool, Refusal>,
        operation: impl FnOnce() -> Result<T, Refusal>,
    ) -> Result<T, Refusal> {
        let cut = || {
            if existing()? {
                // Registration is excluded by the same barrier. An idle write
                // attachment has no old native gate to cut and can keep the
                // exact reviewed controller/subject identity for inline proof.
                self.cut_matching(|entry| {
                    entry.gate_capable
                        && (entry.gate.is_some()
                            || !entry.pending_gates.is_empty()
                            || (entry.sender.is_none() && entry.socket.is_some()))
                })?;
            }
            Ok(())
        };
        match &self.barrier {
            Some(barrier) => barrier
                .owner
                .invalidate(&barrier.generation, cut, operation)
                .map_err(|error| match error {
                    CutoffError::Barrier(_) => Refusal::Unavailable,
                    CutoffError::Operation(error) => error,
                }),
            // Without a barrier this registry cannot register any write gate.
            None => cut().and_then(|()| operation()),
        }
    }

    pub(super) fn list_after(&self, after: &str, limit: usize) -> Result<Vec<String>, Refusal> {
        let entries = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
        Ok(entries
            .iter()
            .filter(|(id, entry)| id.as_str() > after && entry.sender.is_some())
            .take(limit)
            .map(|(id, _)| id.clone())
            .collect())
    }

    pub(super) fn contains(&self, id: &str) -> bool {
        self.attached
            .lock()
            .is_ok_and(|entries| entries.get(id).is_some_and(|entry| entry.sender.is_some()))
    }

    pub(super) async fn dispatch(&self, id: &str, frame: Vec<u8>) -> Result<Vec<u8>, Refusal> {
        let kind = serde_json::from_slice::<Value>(&frame)
            .ok()
            .and_then(|value| value["type"].as_str().map(str::to_owned));
        {
            let attached = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
            let entry = attached.get(id).ok_or(Refusal::StaleSubject)?;
            if entry.sender.is_none() {
                return Err(Refusal::StaleSubject);
            }
            if matches!(
                kind.as_deref(),
                Some(
                    "send_prompt"
                        | "answer_question"
                        | "stop_turn"
                        | "stop_and_send"
                        | "dispatch_replacement"
                        | "set_setting"
                        | "queue_cancel"
                        | "queue_move"
                        | "queue_replace"
                        | "queue_continue"
                        | "action_commit"
                        | "queued_commit"
                )
            ) && !entry.gate_capable
            {
                return Err(Refusal::Unavailable);
            }
        }
        let gate = dispatch_gate(id, &frame, kind.as_deref())?;
        let sender = {
            let mut attached = self.attached.lock().map_err(|_| Refusal::Unavailable)?;
            let entry = attached.get_mut(id).ok_or(Refusal::StaleSubject)?;
            let sender = entry.sender.clone().ok_or(Refusal::StaleSubject)?;
            if matches!(
                kind.as_deref(),
                Some(
                    "send_prompt"
                        | "answer_question"
                        | "stop_turn"
                        | "stop_and_send"
                        | "dispatch_replacement"
                        | "set_setting"
                        | "queue_cancel"
                        | "queue_move"
                        | "queue_replace"
                        | "queue_continue"
                        | "action_commit"
                        | "queued_commit"
                )
            ) && !entry.gate_capable
            {
                return Err(Refusal::Unavailable);
            }
            if let Some(expected) = &gate {
                if entry.gate.as_ref() != Some(expected) {
                    return Err(Refusal::Unavailable);
                }
                entry.gate = None;
            }
            sender
        };
        let (response, received) = oneshot::channel();
        sender
            .try_send(Dispatch {
                frame,
                response,
                gate,
            })
            .map_err(|_| Refusal::Unavailable)?;
        tokio::time::timeout(Duration::from_secs(10), received)
            .await
            .map_err(|_| Refusal::Unavailable)?
            .map_err(|_| Refusal::Unavailable)
    }

    /// Cut every retained original socket, retaining failed handles for retry.
    /// This does not block new attachments or prove a pending action had no effect;
    /// a caller must separately serialize registration and durable invalidation.
    pub(super) fn cut_all(&self) -> Result<(), Refusal> {
        self.cut_matching(|_| true)
    }

    fn cut_matching(&self, matches: impl Fn(&ControllerEntry) -> bool) -> Result<(), Refusal> {
        let (mut entries, mut failed) = match self.attached.lock() {
            Ok(entries) => (entries, false),
            Err(error) => (error.into_inner(), true),
        };
        for entry in entries.values_mut().filter(|entry| matches(entry)) {
            failed |= entry.cut().is_err();
        }
        if failed {
            Err(Refusal::Unavailable)
        } else {
            Ok(())
        }
    }
}

impl Drop for ControllerRegistry {
    fn drop(&mut self) {
        if self.cut_all().is_err() {
            eprintln!("phone controller shutdown failed");
        }
    }
}

struct Registration {
    registry: Arc<ControllerRegistry>,
    id: String,
}

impl Drop for Registration {
    fn drop(&mut self) {
        let mut attached = match self.registry.attached.lock() {
            Ok(attached) => attached,
            Err(error) => {
                eprintln!("phone controller registry unavailable during detach");
                error.into_inner()
            }
        };
        if let Some(active) = attached.get_mut(&self.id)
            && active.cut().is_err()
        {
            eprintln!("phone controller shutdown failed; connection retained");
        }
    }
}

pub(super) struct ControllerSocket {
    socket: LockedListener,
    registry: Arc<ControllerRegistry>,
}

impl ControllerSocket {
    pub(super) async fn bind(
        path: &Path,
        capability: &Path,
        registry: Arc<ControllerRegistry>,
    ) -> io::Result<Self> {
        Ok(Self {
            socket: ReservedListener::reserve(path, capability)
                .await?
                .bind()
                .await?,
            registry,
        })
    }

    pub(super) async fn serve(self) -> io::Result<()> {
        let mut clients = JoinSet::new();
        loop {
            tokio::select! {
                accepted = self.socket.listener.accept() => {
                    let (stream, _) = accepted?;
                    if clients.len() >= 64 { continue; }
                    let hash = self.socket.operator_hash.clone();
                    let registry = self.registry.clone();
                    clients.spawn(async move { serve_controller(stream, &hash, registry).await });
                }
                Some(_) = clients.join_next(), if !clients.is_empty() => {}
            }
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Attach {
    v: u64,
    #[serde(rename = "type")]
    kind: String,
    capability: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Register {
    v: u64,
    #[serde(rename = "type")]
    kind: String,
    controller_id: String,
    nonce: String,
}

async fn finish_registration(
    reader: &mut (impl AsyncBufRead + Unpin),
    writer: &mut (impl AsyncWrite + Unpin),
    registry: &ControllerRegistry,
    id: &str,
    wants_registration: bool,
) -> io::Result<()> {
    let namespace = std::fs::read_link("/proc/self/ns/pid")
        .ok()
        .and_then(|path| path.into_os_string().into_string().ok())
        .filter(|value| {
            value.len() > 6
                && value.starts_with("pid:[")
                && value.ends_with(']')
                && value[5..value.len() - 1]
                    .bytes()
                    .all(|byte| byte.is_ascii_digit())
        });
    let offer = registry
        .barrier
        .as_ref()
        .filter(|_| wants_registration)
        .zip(namespace);
    let response = if let Some((barrier, namespace)) = &offer {
        json!({"v":1,"type":"registration_offer","controller_id":id,
            "generation":barrier.generation,"receiver_pid":std::process::id(),"receiver_namespace":namespace})
    } else {
        json!({"v":1,"type":"attached","controller_id":id})
    };
    writer
        .write_all(&serde_json::to_vec(&response).map_err(io::Error::other)?)
        .await?;
    writer.write_all(b"\n").await?;
    if offer.is_some() {
        let request = tokio::time::timeout(Duration::from_secs(5), read_frame(reader))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "registration timed out"))??;
        let request: Register = serde_json::from_slice(&request)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid registration"))?;
        if request.v != 1
            || request.kind != "register"
            || request.controller_id != id
            || fixed::<16>(&request.nonce).is_err()
            || request.nonce == "00".repeat(16)
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid registration",
            ));
        }
        let generation = registry
            .activate(id)
            .map_err(|_| io::Error::other("registration unavailable"))?;
        let response = json!({"v":1,"type":"registered","controller_id":id,
            "generation":generation,"nonce":request.nonce});
        writer
            .write_all(&serde_json::to_vec(&response).map_err(io::Error::other)?)
            .await?;
        writer.write_all(b"\n").await?;
    }
    Ok(())
}

async fn serve_controller(
    stream: UnixStream,
    hash: &str,
    registry: Arc<ControllerRegistry>,
) -> io::Result<()> {
    let stream = stream.into_std()?;
    let shutdown_socket = stream.try_clone()?;
    let stream = UnixStream::from_std(stream)?;
    let (reader, mut writer) = stream.into_split();
    let mut reader = BufReader::new(reader);
    let bytes = tokio::time::timeout(Duration::from_secs(5), read_frame(&mut reader))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "attach timed out"))??;
    let (sender, mut requests) = mpsc::channel::<Dispatch>(1);
    let mut wants_registration = false;
    let result = match serde_json::from_slice::<Attach>(&bytes) {
        Err(_) => Err(Refusal::Malformed),
        Ok(request)
            if request.v > MAX_INTEGER
                || !valid_string(&request.kind)
                || !valid_string(&request.capability) =>
        {
            Err(Refusal::Malformed)
        }
        Ok(request)
            if request.v != 1 || !matches!(request.kind.as_str(), "attach" | "attach_write") =>
        {
            Err(Refusal::Unsupported)
        }
        Ok(request) if !verify_capability(hash, &request.capability) => {
            Err(Refusal::Unauthenticated)
        }
        Ok(request) => {
            wants_registration = request.kind == "attach_write";
            registry.attach(sender, shutdown_socket)
        }
    };
    let id = match result {
        Ok(id) => id,
        Err(error) => {
            let response = json!({"v":1,"type":"error","code":error.code()});
            writer
                .write_all(&serde_json::to_vec(&response).map_err(io::Error::other)?)
                .await?;
            writer.write_all(b"\n").await?;
            return Ok(());
        }
    };
    let _registration = Registration {
        registry: registry.clone(),
        id: id.clone(),
    };
    finish_registration(&mut reader, &mut writer, &registry, &id, wants_registration).await?;
    loop {
        let mut byte = [0; 1];
        tokio::select! {
            unsolicited = reader.read(&mut byte) => {
                unsolicited?;
                return Ok(());
            }
            Some(dispatch) = requests.recv() => {
                if dispatch.response.is_closed() {
                    continue;
                }
                let delivery = async {
                    writer.write_all(&dispatch.frame).await?;
                    writer.write_all(b"\n").await?;
                    let first = read_frame(&mut reader).await?;
                    if let Some(expected) = dispatch.gate {
                        let value: Value = serde_json::from_slice(&first)
                            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid gate response"))?;
                        if value["type"] == "gate_use" {
                            let actual: GateWitness = serde_json::from_slice(&first)
                                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid gate witness"))?;
                            if actual != expected {
                                return Err(io::Error::new(io::ErrorKind::InvalidData, "mismatched gate witness"));
                            }
                            return read_frame(&mut reader).await;
                        }
                        if value["type"] != "error"
                            && !(value["type"] == "action_result" && value["state"] == "fenced_no_effect")
                        {
                            return Err(io::Error::new(io::ErrorKind::InvalidData, "missing gate witness"));
                        }
                    }
                    Ok(first)
                };
                let bytes = tokio::time::timeout(Duration::from_secs(8), delivery).await
                    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "controller response timed out"))??;
                if dispatch.response.send(bytes).is_err() {
                    return Ok(());
                }
            }
            else => return Ok(()),
        }
    }
}

pub(super) struct AdminSocket {
    socket: LockedListener,
    authority: Arc<Authority>,
    pairing: Arc<PairingRegistry>,
    controllers: Arc<ControllerRegistry>,
    prepared: Option<PreparedOwner>,
    evidence: Option<Arc<Result<ActionEvidenceStore, ActionEvidenceError>>>,
}

impl AdminSocket {
    #[cfg(test)]
    pub(super) async fn bind(
        path: &Path,
        capability: &Path,
        authority: Arc<Authority>,
        pairing: Arc<PairingRegistry>,
        controllers: Arc<ControllerRegistry>,
    ) -> io::Result<Self> {
        Self::bind_reserved(
            ReservedListener::reserve(path, capability).await?,
            authority,
            pairing,
            controllers,
        )
        .await
    }

    pub(super) async fn bind_reserved(
        listener: ReservedListener,
        authority: Arc<Authority>,
        pairing: Arc<PairingRegistry>,
        controllers: Arc<ControllerRegistry>,
    ) -> io::Result<Self> {
        Ok(Self {
            socket: listener.bind().await?,
            authority,
            pairing,
            controllers,
            prepared: None,
            evidence: None,
        })
    }

    pub(super) fn with_prepared(mut self, prepared: Option<PreparedOwner>) -> Self {
        self.prepared = prepared;
        self
    }

    pub(super) fn with_evidence(
        mut self,
        evidence: Arc<Result<ActionEvidenceStore, ActionEvidenceError>>,
    ) -> Self {
        self.evidence = Some(evidence);
        self
    }

    pub(super) async fn serve(self) -> io::Result<()> {
        let mut clients = JoinSet::new();
        loop {
            tokio::select! {
                accepted = self.socket.listener.accept() => {
                    let (stream, _) = accepted?;
                    if clients.len() >= 64 { continue; }
                    let authority = self.authority.clone();
                    let pairing = self.pairing.clone();
                    let controllers = self.controllers.clone();
                    let prepared = self.prepared.clone();
                    let evidence = self.evidence.clone();
                    let hash = self.socket.operator_hash.clone();
                    clients.spawn(async move { serve_admin(stream, authority, pairing, controllers, prepared, evidence, &hash).await });
                }
                Some(_) = clients.join_next(), if !clients.is_empty() => {}
            }
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum AdminRequest {
    DispatchQueued {
        v: u64,
        capability: String,
        controller_id: String,
        subject_id: String,
        entry_id: String,
        grant_id: String,
        grant_revision: u64,
        receiver_identity: String,
        project: String,
        agent: String,
    },
    RemoveActionDetails {
        v: u64,
        capability: String,
        operation_id: String,
    },
    PublishPrepared {
        v: u64,
        capability: String,
        run_id: String,
        source_id: String,
        checkout_id: String,
        selection: String,
        registration_id: String,
        expected_revision: u64,
    },
    ListPrepared {
        v: u64,
        capability: String,
    },
    InspectPrepared {
        v: u64,
        capability: String,
        registration_id: String,
        revision: u64,
    },
    OpenPrepared {
        v: u64,
        capability: String,
        registration_id: String,
        revision: u64,
    },
    AdmitPrepared {
        v: u64,
        capability: String,
        registration_id: String,
        revision: u64,
        selection_sha256: String,
        generated_work_max: u64,
        park_ttl_ms: u64,
    },
    UnpublishPrepared {
        v: u64,
        capability: String,
        registration_id: String,
        expected_revision: u64,
    },
    PrepareRunCheckout {
        v: u64,
        capability: String,
        run_id: String,
        source_id: String,
        checkout: String,
    },
    InspectRunCheckout {
        v: u64,
        capability: String,
        run_id: String,
    },
    FreezeRunSource {
        v: u64,
        capability: String,
        project_id: String,
        run_id: String,
        snapshot: String,
        includes: Vec<String>,
    },
    InspectRunSource {
        v: u64,
        capability: String,
        run_id: String,
    },
    Projects {
        v: u64,
        capability: String,
        after: String,
    },
    ProjectRoots {
        v: u64,
        capability: String,
        after: String,
    },
    RegisterProject {
        v: u64,
        capability: String,
        path: String,
        root_ids: Vec<String>,
    },
    LinkProjectRoots {
        v: u64,
        capability: String,
        project_id: String,
        root_ids: Vec<String>,
    },
    RegisterRoot {
        v: u64,
        capability: String,
        path: String,
    },
    InspectGrant {
        v: u64,
        capability: String,
        device_id: String,
    },
    ApproveLegacyScope {
        v: u64,
        capability: String,
        device_id: String,
        approval: LegacyScopeApproval,
    },
    ConfirmLegacyProject {
        v: u64,
        capability: String,
        device_id: String,
        grant_id: String,
        grant_revision: u64,
        scope_digest: String,
        project_id: String,
    },
    RecoverLegacyProject {
        v: u64,
        capability: String,
        device_id: String,
        grant_id: String,
        grant_revision: u64,
        scope_digest: String,
        project_id: String,
    },
    Start {
        v: u64,
        capability: String,
        device_id: String,
    },
    Inspect {
        v: u64,
        capability: String,
        device_id: String,
    },
    Approve {
        v: u64,
        capability: String,
        device_id: String,
        enrollment_id: String,
        enrolled_key: String,
        read_key: String,
        scope: Scope,
        project_root_ids: Vec<String>,
    },
    Cancel {
        v: u64,
        capability: String,
        device_id: String,
        enrollment_id: String,
    },
    Disable {
        v: u64,
        capability: String,
        device_id: String,
    },
    Forget {
        v: u64,
        capability: String,
        device_id: String,
    },
}

impl AdminRequest {
    fn version(&self) -> u64 {
        if matches!(self, Self::Approve { .. } | Self::InspectGrant { .. }) {
            2
        } else {
            1
        }
    }

    fn common(&self) -> (u64, &str, Option<&str>) {
        match self {
            Self::DispatchQueued { v, capability, .. }
            | Self::RemoveActionDetails { v, capability, .. }
            | Self::PublishPrepared { v, capability, .. }
            | Self::ListPrepared { v, capability, .. }
            | Self::InspectPrepared { v, capability, .. }
            | Self::OpenPrepared { v, capability, .. }
            | Self::AdmitPrepared { v, capability, .. }
            | Self::UnpublishPrepared { v, capability, .. }
            | Self::PrepareRunCheckout { v, capability, .. }
            | Self::InspectRunCheckout { v, capability, .. }
            | Self::FreezeRunSource { v, capability, .. }
            | Self::InspectRunSource { v, capability, .. }
            | Self::Projects { v, capability, .. }
            | Self::ProjectRoots { v, capability, .. }
            | Self::RegisterProject { v, capability, .. }
            | Self::LinkProjectRoots { v, capability, .. }
            | Self::RegisterRoot { v, capability, .. } => (*v, capability, None),
            Self::Start {
                v,
                capability,
                device_id,
            }
            | Self::Inspect {
                v,
                capability,
                device_id,
            }
            | Self::InspectGrant {
                v,
                capability,
                device_id,
            }
            | Self::ApproveLegacyScope {
                v,
                capability,
                device_id,
                ..
            }
            | Self::ConfirmLegacyProject {
                v,
                capability,
                device_id,
                ..
            }
            | Self::RecoverLegacyProject {
                v,
                capability,
                device_id,
                ..
            }
            | Self::Approve {
                v,
                capability,
                device_id,
                ..
            }
            | Self::Cancel {
                v,
                capability,
                device_id,
                ..
            }
            | Self::Disable {
                v,
                capability,
                device_id,
            }
            | Self::Forget {
                v,
                capability,
                device_id,
            } => (*v, capability, Some(device_id)),
        }
    }
}

async fn read_frame(reader: &mut (impl AsyncBufRead + Unpin)) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "partial phone-control frame",
            ));
        }
        let count = available
            .iter()
            .position(|byte| *byte == b'\n')
            .map_or(available.len(), |index| index + 1);
        if bytes.len() + count > MAX_FRAME {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "phone-control frame is too large",
            ));
        }
        bytes.extend_from_slice(&available[..count]);
        reader.consume(count);
        if bytes.last() == Some(&b'\n') {
            bytes.pop();
            return Ok(bytes);
        }
    }
}

async fn serve_admin(
    stream: UnixStream,
    authority: Arc<Authority>,
    pairing: Arc<PairingRegistry>,
    controllers: Arc<ControllerRegistry>,
    prepared: Option<PreparedOwner>,
    evidence: Option<Arc<Result<ActionEvidenceStore, ActionEvidenceError>>>,
    hash: &str,
) -> io::Result<()> {
    let (reader, mut writer) = stream.into_split();
    let mut reader = BufReader::new(reader);
    let bytes = tokio::time::timeout(Duration::from_secs(5), read_frame(&mut reader))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "administration timed out"))??;
    let request = serde_json::from_slice::<AdminRequest>(&bytes);
    let result = match request {
        Ok(request) => {
            let (version, token, device) = request.common();
            if version > MAX_INTEGER || !valid_string(token) {
                Err(Refusal::Malformed)
            } else if version != request.version() {
                Err(Refusal::Unsupported)
            } else if !verify_capability(hash, token) {
                Err(Refusal::Unauthenticated)
            } else if device.is_some_and(|device| {
                !uuid::Uuid::parse_str(device).is_ok_and(|id| id.to_string() == device)
            }) {
                Err(Refusal::Malformed)
            } else if matches!(request, AdminRequest::DispatchQueued { .. }) {
                dispatch_queued(authority, pairing, controllers, request).await
            } else {
                tokio::task::spawn_blocking(move || {
                    process_admin(
                        &authority,
                        &pairing,
                        &controllers,
                        prepared.as_ref(),
                        evidence.as_deref(),
                        request,
                    )
                })
                .await
                .unwrap_or(Err(Refusal::Unavailable))
            }
        }
        Err(_) => Err(Refusal::Malformed),
    };
    let response = result.unwrap_or_else(|error| json!({"v":1,"type":"error","code":error.code()}));
    let bytes = serde_json::to_vec(&response).map_err(io::Error::other)?;
    writer.write_all(&bytes).await?;
    writer.write_all(b"\n").await
}

async fn dispatch_queued(
    authority: Arc<Authority>,
    pairing: Arc<PairingRegistry>,
    controllers: Arc<ControllerRegistry>,
    request: AdminRequest,
) -> Result<Value, Refusal> {
    let AdminRequest::DispatchQueued {
        controller_id,
        subject_id,
        entry_id,
        grant_id,
        grant_revision,
        receiver_identity,
        project,
        agent,
        ..
    } = request
    else {
        return Err(Refusal::Malformed);
    };
    if [&controller_id, &subject_id, &entry_id, &grant_id]
        .iter()
        .any(|id| fixed::<16>(id).is_err() || *id == &"00".repeat(16))
        || fixed::<32>(&receiver_identity).is_err()
        || grant_revision == 0
        || grant_revision > MAX_INTEGER
        || !valid_string(&project)
        || !valid_string(&agent)
        || agent.is_empty()
    {
        return Err(Refusal::Malformed);
    }
    let gate_id = random_hex(16)?;
    let started = Instant::now();
    let registered = {
        let controllers = controllers.clone();
        let controller = controller_id.clone();
        let entry = entry_id.clone();
        let gate = gate_id.clone();
        let grant = grant_id.clone();
        let receiver = receiver_identity.clone();
        tokio::task::spawn_blocking(move || {
            controllers.register_gate(&controller, &entry, &gate, |_, _| {
                authority.authorize_queued(
                    &pairing,
                    &grant,
                    grant_revision,
                    &receiver,
                    Path::new(&project),
                    &agent,
                )
            })
        })
        .await
        .map_err(|_| Refusal::Unavailable)?
    };
    registered?;
    let remaining =
        5_000_u64.saturating_sub(u64::try_from(started.elapsed().as_millis()).unwrap_or(5_000));
    if remaining == 0 {
        controllers.cut_controller(&controller_id)?;
        return Err(Refusal::Unavailable);
    }
    let frame = serde_json::to_vec(
        &json!({"v":2,"type":"queued_commit","controller_id":controller_id,
        "subject_id":subject_id,"operation_id":entry_id,"gate_id":gate_id,"remaining_ms":remaining,
        "grant_id":grant_id,"grant_revision":grant_revision,"receiver_identity":receiver_identity}),
    )
    .map_err(|_| Refusal::Unavailable)?;
    let result = controllers
        .dispatch(&controller_id, frame)
        .await
        .and_then(|bytes| {
            let value: Value = serde_json::from_slice(&bytes).map_err(|_| Refusal::Unavailable)?;
            if value == json!({"v":1,"type":"queued_dispatched","operation_id":entry_id}) {
                Ok(value)
            } else {
                Err(Refusal::Unavailable)
            }
        });
    if result.is_err() {
        controllers.cut_controller(&controller_id)?;
    } else {
        controllers.settle_gate(&controller_id, &gate_id)?;
    }
    result
}

#[expect(
    clippy::too_many_lines,
    reason = "the closed administration protocol keeps related authority transitions together"
)]
fn process_admin(
    authority: &Authority,
    pairing: &PairingRegistry,
    controllers: &ControllerRegistry,
    prepared: Option<&PreparedOwner>,
    evidence: Option<&Result<ActionEvidenceStore, ActionEvidenceError>>,
    request: AdminRequest,
) -> Result<Value, Refusal> {
    let (_, _, device) = request.common();
    if let Some(device) = device
        && !pairing
            .status()
            .map_err(|_| Refusal::Unavailable)?
            .devices
            .iter()
            .any(|status| status.device_id == device)
    {
        return Err(Refusal::Unauthenticated);
    }
    match request {
        AdminRequest::DispatchQueued { .. } => Err(Refusal::Unavailable),
        AdminRequest::RemoveActionDetails { operation_id, .. } => {
            let store = evidence
                .and_then(|value| value.as_ref().ok())
                .ok_or(Refusal::Unavailable)?;
            super::http::refresh_action_for_cleanup(store, &operation_id)?;
            match store.remove_action_details(&operation_id) {
                Ok(DetailRemoval::Removed) => {
                    Ok(json!({"v":1,"type":"action_details_removed","operation_id":operation_id}))
                }
                Ok(DetailRemoval::NotCompleted) => {
                    Ok(json!({"v":1,"type":"error","code":"not_completed"}))
                }
                Ok(DetailRemoval::Unsupported) => Err(Refusal::Unsupported),
                Err(ActionEvidenceError::Malformed) => Err(Refusal::Malformed),
                Err(_) => Err(Refusal::Unavailable),
            }
        }
        request @ (AdminRequest::PublishPrepared { .. }
        | AdminRequest::ListPrepared { .. }
        | AdminRequest::InspectPrepared { .. }
        | AdminRequest::OpenPrepared { .. }
        | AdminRequest::AdmitPrepared { .. }
        | AdminRequest::UnpublishPrepared { .. }) => {
            process_prepared_admin(prepared.ok_or(Refusal::Unsupported)?, request)
        }
        request @ (AdminRequest::PrepareRunCheckout { .. }
        | AdminRequest::InspectRunCheckout { .. }
        | AdminRequest::FreezeRunSource { .. }
        | AdminRequest::InspectRunSource { .. }
        | AdminRequest::Projects { .. }
        | AdminRequest::ProjectRoots { .. }
        | AdminRequest::RegisterProject { .. }
        | AdminRequest::LinkProjectRoots { .. }
        | AdminRequest::RegisterRoot { .. }
        | AdminRequest::InspectGrant { .. }
        | AdminRequest::ApproveLegacyScope { .. }
        | AdminRequest::ConfirmLegacyProject { .. }
        | AdminRequest::RecoverLegacyProject { .. }) => {
            process_project_admin(authority, pairing, controllers, request)
        }
        AdminRequest::Start { device_id, .. } => {
            let offer = authority.start(&device_id, Instant::now(), now_ms())?;
            Ok(
                json!({"v":1,"type":"enrollment_started","device_id":device_id,
                "enrollment_id":offer.enrollment_id,"matching_code":offer.matching_code,
                "expires_at_ms":offer.expires_at_ms}),
            )
        }
        AdminRequest::Inspect { device_id, .. } => {
            match authority.enrollment(&device_id, None, Instant::now())? {
                EnrollmentStatus::Pending {
                    offer,
                    enrolled_key,
                    read_key,
                } => Ok(json!({"v":1,"type":"enrollment_inspection",
                "device_id":device_id,"enrollment_id":offer.enrollment_id,"matching_code":offer.matching_code,
                "enrolled_key":enrolled_key.unwrap_or_default(),"read_key":read_key.unwrap_or_default(),
                "expires_at_ms":offer.expires_at_ms})),
                EnrollmentStatus::Granted(_) => Err(Refusal::Unauthenticated),
            }
        }
        AdminRequest::Approve {
            device_id,
            enrollment_id,
            enrolled_key,
            read_key,
            scope,
            project_root_ids,
            ..
        } => {
            let grant = controllers.invalidate(|| {
                authority.approve(
                    &device_id,
                    &enrollment_id,
                    &enrolled_key,
                    &read_key,
                    scope,
                    &project_root_ids,
                    Instant::now(),
                )
            })?;
            let project_root_ids = grant.project_roots()?.ok_or(Refusal::Unavailable)?;
            Ok(
                json!({"v":2,"type":"enrollment_approved","device_id":device_id,
                "grant_id":grant.grant_id,"grant_revision":grant.grant_revision,
                "project_root_ids":project_root_ids}),
            )
        }
        AdminRequest::Disable { device_id, .. } => {
            controllers.cutoff(CutoffKind::Disable, &device_id, || {
                authority.disable(&device_id)
            })?;
            Ok(json!({"v":1,"type":"disabled","device_id":device_id}))
        }
        AdminRequest::Cancel {
            device_id,
            enrollment_id,
            ..
        } => {
            authority.cancel(&device_id, &enrollment_id)?;
            Ok(
                json!({"v":1,"type":"enrollment_cancelled","device_id":device_id,"enrollment_id":enrollment_id}),
            )
        }
        AdminRequest::Forget { device_id, .. } => {
            controllers.cutoff(CutoffKind::Forget, &device_id, || {
                authority.forget(pairing, &device_id)
            })?;
            Ok(json!({"v":1,"type":"forgotten","device_id":device_id}))
        }
    }
}

#[expect(
    clippy::too_many_lines,
    reason = "one closed owner protocol dispatch keeps exact reply handling together"
)]
fn process_prepared_admin(owner: &PreparedOwner, request: AdminRequest) -> Result<Value, Refusal> {
    match request {
        AdminRequest::PublishPrepared {
            run_id,
            source_id,
            checkout_id,
            selection,
            registration_id,
            expected_revision,
            ..
        } => {
            let previous = match (registration_id.is_empty(), expected_revision) {
                (true, 0) => None,
                (false, 1..=MAX_INTEGER) => Some((registration_id.as_str(), expected_revision)),
                _ => return Err(Refusal::Malformed),
            };
            let request = Publication {
                run_id: &run_id,
                source_id: &source_id,
                checkout_id: &checkout_id,
                selection: Path::new(&selection),
                previous,
            };
            let summary = owner
                .publish(&request)
                .map_err(|error| prepared_refusal(&error))?;
            Ok(
                json!({"v":1,"type":"prepared_registered","registration_id":summary.id,"run_id":summary.run_id,"revision":summary.revision}),
            )
        }
        AdminRequest::ListPrepared { .. } => {
            let items = owner.list().map_err(|error| prepared_refusal(&error))?;
            Ok(json!({"v":1,"type":"prepared_list","items":items}))
        }
        AdminRequest::InspectPrepared {
            registration_id,
            revision,
            ..
        } => {
            if revision == 0 || revision > MAX_INTEGER {
                return Err(Refusal::Malformed);
            }
            let registration = owner
                .inspect(&registration_id)
                .map_err(|error| prepared_refusal(&error))?;
            let saved = registration
                .revisions
                .iter()
                .find(|saved| saved.revision == revision)
                .ok_or(Refusal::StaleSubject)?;
            Ok(
                json!({"v":1,"type":"prepared_inspection","registration_id":registration.id,"published":registration.published,"revision":saved.revision,"binding":saved.binding,"selection":saved.selection}),
            )
        }
        AdminRequest::OpenPrepared {
            registration_id,
            revision,
            ..
        } => {
            if revision == 0 || revision > MAX_INTEGER {
                return Err(Refusal::Malformed);
            }
            owner
                .with_published(&registration_id, revision, |saved, uid| {
                    super::prepared_selection::project_detail(saved, uid)
                        .map_err(|_| Refusal::Malformed)?;
                    Ok(
                        json!({"v":1,"type":"prepared_waiting","registration_id":registration_id,
                    "revision":saved.revision,"binding":saved.binding,"selection":saved.selection}),
                    )
                })
                .map_err(|error| prepared_refusal(&error))?
        }
        AdminRequest::AdmitPrepared {
            registration_id,
            revision,
            selection_sha256,
            generated_work_max,
            park_ttl_ms,
            ..
        } => {
            if revision == 0
                || revision > MAX_INTEGER
                || generated_work_max == 0
                || generated_work_max > MAX_INTEGER
                || park_ttl_ms == 0
                || park_ttl_ms > MAX_INTEGER
            {
                return Err(Refusal::Malformed);
            }
            let token = uuid::Uuid::new_v4().to_string();
            let request = PreparedAdmission {
                registration_id: &registration_id,
                revision,
                selection_sha256: &selection_sha256,
                generated_work_max,
                park_ttl_ms,
                token: &token,
            };
            let run_id = owner
                .admit(&request)
                .map_err(|error| prepared_refusal(&error))?;
            Ok(
                json!({"v":1,"type":"prepared_admitted","registration_id":registration_id,
                "revision":revision,"run_id":run_id,"token":token}),
            )
        }
        AdminRequest::UnpublishPrepared {
            registration_id,
            expected_revision,
            ..
        } => {
            if expected_revision == 0 || expected_revision > MAX_INTEGER {
                return Err(Refusal::Malformed);
            }
            owner
                .unpublish(&registration_id, expected_revision)
                .map_err(|error| prepared_refusal(&error))?;
            Ok(
                json!({"v":1,"type":"prepared_unpublished","registration_id":registration_id,"revision":expected_revision}),
            )
        }
        _ => Err(Refusal::Malformed),
    }
}

fn prepared_refusal(error: &OwnerPreparedError) -> Refusal {
    match error {
        OwnerPreparedError::Source(PhoneSourceError::Unsupported) => Refusal::Unsupported,
        OwnerPreparedError::Source(
            PhoneSourceError::Conflict
            | PhoneSourceError::Invalid("source or checkout identity is stale"),
        )
        | OwnerPreparedError::Run(crate::RunStoreError::Invalid(_))
        | OwnerPreparedError::Prepared(crate::PreparedRunError::Invalid(_)) => {
            Refusal::StaleSubject
        }
        OwnerPreparedError::Invalid(_)
        | OwnerPreparedError::Selection(
            super::prepared_selection::SelectionError::Invalid(_)
            | super::prepared_selection::SelectionError::Json(_),
        ) => Refusal::Malformed,
        _ => Refusal::Unavailable,
    }
}

#[expect(
    clippy::too_many_lines,
    reason = "The closed desktop project and grant protocol dispatch keeps replies together."
)]
fn process_project_admin(
    authority: &Authority,
    pairing: &PairingRegistry,
    controllers: &ControllerRegistry,
    request: AdminRequest,
) -> Result<Value, Refusal> {
    let recover = matches!(&request, AdminRequest::RecoverLegacyProject { .. });
    match request {
        AdminRequest::PrepareRunCheckout {
            run_id,
            source_id,
            checkout,
            ..
        } => {
            let proof = authority.prepare_run_checkout(&run_id, &source_id, &checkout)?;
            Ok(checkout_result(&proof))
        }
        AdminRequest::InspectRunCheckout { run_id, .. } => {
            let proof = authority.inspect_run_checkout(&run_id)?;
            Ok(checkout_result(&proof))
        }
        AdminRequest::FreezeRunSource {
            project_id,
            run_id,
            snapshot,
            includes,
            ..
        } => {
            let proof = authority.freeze_run_source(&project_id, &run_id, &snapshot, &includes)?;
            Ok(source_result(&proof))
        }
        AdminRequest::InspectRunSource { run_id, .. } => {
            let proof = authority.inspect_run_source(&run_id)?;
            Ok(source_result(&proof))
        }
        AdminRequest::Projects { after, .. } => {
            let page = authority.projects(&after)?;
            Ok(json!({"v":1,"type":"projects","projects":page.projects,
                "next_after":page.next_after.unwrap_or_default()}))
        }
        AdminRequest::ProjectRoots { after, .. } => {
            let page = authority.project_roots(&after)?;
            Ok(
                json!({"v":1,"type":"project_roots","roots":page.roots,"next_after":page.next_after.unwrap_or_default()}),
            )
        }
        AdminRequest::RegisterProject { path, root_ids, .. } => {
            let id = controllers.invalidate(|| authority.register_project(&path, &root_ids))?;
            Ok(json!({"v":1,"type":"project_registered","project_id":id}))
        }
        AdminRequest::LinkProjectRoots {
            project_id,
            root_ids,
            ..
        } => {
            controllers.invalidate(|| authority.link_project_roots(&project_id, &root_ids))?;
            Ok(json!({"v":1,"type":"project_roots_linked","project_id":project_id}))
        }
        AdminRequest::RegisterRoot { path, .. } => {
            let id = controllers.invalidate(|| authority.register_root(&path))?;
            Ok(json!({"v":1,"type":"root_registered","root_id":id}))
        }
        AdminRequest::InspectGrant { device_id, .. } => {
            let review = authority.inspect_grant(pairing, &device_id)?;
            Ok(
                json!({"v":2,"type":"grant_inspection","device_id":device_id,
                "grant_id":review.grant_id,"grant_revision":review.grant_revision,
                "enrolled_key":review.enrolled_key,"read_key":review.read_key,"receiver_identity":review.receiver_identity,
                "scope":review.scope,"scope_digest":review.scope_digest,
                "scope_approved":review.scope_approved,
                "project_confirmations_valid":review.project_confirmations_valid}),
            )
        }
        AdminRequest::ApproveLegacyScope {
            device_id,
            approval,
            ..
        } => {
            let (scope, project_confirmations_valid) = controllers
                .invalidate(|| authority.approve_legacy_scope(pairing, &device_id, approval))?;
            Ok(
                json!({"v":1,"type":"legacy_scope_approved","device_id":device_id,
                "scope":scope,"project_confirmations_valid":project_confirmations_valid}),
            )
        }
        AdminRequest::ConfirmLegacyProject {
            device_id,
            grant_id,
            grant_revision,
            scope_digest,
            project_id,
            ..
        }
        | AdminRequest::RecoverLegacyProject {
            device_id,
            grant_id,
            grant_revision,
            scope_digest,
            project_id,
            ..
        } => {
            controllers.invalidate(|| {
                authority.confirm_legacy_project(
                    pairing,
                    &device_id,
                    &grant_id,
                    grant_revision,
                    &scope_digest,
                    &project_id,
                    recover,
                )
            })?;
            let kind = if recover {
                "legacy_project_recovered"
            } else {
                "legacy_project_confirmed"
            };
            Ok(json!({"v":1,"type":kind,"device_id":device_id,"project_id":project_id}))
        }
        _ => Err(Refusal::Malformed),
    }
}

fn source_result(proof: &super::source::SourceProof) -> Value {
    json!({"v":1,"type":"run_source","run_id":proof.run_id,"project_id":proof.project_id,
        "source_id":proof.source_id,"snapshot_digest":proof.snapshot_digest,
        "base_digest":proof.base_digest,"base_commit":proof.base_commit})
}

fn checkout_result(proof: &super::source_checkout::CheckoutProof) -> Value {
    json!({"v":1,"type":"run_checkout","run_id":proof.run_id,"project_id":proof.project_id,
        "source_id":proof.source_id,"checkout_id":proof.checkout_id,
        "snapshot_digest":proof.snapshot_digest,"head":proof.head,"reviewed":proof.reviewed})
}

#[cfg(test)]
#[allow(
    clippy::expect_used,
    clippy::panic,
    clippy::unwrap_used,
    reason = "test fixtures and assertions"
)]
mod tests {
    use std::{sync::Arc, time::Instant};

    use axum::{
        body::{Body, to_bytes},
        http::{Request, StatusCode},
    };
    use serde_json::{Value, json};
    use sha2::{Digest, Sha256};
    use tokio::{
        io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
        net::UnixStream,
    };
    use tower::ServiceExt;

    use super::super::authority::{Authority, Scope};
    use crate::PairingRegistry;

    async fn exchange(path: &std::path::Path, message: Value) -> Value {
        let mut stream = UnixStream::connect(path).await.unwrap();
        stream
            .write_all(message.to_string().as_bytes())
            .await
            .unwrap();
        stream.write_all(b"\n").await.unwrap();
        let mut line = String::new();
        BufReader::new(stream).read_line(&mut line).await.unwrap();
        serde_json::from_str(&line).unwrap()
    }

    #[tokio::test]
    #[expect(
        clippy::too_many_lines,
        reason = "One paired phone exercises capture, locked control and local re-approval."
    )]
    async fn legacy_scope_approval_requires_the_local_operator_and_complete_scope() {
        let root = tempfile::tempdir().unwrap();
        let identity = "01".repeat(32);
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let offer = pairing
            .issue("https://127.0.0.1:7391", &identity, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
        let grants = root.path().join("grants/state");
        let authority = Authority::open(&grants, &identity).unwrap();
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
        let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
        let now = Instant::now();
        let offer = authority.start(&phone.device_id, now, 1_000).unwrap();
        authority
            .submit(
                &phone.device_id,
                &offer.enrollment_id,
                &offer.matching_code,
                key,
                read_key,
                now,
            )
            .unwrap();
        let scope = Scope {
            projects: vec![root.path().to_str().unwrap().into()],
            agents: vec!["codex".into()],
            groups: vec!["read".into()],
        };
        authority
            .approve(
                &phone.device_id,
                &offer.enrollment_id,
                key,
                read_key,
                scope,
                &[],
                now,
            )
            .unwrap();
        drop(authority);
        let mut persisted: Value =
            serde_json::from_slice(&std::fs::read(&grants).unwrap()).unwrap();
        let legacy = persisted["grants"][&phone.device_id]
            .as_object_mut()
            .unwrap();
        legacy.remove("project_root_ids");
        legacy.remove("project_roots_sha256");
        legacy.remove("grant_scope_sha256");
        legacy["scope"]["agents"] = json!(["codex", "foreign"]);
        std::fs::write(&grants, serde_json::to_vec(&persisted).unwrap()).unwrap();

        let service = super::super::Service::open(&grants, &identity, pairing.clone()).unwrap();
        let authority = service.authority.clone();
        let captures = crate::Store::new(root.path().join("captures")).unwrap();
        let app = crate::Receiver::new(
            captures.clone(),
            pairing.clone(),
            root.path().join("uploads"),
            &identity,
        )
        .unwrap()
        .with_phone_control(service.router())
        .router();
        let path = root.path().join("operator.sock");
        let capability = root.path().join("operator-capability");
        let server = super::AdminSocket::bind(
            &path,
            &capability,
            authority.clone(),
            pairing.clone(),
            Arc::new(super::ControllerRegistry::test_admin()),
        )
        .await
        .unwrap();
        let token = std::fs::read_to_string(capability).unwrap();
        let task = tokio::spawn(server.serve());
        let inspect =
            json!({"v":2,"type":"inspect_grant","capability":token,"device_id":phone.device_id});
        let review = exchange(&path, inspect).await;
        assert_eq!(review["scope_approved"], false);
        assert_eq!(review["scope"]["agents"], json!(["codex", "foreign"]));
        let challenge = || {
            Request::post("/v1/phone-control/challenge")
                .header("authorization", format!("Bearer {}", phone.credential))
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({"v":1,"type":"challenge","grant_id":review["grant_id"],
                "grant_revision":review["grant_revision"]})
                    .to_string(),
                ))
                .unwrap()
        };
        let denied = app.clone().oneshot(challenge()).await.unwrap();
        assert_eq!(denied.status(), StatusCode::SERVICE_UNAVAILABLE);
        let body: Value =
            serde_json::from_slice(&to_bytes(denied.into_body(), 1024).await.unwrap()).unwrap();
        assert_eq!(body["code"], "unavailable");
        let capture_id = uuid::Uuid::new_v4().to_string();
        let audio = b"offline capture";
        let digest = crate::hex::lower_hex(&Sha256::digest(audio));
        let upload = Request::put(format!("/v1/captures/{capture_id}"))
            .header("authorization", format!("Bearer {}", phone.credential))
            .header("content-type", "audio/mp4")
            .header("x-louiselm-source", "android")
            .header("x-louiselm-recorded-at-ms", "1765000000000")
            .header("x-louiselm-duration-ms", "4200")
            .header("x-louiselm-sha256", &digest)
            .body(Body::from(audio.as_slice()))
            .unwrap();
        assert_eq!(
            app.clone().oneshot(upload).await.unwrap().status(),
            StatusCode::CREATED
        );
        assert_eq!(captures.capture(&capture_id).unwrap().record.sha256, digest);
        let mut approval = json!({"v":1,"type":"approve_legacy_scope","capability":token,
            "device_id":phone.device_id,"approval":{"grant_id":review["grant_id"],
            "grant_revision":review["grant_revision"],"scope_digest":review["scope_digest"],
            "enrolled_key":key,"scope":{"projects":[root.path().to_str().unwrap()],
            "agents":["codex"],"groups":["read"]}}});
        approval["capability"] = json!("wrong");
        assert_eq!(
            exchange(&path, approval.clone()).await["code"],
            "unauthenticated"
        );
        approval["capability"] = json!(token);
        approval["approval"]["scope"]["unexpected"] = json!(true);
        assert_eq!(exchange(&path, approval.clone()).await["code"], "malformed");
        approval["approval"]["scope"]
            .as_object_mut()
            .unwrap()
            .remove("unexpected");
        let approved = exchange(&path, approval).await;
        assert_eq!(approved["type"], "legacy_scope_approved");
        assert_eq!(approved["scope"]["agents"], json!(["codex"]));
        assert_eq!(approved["project_confirmations_valid"], true);
        assert_eq!(
            app.oneshot(challenge()).await.unwrap().status(),
            StatusCode::OK
        );
        assert_eq!(
            pairing.authenticate_device(&phone.credential).unwrap(),
            Some(phone.device_id)
        );
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
    }

    async fn assert_project_admin(
        path: &std::path::Path,
        project: &std::path::Path,
        token: &str,
        device: &str,
        approved: &Value,
    ) {
        let denied = exchange(
            path,
            json!({"v":1,"type":"project_roots","capability":"wrong","after":""}),
        )
        .await;
        assert_eq!(denied["code"], "unauthenticated");
        let roots = exchange(
            path,
            json!({"v":1,"type":"project_roots","capability":token,"after":""}),
        )
        .await;
        assert_eq!(roots["type"], "project_roots");
        assert_eq!(roots["roots"][0]["id"], approved["project_root_ids"][0]);
        let malformed = exchange(
            path,
            json!({"v":1,"type":"project_roots","capability":token,"after":"bad"}),
        )
        .await;
        assert_eq!(malformed["code"], "malformed");
        let foreign = tempfile::tempdir().unwrap();
        let denied = exchange(
            path,
            json!({"v":1,"type":"register_project","capability":token,
            "path":foreign.path().to_str().unwrap(),"root_ids":[roots["roots"][0]["id"]]}),
        )
        .await;
        assert_eq!(denied["code"], "out_of_scope");
        let added_root = exchange(
            path,
            json!({"v":1,"type":"register_root","capability":token,
            "path":foreign.path().to_str().unwrap()}),
        )
        .await;
        assert_eq!(added_root["type"], "root_registered");
        assert_eq!(added_root["root_id"].as_str().unwrap().len(), 32);
        let registered = exchange(
            path,
            json!({"v":1,"type":"register_project","capability":token,
            "path":project.to_str().unwrap(),"root_ids":[roots["roots"][0]["id"]]}),
        )
        .await;
        assert_eq!(registered["type"], "project_registered");
        assert_eq!(registered["project_id"].as_str().unwrap().len(), 32);
        let denied = exchange(
            path,
            json!({"v":1,"type":"projects","capability":"wrong","after":""}),
        )
        .await;
        assert_eq!(denied["code"], "unauthenticated");
        let projects = exchange(
            path,
            json!({"v":1,"type":"projects","capability":token,"after":""}),
        )
        .await;
        assert_eq!(projects["projects"][0]["id"], registered["project_id"]);
        let malformed = exchange(
            path,
            json!({"v":1,"type":"projects","capability":token,"after":"bad"}),
        )
        .await;
        assert_eq!(malformed["code"], "malformed");
        let new_root = exchange(
            path,
            json!({"v":1,"type":"register_root","capability":token,
                "path":project.to_str().unwrap()}),
        )
        .await;
        let denied = exchange(
            path,
            json!({"v":1,"type":"link_project_roots","capability":"wrong",
                "project_id":registered["project_id"],"root_ids":[new_root["root_id"]]}),
        )
        .await;
        assert_eq!(denied["code"], "unauthenticated");
        let linked = exchange(
            path,
            json!({"v":1,"type":"link_project_roots","capability":token,
                "project_id":registered["project_id"],"root_ids":[new_root["root_id"]]}),
        )
        .await;
        assert_eq!(linked["type"], "project_roots_linked");
        assert_source_admin(path, project, token, &registered["project_id"]).await;
        let review = exchange(
            path,
            json!({"v":2,"type":"inspect_grant","capability":token,"device_id":device}),
        )
        .await;
        assert_eq!(review["type"], "grant_inspection");
        assert_eq!(review["grant_id"], approved["grant_id"]);
        let confirm = exchange(path, json!({"v":1,"type":"confirm_legacy_project","capability":token,
            "device_id":device,"grant_id":review["grant_id"],"grant_revision":review["grant_revision"],
            "scope_digest":review["scope_digest"],"project_id":registered["project_id"]})).await;
        assert_eq!(confirm["code"], "unsupported");
    }

    async fn assert_source_admin(
        path: &std::path::Path,
        project: &std::path::Path,
        token: &str,
        project_id: &Value,
    ) {
        let denied = exchange(
            path,
            json!({"v":1,"type":"freeze_run_source","capability":"wrong",
                "project_id":project_id,"run_id":"11111111-1111-4111-8111-111111111111",
                "snapshot":project.join("snapshot").to_str().unwrap(),"includes":[]}),
        )
        .await;
        assert_eq!(denied["code"], "unauthenticated");
        let absent = exchange(
            path,
            json!({"v":1,"type":"inspect_run_source","capability":token,
                "run_id":"11111111-1111-4111-8111-111111111111"}),
        )
        .await;
        assert_eq!(absent["code"], "unavailable");
    }

    #[tokio::test]
    async fn prepared_owner_requires_authentication_and_explicit_run_support() {
        let root = tempfile::tempdir().unwrap();
        let authority =
            Arc::new(Authority::open(&root.path().join("grants/state"), &"01".repeat(32)).unwrap());
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let path = root.path().join("operator.sock");
        let capability = root.path().join("operator-capability");
        let server = super::AdminSocket::bind(
            &path,
            &capability,
            authority,
            pairing,
            Arc::new(super::ControllerRegistry::test_admin()),
        )
        .await
        .unwrap();
        let token = std::fs::read_to_string(&capability).unwrap();
        let task = tokio::spawn(server.serve());
        let denied = exchange(
            &path,
            json!({"v":1,"type":"list_prepared","capability":"wrong"}),
        )
        .await;
        assert_eq!(denied["code"], "unauthenticated");
        let absent = exchange(
            &path,
            json!({"v":1,"type":"list_prepared","capability":token}),
        )
        .await;
        assert_eq!(absent["code"], "unsupported");
        let waiting = exchange(
            &path,
            json!({"v":1,"type":"open_prepared","capability":token,
            "registration_id":"22".repeat(16),"revision":1}),
        )
        .await;
        assert_eq!(waiting["code"], "unsupported");
        let admission = exchange(
            &path,
            json!({"v":1,"type":"admit_prepared","capability":token,
            "registration_id":"22".repeat(16),"revision":1,"selection_sha256":"33".repeat(32),
            "generated_work_max":3,"park_ttl_ms":3_600_000}),
        )
        .await;
        assert_eq!(admission["code"], "unsupported");
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
    }

    async fn assert_checkout_admin(
        path: &std::path::Path,
        root: &std::path::Path,
        token: &str,
        source: &Value,
    ) -> Value {
        let request = |capability: &str, source_id: &Value, checkout: &std::path::Path| {
            json!({
                "v":1,"type":"prepare_run_checkout","capability":capability,
                "run_id":source["run_id"],"source_id":source_id,"checkout":checkout.to_str().unwrap()
            })
        };
        let denied = exchange(
            path,
            request("wrong", &source["source_id"], &root.join("checkout")),
        )
        .await;
        assert_eq!(denied["code"], "unauthenticated");
        let stale = exchange(
            path,
            request(token, &json!("ff".repeat(16)), &root.join("checkout")),
        )
        .await;
        assert_eq!(stale["code"], "stale_subject");
        let checkout = exchange(
            path,
            request(token, &source["source_id"], &root.join("checkout")),
        )
        .await;
        assert_eq!(checkout["type"], "run_checkout");
        assert_eq!(checkout["source_id"], source["source_id"]);
        assert_eq!(checkout["reviewed"], false);
        assert_eq!(
            std::fs::read(root.join("checkout/source")).unwrap(),
            b"original"
        );
        let duplicate = exchange(
            path,
            request(token, &source["source_id"], &root.join("other-checkout")),
        )
        .await;
        assert_eq!(duplicate["code"], "stale_subject");
        checkout
    }

    #[tokio::test]
    #[ignore = "requires the optional root-owned installed skills integration"]
    #[expect(
        clippy::too_many_lines,
        reason = "one end-to-end owner lifecycle verifies source and checkout across restarts"
    )]
    async fn operator_source_freeze_survives_project_removal_and_restart() {
        use sha2::{Digest, Sha256};
        use std::{os::unix::fs::PermissionsExt, process::Command};

        let root = tempfile::tempdir().unwrap();
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let project = root.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let git = |args: &[&str]| {
            assert!(
                Command::new("/usr/bin/git")
                    .current_dir(&project)
                    .env("GIT_CONFIG_NOSYSTEM", "1")
                    .env("GIT_CONFIG_GLOBAL", "/dev/null")
                    .args(args)
                    .status()
                    .unwrap()
                    .success()
            );
        };
        git(&["init", "--quiet"]);
        std::fs::write(project.join("source"), "original").unwrap();
        git(&["add", "--", "source"]);
        git(&[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "--quiet",
            "-m",
            "initial",
        ]);
        let grants = root.path().join("grants/state");
        let authority = Arc::new(Authority::open(&grants, &"01".repeat(32)).unwrap());
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let path = root
            .path()
            .join("louiselm/workflow/phone-control-admin.sock");
        let capability = root.path().join("louiselm/workflow/operator-capability");
        let server = super::AdminSocket::bind(
            &path,
            &capability,
            authority,
            pairing.clone(),
            Arc::new(super::ControllerRegistry::test_admin()),
        )
        .await
        .unwrap();
        let token = std::fs::read_to_string(&capability).unwrap();
        let task = tokio::spawn(server.serve());
        let selected = exchange(
            &path,
            json!({"v":1,"type":"register_root","capability":token,
            "path":project.to_str().unwrap()}),
        )
        .await;
        let registered = exchange(
            &path,
            json!({"v":1,"type":"register_project","capability":token,
            "path":project.to_str().unwrap(),"root_ids":[selected["root_id"]]}),
        )
        .await;
        let run_id = "11111111-1111-4111-8111-111111111111";
        let frozen = exchange(
            &path,
            json!({"v":1,"type":"freeze_run_source","capability":token,
            "project_id":registered["project_id"],"run_id":run_id,
            "snapshot":root.path().join("snapshot").to_str().unwrap(),"includes":[]}),
        )
        .await;
        assert_eq!(frozen["type"], "run_source");
        let duplicate = exchange(
            &path,
            json!({"v":1,"type":"freeze_run_source","capability":token,
            "project_id":registered["project_id"],"run_id":run_id,
            "snapshot":root.path().join("other").to_str().unwrap(),"includes":[]}),
        )
        .await;
        assert_eq!(duplicate["code"], "stale_subject");
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        std::fs::rename(&project, root.path().join("moved-project")).unwrap();
        let authority = Arc::new(Authority::open(&grants, &"01".repeat(32)).unwrap());
        let runs = crate::RunStore::new(root.path().join("runs")).unwrap();
        let prepared = super::PreparedOwner::new(root.path().join("grants"), runs.clone());
        let server = super::AdminSocket::bind(
            &path,
            &capability,
            authority,
            pairing,
            Arc::new(super::ControllerRegistry::test_admin()),
        )
        .await
        .unwrap();
        let task = tokio::spawn(server.serve());
        let restored = exchange(
            &path,
            json!({"v":1,"type":"inspect_run_source","capability":token,
            "run_id":run_id}),
        )
        .await;
        assert_eq!(restored, frozen);
        let checkout = assert_checkout_admin(&path, root.path(), &token, &restored).await;
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        let authority = Arc::new(Authority::open(&grants, &"01".repeat(32)).unwrap());
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let server = super::AdminSocket::bind(
            &path,
            &capability,
            authority,
            pairing,
            Arc::new(super::ControllerRegistry::test_admin()),
        )
        .await
        .unwrap()
        .with_prepared(Some(prepared));
        let task = tokio::spawn(server.serve());
        let restored_checkout = exchange(
            &path,
            json!({"v":1,"type":"inspect_run_checkout",
            "capability":token,"run_id":run_id}),
        )
        .await;
        assert_eq!(restored_checkout, checkout);
        let selection_path = root.path().join("selection.json");
        let selection = super::super::prepared_owner_tests::selection(
            root.path(),
            checkout["head"].as_str().unwrap(),
            "private instructions",
        );
        std::fs::write(&selection_path, &selection).unwrap();
        std::fs::set_permissions(&selection_path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let request = |capability: &str| {
            json!({"v":1,"type":"publish_prepared","capability":capability,
            "run_id":run_id,"source_id":restored["source_id"],"checkout_id":checkout["checkout_id"],
            "selection":selection_path.to_str().unwrap(),"registration_id":"","expected_revision":0})
        };
        assert_eq!(
            exchange(&path, request("wrong")).await["code"],
            "unauthenticated"
        );
        std::fs::write(root.path().join("checkout/source"), "dirty").unwrap();
        assert_eq!(
            exchange(&path, request(&token)).await["code"],
            "unavailable"
        );
        std::fs::write(root.path().join("checkout/source"), "original").unwrap();
        let registration = exchange(&path, request(&token)).await;
        assert_eq!(registration["type"], "prepared_registered");
        assert!(runs.run(run_id).is_err());
        let list = exchange(
            &path,
            json!({"v":1,"type":"list_prepared","capability":token}),
        )
        .await;
        assert_eq!(list["items"].as_array().unwrap().len(), 1);
        assert!(!list.to_string().contains("private instructions"));
        assert!(!list.to_string().contains(selection_path.to_str().unwrap()));
        std::fs::remove_file(&selection_path).unwrap();
        let inspect = || {
            json!({"v":1,"type":"inspect_prepared","capability":token,
            "registration_id":registration["registration_id"],"revision":registration["revision"]})
        };
        let saved = exchange(&path, inspect()).await;
        assert_eq!(saved["selection"], selection);
        let waiting_request = |capability: &str, revision: u64| {
            json!({"v":1,"type":"open_prepared",
            "capability":capability,"registration_id":registration["registration_id"],"revision":revision})
        };
        assert_eq!(
            exchange(&path, waiting_request("wrong", 1)).await["code"],
            "unauthenticated"
        );
        assert_eq!(
            exchange(&path, waiting_request(&token, 2)).await["code"],
            "stale_subject"
        );
        let waiting = exchange(&path, waiting_request(&token, 1)).await;
        assert_eq!(waiting["type"], "prepared_waiting");
        assert_eq!(waiting["selection"], selection);
        assert_eq!(waiting["binding"]["run_id"], run_id);
        assert!(runs.run(run_id).is_err());
        let selection_sha256 = crate::hex::lower_hex(&Sha256::digest(selection.as_bytes()));
        let admission_request = |capability: &str, digest: &str| {
            json!({"v":1,"type":"admit_prepared",
            "capability":capability,"registration_id":registration["registration_id"],
                "revision":registration["revision"],"selection_sha256":digest,
                "generated_work_max":3,"park_ttl_ms":3_600_000})
        };
        assert_eq!(
            exchange(&path, admission_request("wrong", &selection_sha256)).await["code"],
            "unauthenticated"
        );
        assert_eq!(
            exchange(&path, admission_request(&token, &"00".repeat(32))).await["code"],
            "malformed"
        );
        let mut wrong_limit = admission_request(&token, &selection_sha256);
        wrong_limit["generated_work_max"] = 4.into();
        assert_eq!(exchange(&path, wrong_limit).await["code"], "malformed");
        assert!(runs.run(run_id).is_err());
        let admitted = if let Some(binary) = std::env::var_os("LOUISELM_TEST_CAPTURE") {
            let state = root.path().to_path_buf();
            let registration_id = registration["registration_id"].as_str().unwrap().to_owned();
            let selection_sha256 = selection_sha256.clone();
            tokio::task::spawn_blocking(move || {
                let output = Command::new(binary)
                    .args([
                        "--require-interface=1",
                        "phone-control",
                        "admit-prepared",
                        "--registration-id",
                        &registration_id,
                        "--revision",
                        "1",
                        "--selection-sha256",
                        &selection_sha256,
                        "--generated-work-max",
                        "3",
                        "--park-ttl-ms",
                        "3600000",
                    ])
                    .env("LOUISELM_CAPTURE_STATE_DIR", state)
                    .output()
                    .unwrap();
                assert!(output.status.success());
                serde_json::from_slice::<Value>(&output.stdout).unwrap()
            })
            .await
            .unwrap()
        } else {
            exchange(&path, admission_request(&token, &selection_sha256)).await
        };
        assert_eq!(admitted["type"], "prepared_admitted");
        assert_eq!(admitted["run_id"], run_id);
        assert!(uuid::Uuid::parse_str(admitted["token"].as_str().unwrap()).is_ok());
        let bound = runs.run(run_id).unwrap();
        assert_eq!(bound.state, "admitted");
        assert!(bound.session_id.is_none());
        assert_eq!(bound.phone_binding.unwrap().agents, vec!["codex"]);
        assert_eq!(
            exchange(&path, waiting_request(&token, 1)).await["code"],
            "stale_subject"
        );
        let removed = exchange(&path, json!({"v":1,"type":"unpublish_prepared","capability":token,
            "registration_id":registration["registration_id"],"expected_revision":registration["revision"]})).await;
        assert_eq!(removed["type"], "prepared_unpublished");
        assert_eq!(
            exchange(&path, waiting_request(&token, 1)).await["code"],
            "stale_subject"
        );
        assert_eq!(exchange(&path, inspect()).await["selection"], selection);
        assert_eq!(
            exchange(
                &path,
                json!({"v":1,"type":"list_prepared","capability":token})
            )
            .await["items"]
                .as_array()
                .unwrap()
                .as_slice(),
            &[] as &[Value]
        );
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
    }

    #[tokio::test]
    #[expect(
        clippy::too_many_lines,
        reason = "Exercise exact enrollment approval and revocation over one admin socket."
    )]
    async fn operator_socket_requires_capability_and_forget_revokes_both() {
        let root = tempfile::tempdir().unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let identity = "01".repeat(32);
        let offer = pairing
            .issue("https://192.168.1.2:7391", &identity, 1_000, 10_000)
            .unwrap();
        let phone = pairing.consume(&offer.token, "phone", 1_001).unwrap();
        let authority =
            Arc::new(Authority::open(&root.path().join("grants/state"), &identity).unwrap());
        let path = root.path().join("operator.sock");
        let capability = root.path().join("operator-capability");
        let server = super::AdminSocket::bind(
            &path,
            &capability,
            authority.clone(),
            pairing.clone(),
            Arc::new(super::ControllerRegistry::test_admin()),
        )
        .await
        .unwrap();
        let token = std::fs::read_to_string(&capability).unwrap();
        let task = tokio::spawn(server.serve());
        let wrong = exchange(
            &path,
            json!({"v":1,"type":"start","capability":"wrong","device_id":phone.device_id}),
        )
        .await;
        assert_eq!(wrong["code"], "unauthenticated");
        let started = exchange(
            &path,
            json!({"v":1,"type":"start","capability":token,"device_id":phone.device_id}),
        )
        .await;
        assert_eq!(started["type"], "enrollment_started");
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/phone-control-v1.json"
        ))
        .unwrap();
        let key = fixture["keys"]["enrolled"]["sec1"].as_str().unwrap();
        let read_key = fixture["keys"]["read"]["sec1"].as_str().unwrap();
        authority
            .submit(
                &phone.device_id,
                started["enrollment_id"].as_str().unwrap(),
                started["matching_code"].as_str().unwrap(),
                key,
                read_key,
                Instant::now(),
            )
            .unwrap();
        let old_approval = exchange(&path, json!({"v":1,"type":"approve","capability":token,
            "device_id":phone.device_id,"enrollment_id":started["enrollment_id"],"enrolled_key":key,"read_key":read_key,
            "scope":{"projects":[root.path().to_str().unwrap()],"agents":["codex"],"groups":["read"]},"project_root_ids":[]})).await;
        assert_eq!(old_approval["code"], "unsupported");
        let approved = exchange(&path, json!({"v":2,"type":"approve","capability":token,
            "device_id":phone.device_id,"enrollment_id":started["enrollment_id"],"enrolled_key":key,"read_key":read_key,
            "scope":{"projects":[root.path().to_str().unwrap()],"agents":["codex"],"groups":["read"]},"project_root_ids":[]})).await;
        assert_eq!(approved["type"], "enrollment_approved");
        assert_eq!(approved["v"], 2);
        assert_project_admin(&path, root.path(), &token, &phone.device_id, &approved).await;
        let disabled = exchange(
            &path,
            json!({"v":1,"type":"disable","capability":token,"device_id":phone.device_id}),
        )
        .await;
        assert_eq!(disabled["type"], "disabled");
        assert_eq!(
            pairing.authenticate_device(&phone.credential).unwrap(),
            Some(phone.device_id.clone())
        );
        assert_eq!(
            authority.challenge(
                &phone.device_id,
                approved["grant_id"].as_str().unwrap(),
                approved["grant_revision"].as_u64().unwrap(),
                Instant::now(),
                1_000
            ),
            Err(super::super::authority::Refusal::Revoked)
        );
        let forgotten = exchange(
            &path,
            json!({"v":1,"type":"forget","capability":token,"device_id":phone.device_id}),
        )
        .await;
        assert_eq!(forgotten["type"], "forgotten");
        assert_eq!(
            pairing.authenticate_device(&phone.credential).unwrap(),
            None
        );
        assert_eq!(
            authority.challenge(
                &phone.device_id,
                approved["grant_id"].as_str().unwrap(),
                approved["grant_revision"].as_u64().unwrap(),
                Instant::now(),
                1_000
            ),
            Err(super::super::authority::Refusal::Revoked)
        );
        task.abort();
        let _ = task.await;
    }

    #[tokio::test]
    async fn controller_attach_requires_capability_and_allocates_fresh_identity() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("controller.sock");
        let capability = root.path().join("operator-capability");
        let registry = Arc::new(super::ControllerRegistry::default());
        let server = super::ControllerSocket::bind(&path, &capability, registry.clone())
            .await
            .unwrap();
        let token = std::fs::read_to_string(&capability).unwrap();
        let task = tokio::spawn(server.serve());
        let denied = exchange(&path, json!({"v":1,"type":"attach","capability":"wrong"})).await;
        assert_eq!(denied["code"], "unauthenticated");
        let mut stream = UnixStream::connect(&path).await.unwrap();
        stream
            .write_all(
                format!("{}\n", json!({"v":1,"type":"attach","capability":token})).as_bytes(),
            )
            .await
            .unwrap();
        let mut line = String::new();
        BufReader::new(&mut stream)
            .read_line(&mut line)
            .await
            .unwrap();
        let first: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(first["type"], "attached");
        let id = first["controller_id"].as_str().unwrap();
        assert!(registry.contains(id));
        let second = exchange(&path, json!({"v":1,"type":"attach","capability":token})).await;
        assert_eq!(second["type"], "attached");
        assert_ne!(second["controller_id"], id);
        let mut extra = UnixStream::connect(&path).await.unwrap();
        let pipelined = format!(
            "{}\n{{}}\n",
            json!({"v":1,"type":"attach","capability":token})
        );
        extra.write_all(pipelined.as_bytes()).await.unwrap();
        let mut attached = String::new();
        BufReader::new(&mut extra)
            .read_line(&mut attached)
            .await
            .unwrap();
        let pipelined_reply: Value = serde_json::from_str(&attached).unwrap();
        let pipelined_id = pipelined_reply["controller_id"].as_str().unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            while registry.contains(pipelined_id) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        drop(stream);
        task.abort();
        let _ = task.await;
    }

    #[tokio::test]
    async fn attached_controller_receives_one_read_and_returns_its_response() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("controller.sock");
        let capability = root.path().join("operator-capability");
        let registry = Arc::new(super::ControllerRegistry::default());
        let server = super::ControllerSocket::bind(&path, &capability, registry.clone())
            .await
            .unwrap();
        let token = std::fs::read_to_string(&capability).unwrap();
        let task = tokio::spawn(server.serve());
        let mut stream = UnixStream::connect(&path).await.unwrap();
        stream
            .write_all(
                format!("{}\n", json!({"v":1,"type":"attach","capability":token})).as_bytes(),
            )
            .await
            .unwrap();
        let mut line = String::new();
        let mut reader = BufReader::new(&mut stream);
        reader.read_line(&mut line).await.unwrap();
        let attached: Value = serde_json::from_str(&line).unwrap();
        let id = attached["controller_id"].as_str().unwrap().to_owned();
        let dispatcher = registry.clone();
        let controller = id.clone();
        let pending = tokio::spawn(async move {
            dispatcher
                .dispatch(&controller, b"{\"v\":1,\"type\":\"read_session\"}".to_vec())
                .await
        });
        line.clear();
        reader.read_line(&mut line).await.unwrap();
        assert_eq!(line.trim_end(), "{\"v\":1,\"type\":\"read_session\"}");
        drop(reader);
        stream
            .write_all(b"{\"v\":1,\"type\":\"error\",\"code\":\"stale_subject\"}\n")
            .await
            .unwrap();
        assert_eq!(
            pending.await.unwrap().unwrap(),
            b"{\"v\":1,\"type\":\"error\",\"code\":\"stale_subject\"}"
        );
        drop(stream);
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            while registry.contains(&id) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert!(registry.dispatch(&id, b"{}".to_vec()).await.is_err());
        task.abort();
        let _ = task.await;
    }

    fn assert_settings(page: &Value, request: &super::super::Request) {
        let mut with_settings = page.clone();
        with_settings["settings"] = json!({"model":"Model A","effort":"High","mode":"Full access"});
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&with_settings).unwrap(), request)
                .unwrap(),
            with_settings
        );
        for settings in [
            json!({"model":"A","effort":"High","mode":"Full access","private":"secret"}),
            json!({"model":"x".repeat(257),"effort":"High","mode":"Full access"}),
            json!({"model":"A\nB","effort":"High","mode":"Full access"}),
            json!({"model":"A","effort":true,"mode":"Full access"}),
        ] {
            let mut invalid = page.clone();
            invalid["settings"] = settings;
            assert_eq!(
                super::validate_read_response(&serde_json::to_vec(&invalid).unwrap(), request),
                Err(super::Refusal::Unavailable)
            );
        }
    }

    #[test]
    fn setting_choices_are_bounded_ordered_and_bound_to_the_reviewed_revision() {
        let request: super::super::Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
            "action":12, "payload":"01", "payload_hash":"07".repeat(32),
            "operation_id":"03".repeat(16), "expected_revision":7, "interaction":1, "signature":"3006020101020101"
        })).unwrap();
        let page = json!({"v":1,"type":"session_settings","controller_id":request.controller_id,
            "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":7,
            "options":[{"category":"model","name":"Model","choices":["A","B"],"selected":1},
                {"category":"thought_level","name":"Effort","choices":["High"],"selected":1}]});
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request),
            Ok(page.clone())
        );
        let mut with_turn = page.clone();
        with_turn["turn"] = json!({"id":"ab".repeat(16),"settings":{"model":"A","effort":"High","mode":"Full access"}});
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&with_turn).unwrap(), &request),
            Ok(with_turn.clone())
        );
        with_turn["turn"]["id"] = json!("00".repeat(16));
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&with_turn).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
        for invalid in [
            json!({"revision":8}),
            json!({"options":[{"category":"other","name":"Hidden","choices":["A"],"selected":1}]}),
            json!({"options":[{"category":"model","name":"M","choices":["A","A"],"selected":1}]}),
            json!({"options":[{"category":"model","name":"M","choices":["A"],"selected":2}]}),
            json!({"options":[{"category":"model","name":"M","choices":["x".repeat(257)],"selected":1}]}),
            json!({"options":[{"category":"thought_level","name":"E","choices":["A"],"selected":1},
                {"category":"model","name":"M","choices":["A"],"selected":1}]}),
        ] {
            let mut changed = page.clone();
            for (key, value) in invalid.as_object().unwrap() {
                changed[key] = value.clone();
            }
            assert_eq!(
                super::validate_read_response(&serde_json::to_vec(&changed).unwrap(), &request),
                Err(super::Refusal::Unavailable)
            );
        }
    }

    #[test]
    fn setting_requests_require_exact_nonzero_targets_revision_and_indices() {
        use super::super::{PhoneControlError, validate_setting_request_shape};
        let mut request: super::super::Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
            "action":12, "payload":"01", "payload_hash":"07".repeat(32),
            "operation_id":"03".repeat(16), "expected_revision":7, "interaction":0, "signature":"3006020101020101"
        })).unwrap();
        assert_eq!(validate_setting_request_shape(&request), Ok(()));
        request.action = 13;
        request.interaction = 1;
        request.payload = "010132".into();
        assert_eq!(validate_setting_request_shape(&request), Ok(()));
        for payload in ["010000", "01010100", "010133", "010401"] {
            request.payload = payload.into();
            assert_eq!(
                validate_setting_request_shape(&request),
                Err(PhoneControlError::Malformed)
            );
        }
        request.payload = "010101".into();
        request.expected_revision = 0;
        assert_eq!(
            validate_setting_request_shape(&request),
            Err(PhoneControlError::Malformed)
        );
        request.expected_revision = 7;
        request.interaction = 0;
        assert_eq!(
            validate_setting_request_shape(&request),
            Err(PhoneControlError::Malformed)
        );
        request.interaction = 1;
        request.subject_id = "00".repeat(16);
        assert_eq!(
            validate_setting_request_shape(&request),
            Err(PhoneControlError::Malformed)
        );
    }

    #[test]
    fn session_page_accepts_only_a_well_formed_active_stop_target() {
        let request: super::super::Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
            "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
            "operation_id":"03".repeat(16), "expected_revision":0, "interaction":1, "signature":"3006020101020101"
        })).unwrap();
        let mut page = json!({"v":2,"type":"session_page","controller_id":request.controller_id,
            "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"running",
            "stop_turn_id":"aa".repeat(16),"entries":[],"next_before":0,"complete":true,
            "source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
            page
        );
        page["stop_turn_id"] = json!("not-a-turn");
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
        page["stop_turn_id"] = json!("aa".repeat(16));
        page["status"] = json!("ready");
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
    }

    #[test]
    fn queue_view_is_closed_bounded_and_retains_owner_states() {
        let request: super::super::Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
            "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
            "operation_id":"03".repeat(16), "expected_revision":0, "interaction":1, "signature":"3006020101020101"
        })).unwrap();
        let entry = json!({"id":"11".repeat(16),"text":"waiting","truncated":false});
        let queue = json!({"revision":4,"paused":true,"uncertain":false,"entries":[entry.clone()],
            "stop":{"target_turn_id":"44".repeat(16),"status":"unknown"},
            "active":{"entry":{"id":"22".repeat(16),"text":"active","truncated":false},"status":"dispatched"},
            "replacement":{"entry":{"id":"33".repeat(16),"text":"replacement","truncated":false},
                "status":"unsent","cancellation":"unknown","target_turn_id":"44".repeat(16),"phone_operation_id":"55".repeat(16)}});
        let mut page = json!({"v":2,"type":"session_page","controller_id":request.controller_id,
            "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"prompting",
            "entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable",
                "archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}});
        page["queue"] = queue.clone();
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
            page
        );
        for invalid in [
            json!(null),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[entry.clone(), entry.clone()]}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":vec![entry.clone(); 21]}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[{"id":"11".repeat(16),"text":"x".repeat(513),"truncated":false}]}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[{"id":"11".repeat(16),"text":"visible","truncated":false,"prompt":"secret"}]}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[{"id":"11".repeat(16),"text":"shortened","truncated":true}]}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"active":{"entry":entry.clone(),"status":"completed"}}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"replacement":{"entry":entry.clone(),"status":"unsent","cancellation":"completed?"}}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"replacement":{"entry":entry.clone(),"status":"unsent","cancellation":"unknown","target_turn_id":"44".repeat(16)}}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"stop":{"target_turn_id":"bad","status":"unknown"}}),
            json!({"revision":4,"paused":true,"uncertain":false,"entries":[],"stop":{"target_turn_id":"44".repeat(16),"status":"done"}}),
        ] {
            page["queue"] = invalid;
            assert_eq!(
                super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request),
                Err(super::Refusal::Unavailable)
            );
        }
    }

    #[test]
    fn permission_view_is_closed_bounded_and_only_current_while_waiting() {
        let request: super::super::Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
            "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
            "operation_id":"03".repeat(16), "expected_revision":0, "interaction":1, "signature":"3006020101020101"
        })).unwrap();
        let page = json!({"v":2,"type":"session_page","controller_id":request.controller_id,
            "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"waiting_permission",
            "entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable",
                "redaction":"unknown","missing":false,"truncated":false},
            "current_permission":{"title":"Edit file","options":["Allow once","Reject"],"incomplete":false}});
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
            page
        );
        for invalid in [
            json!({"title":"Edit file","options":["Allow"],"incomplete":false,"raw_input":{}}),
            json!({"title":"Edit file","options":vec!["x"; 51],"incomplete":false}),
            json!({"title":"x".repeat(8193),"options":["Allow"],"incomplete":false}),
            json!({"title":"Edit file","options":["x".repeat(8192),"y".repeat(8192),"z"],"incomplete":false}),
            json!({"title":"Edit file","options":[],"incomplete":true}),
            json!(null),
        ] {
            let mut bad = page.clone();
            bad["current_permission"] = invalid;
            assert_eq!(
                super::validate_read_response(&serde_json::to_vec(&bad).unwrap(), &request),
                Err(super::Refusal::Unavailable)
            );
        }
        let mut stale = page;
        stale["status"] = json!("ready");
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&stale).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
    }

    #[test]
    fn cancelled_tool_status_is_valid_in_history() {
        for (status, expected) in [("cancelled", Some(1)), ("bogus", None)] {
            let entry: super::ReadEntry = serde_json::from_value(json!({
                "kind":"tool","seq":1,"id":"t","title":"Read","status":status,
                "content":"","truncated":false
            }))
            .unwrap();
            assert_eq!(entry.valid_sequence(), expected);
        }
    }

    #[test]
    fn current_interactions_are_closed_bounded_and_consistent_with_history() {
        let request: super::super::Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":"01".repeat(16), "subject_id":"02".repeat(16),
            "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
            "operation_id":"03".repeat(16), "expected_revision":0, "interaction":1, "signature":"3006020101020101"
        })).unwrap();
        let question = json!({"kind":"question","seq":1,"request_id":"7","question":"Choose?",
            "options":[{"label":"Yes","description":"Proceed","preview":"preview"}],"mode":"plan","multi_select":true,"truncated":false});
        let page = json!({"v":2,"type":"session_page","controller_id":request.controller_id,
            "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"prompting",
            "entries":[question.clone()],"next_before":0,"complete":true,"source":{"replay":"not_applicable",
                "archive":"unavailable","redaction":"unknown","missing":false,"truncated":false},
            "current_interactions":{"entries":[question.clone()],"incomplete":false}});
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
            page
        );
        for invalid in [
            json!(null),
            json!({"entries":[question.clone()],"incomplete":false,"respond":"secret"}),
            json!({"entries":[],"incomplete":false}),
            json!({"entries":[question.clone(),question.clone()],"incomplete":false}),
            json!({"entries":[{"kind":"message","seq":2,"role":"assistant","text":"ordinary?","truncated":false}],"incomplete":false}),
            json!({"entries":[{"kind":"plan","seq":1,"request_id":"7","text":"wrong","truncated":false}],"incomplete":false}),
            json!({"entries":[question.clone()],"incomplete":true}),
            json!({"entries":vec![question.clone(); 51],"incomplete":false}),
            json!({"entries":[{"kind":"question","seq":1,"request_id":"7","question":"Choose?","options":[],"mode":"unsupported","multi_select":false,"truncated":false}],"incomplete":false}),
        ] {
            let mut bad = page.clone();
            bad["current_interactions"] = invalid;
            assert_eq!(
                super::validate_read_response(&serde_json::to_vec(&bad).unwrap(), &request),
                Err(super::Refusal::Unavailable)
            );
        }
    }

    #[test]
    fn controller_reply_must_be_closed_bounded_and_match_the_signed_request() {
        let controller = "01".repeat(16);
        let subject = "02".repeat(16);
        let operation = "03".repeat(16);
        let request: super::super::Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":controller, "subject_id":subject,
            "action":1, "payload":"00000000000000000032", "payload_hash":"07".repeat(32),
            "operation_id":operation, "expected_revision":0, "interaction":1, "signature":"3006020101020101"
        })).unwrap();
        let page = json!({"v":2,"type":"session_page","controller_id":request.controller_id,
            "subject_id":request.subject_id,"operation_id":request.operation_id,"revision":1,"status":"ready",
            "entries":[{"kind":"message","seq":1,"role":"assistant","text":"hello","truncated":false}],
            "next_before":0,"complete":false,"source":{"replay":"unverified","archive":"unavailable",
                "redaction":"present","missing":true,"truncated":false}});
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&page).unwrap(), &request).unwrap(),
            page
        );
        assert_settings(&page, &request);
        let mut older_request = request.clone();
        older_request.payload = "000000000000000a0032".into();
        older_request.expected_revision = 1;
        let mut skipped = page.clone();
        skipped["entries"] = json!([]);
        skipped["next_before"] = json!(9);
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&skipped).unwrap(), &older_request)
                .unwrap(),
            skipped
        );
        skipped["entries"] =
            json!([{"kind":"message","seq":9,"role":"user","text":"visible","truncated":false}]);
        skipped["next_before"] = json!(8);
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&skipped).unwrap(), &older_request)
                .unwrap(),
            skipped
        );
        skipped["entries"] = json!([]);
        skipped["next_before"] = json!(10);
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&skipped).unwrap(), &older_request),
            Err(super::Refusal::Unavailable)
        );
        let mut wrong = page.clone();
        wrong["subject_id"] = json!("08".repeat(16));
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
        wrong = page.clone();
        wrong["entries"][0]["secret"] = json!("not a field");
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
        wrong = page.clone();
        wrong["source"]["redaction"] = json!("unknown-mode");
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
        wrong = page.clone();
        wrong["source"]["private"] = json!(true);
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
        wrong = page.clone();
        wrong["complete"] = json!(true);
        assert_eq!(
            super::validate_read_response(&serde_json::to_vec(&wrong).unwrap(), &request),
            Err(super::Refusal::Unavailable)
        );
        let duplicate = page
            .to_string()
            .replace("\"revision\":1", "\"revision\":1,\"revision\":1");
        assert_eq!(
            super::validate_read_response(duplicate.as_bytes(), &request),
            Err(super::Refusal::Unavailable)
        );
        assert_eq!(
            super::validate_read_response(
                br#"{"v":1,"type":"error","code":"stale_subject"}"#,
                &request
            ),
            Err(super::Refusal::StaleSubject)
        );
    }

    #[test]
    fn socket_lock_is_explicitly_released_with_a_cloned_descriptor_open() -> std::io::Result<()> {
        crate::phone_control::isolated_socket_rebind(check_socket_rebind())
    }

    #[expect(
        clippy::used_underscore_binding,
        reason = "The test retains the socket lock descriptor to prove explicit unlock."
    )]
    async fn check_socket_rebind() {
        use std::os::fd::AsFd;

        let root = tempfile::tempdir().unwrap();
        let pairing = Arc::new(PairingRegistry::open(root.path().join("pairing")).unwrap());
        let authority =
            Arc::new(Authority::open(&root.path().join("grants/state"), &"01".repeat(32)).unwrap());
        let path = root.path().join("operator.sock");
        let capability = root.path().join("operator-capability");
        let bind = || {
            super::AdminSocket::bind(
                &path,
                &capability,
                authority.clone(),
                pairing.clone(),
                Arc::new(super::ControllerRegistry::test_admin()),
            )
        };
        let first = bind().await.unwrap();
        let cloned = first.socket._lock.0.try_clone().unwrap();
        // Model the two descriptors inherited by a child before exec.
        let listener = first.socket.listener.as_fd().try_clone_to_owned().unwrap();
        drop(first);
        let error = bind()
            .await
            .err()
            .expect("duplicate keeps the listener live");
        assert_eq!(error.kind(), std::io::ErrorKind::AddrInUse);
        assert_eq!(error.to_string(), "phone-control socket is live");

        drop(listener);
        let second = bind().await.unwrap();
        drop(second);
        drop(cloned);
    }
}
