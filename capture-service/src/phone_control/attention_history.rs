//! Bounded correlation of old Attention items with recorded answers.

use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    fs::{self, File, Metadata},
    io::Read,
    os::unix::fs::MetadataExt,
    path::Path,
};

use rustix::fs::{Dir, Mode, OFlags, open, openat};
use serde::{
    Deserialize, Deserializer,
    de::{MapAccess, SeqAccess, Visitor},
};
use serde_json::{Map, Number, Value};
use sha2::{Digest, Sha256};

use crate::{AttentionItem, AttentionKind, AttentionSnapshot, AttentionSubjectKind};

#[derive(Clone, Debug)]
pub(super) struct RecordedResult {
    pub(super) item: AttentionItem,
    pub(super) agent: String,
    pub(super) project: String,
    pub(super) connection_id: String,
    pub(super) answer: String,
    pub(super) log_digest: String,
    pub(super) connection_digest: String,
}

pub(super) fn revalidate(
    root: &Path,
    item: &AttentionItem,
    agent: &str,
    connection_id: &str,
    log_digest: &str,
    connection_digest: &str,
) -> Option<RecordedResult> {
    let record = read_current(root, item, agent, connection_id)?;
    if record.log_digest != log_digest || record.connection_digest != connection_digest {
        return None;
    }
    Some(record)
}

pub(super) fn evidence_digest(record: &RecordedResult) -> Option<String> {
    let log = super::fixed::<32>(&record.log_digest).ok()?;
    let connection = super::fixed::<32>(&record.connection_digest).ok()?;
    Some(crate::hex::lower_hex(&Sha256::digest(
        [log, connection].concat(),
    )))
}

pub(super) fn revalidate_evidence(
    root: &Path,
    item: &AttentionItem,
    agent: &str,
    connection_id: &str,
    expected: &str,
) -> Option<RecordedResult> {
    super::fixed::<32>(expected).ok()?;
    let record = read_current(root, item, agent, connection_id)?;
    if evidence_digest(&record).as_deref() != Some(expected) {
        return None;
    }
    Some(record)
}

fn read_current(
    root: &Path,
    item: &AttentionItem,
    agent: &str,
    connection_id: &str,
) -> Option<RecordedResult> {
    if !canonical_uuid(&item.subject_id) || !canonical_uuid(connection_id) {
        return None;
    }
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let root = File::from(open(root, flags, Mode::empty()).ok()?);
    let connections = File::from(openat(&root, "connections", flags, Mode::empty()).ok()?);
    let sessions = File::from(openat(&root, "sessions", flags, Mode::empty()).ok()?);
    let (connection, connection_stable) =
        read_regular(&connections, &format!("{connection_id}.jsonl")).ok()?;
    if !connection_stable {
        return None;
    }
    let cwd = connection_info(&connection, &item.subject_id)??;
    let directory =
        File::from(openat(&sessions, item.subject_id.as_str(), flags, Mode::empty()).ok()?);
    let (bytes, stable) = read_regular(&directory, "log.jsonl").ok()?;
    if !stable {
        return None;
    }
    let answer = answer(&bytes, agent, item)?;
    let project = fs::canonicalize(cwd).ok()?;
    if !project.is_dir() {
        return None;
    }
    Some(RecordedResult {
        item: item.clone(),
        agent: agent.to_owned(),
        project: project.to_str()?.to_owned(),
        connection_id: connection_id.to_owned(),
        answer,
        log_digest: crate::hex::lower_hex(&Sha256::digest(&bytes)),
        connection_digest: crate::hex::lower_hex(&Sha256::digest(&connection)),
    })
}

#[expect(
    clippy::too_many_lines,
    reason = "Keep the bounded matching and ambiguity checks together"
)]
pub(super) fn collect(
    root: &Path,
    snapshot: &AttentionSnapshot,
    agents: &[String],
) -> Result<Vec<RecordedResult>, ()> {
    struct Candidate {
        item: AttentionItem,
        agent: String,
        binding: Option<(String, String, String)>,
        ambiguous: bool,
    }
    let mut candidates = BTreeMap::<String, Candidate>::new();
    for item in &snapshot.items {
        if item.subject_kind != AttentionSubjectKind::Session
            || item.kind != AttentionKind::TurnReady
            || !canonical_uuid(&item.subject_id)
        {
            continue;
        }
        let matches: Vec<_> = agents
            .iter()
            .filter(|agent| legacy_key(agent, &item.subject_id) == item.source_operation_id)
            .collect();
        if matches.len() != 1 {
            continue;
        }
        if let Some(previous) = candidates.get_mut(&item.subject_id) {
            previous.ambiguous = true;
        } else {
            candidates.insert(
                item.subject_id.clone(),
                Candidate {
                    item: item.clone(),
                    agent: matches[0].clone(),
                    binding: None,
                    ambiguous: false,
                },
            );
        }
        if candidates.len() >= 50 {
            break;
        }
    }
    if candidates.is_empty() {
        return Ok(Vec::new());
    }
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let root = File::from(open(root, flags, Mode::empty()).map_err(|_| ())?);
    let connections =
        File::from(openat(&root, "connections", flags, Mode::empty()).map_err(|_| ())?);
    let sessions = File::from(openat(&root, "sessions", flags, Mode::empty()).map_err(|_| ())?);
    let mut scanned = 0_usize;
    let mut total = 0_usize;
    for entry in Dir::read_from(&connections).map_err(|_| ())? {
        let entry = entry.map_err(|_| ())?;
        let Some(name) = entry.file_name().to_str().ok() else {
            return Err(());
        };
        let Some(connection_id) = name.strip_suffix(".jsonl") else {
            continue;
        };
        if !canonical_uuid(connection_id) {
            continue;
        }
        scanned += 1;
        if scanned > 20_000 {
            return Err(());
        }
        let (bytes, stable) = read_regular(&connections, name)?;
        total = total.checked_add(bytes.len()).ok_or(())?;
        if total > 1_073_741_824 {
            return Err(());
        }
        let utf8 = std::str::from_utf8(&bytes).ok();
        for (id, candidate) in &mut candidates {
            let contains = utf8.map_or_else(
                || bytes.windows(id.len()).any(|part| part == id.as_bytes()),
                |text| text.contains(id),
            );
            if !contains || candidate.ambiguous {
                continue;
            }
            if !stable {
                candidate.ambiguous = true;
                continue;
            }
            match connection_info(&bytes, id) {
                Some(Some(cwd)) => {
                    if candidate.binding.is_some() {
                        candidate.ambiguous = true;
                    } else {
                        candidate.binding = Some((
                            connection_id.to_owned(),
                            cwd,
                            crate::hex::lower_hex(&Sha256::digest(&bytes)),
                        ));
                    }
                }
                Some(None) => {}
                None => candidate.ambiguous = true,
            }
        }
    }
    let mut results = Vec::new();
    for (id, candidate) in candidates {
        if candidate.ambiguous {
            continue;
        }
        let Some((connection_id, cwd, connection_digest)) = candidate.binding else {
            continue;
        };
        let Ok(directory) = openat(&sessions, id.as_str(), flags, Mode::empty()) else {
            continue;
        };
        let Ok((bytes, stable)) = read_regular(&File::from(directory), "log.jsonl") else {
            continue;
        };
        if !stable {
            continue;
        }
        let Some(answer) = answer(&bytes, &candidate.agent, &candidate.item) else {
            continue;
        };
        let Ok(project) = fs::canonicalize(cwd) else {
            continue;
        };
        if !project.is_dir() {
            continue;
        }
        let Some(project) = project.to_str() else {
            continue;
        };
        results.push(RecordedResult {
            item: candidate.item,
            agent: candidate.agent,
            project: project.to_owned(),
            connection_id,
            answer,
            log_digest: crate::hex::lower_hex(&Sha256::digest(&bytes)),
            connection_digest,
        });
    }
    Ok(results)
}

fn canonical_uuid(value: &str) -> bool {
    uuid::Uuid::parse_str(value).is_ok_and(|id| id.to_string() == value)
}

fn same_file(left: &Metadata, right: &Metadata) -> bool {
    left.is_file()
        && right.is_file()
        && left.dev() == right.dev()
        && left.ino() == right.ino()
        && left.len() == right.len()
        && left.mtime() == right.mtime()
        && left.mtime_nsec() == right.mtime_nsec()
        && left.ctime() == right.ctime()
        && left.ctime_nsec() == right.ctime_nsec()
        && right.nlink() == 1
}

fn read_regular(directory: &File, name: &str) -> Result<(Vec<u8>, bool), ()> {
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let file = File::from(openat(directory, name, flags, Mode::empty()).map_err(|_| ())?);
    let before = file.metadata().map_err(|_| ())?;
    if !before.is_file()
        || before.nlink() != 1
        || before.len() > u64::try_from(MAX_FILE).map_err(|_| ())?
    {
        return Err(());
    }
    let mut bytes = Vec::new();
    file.try_clone()
        .map_err(|_| ())?
        .take(u64::try_from(MAX_FILE + 1).map_err(|_| ())?)
        .read_to_end(&mut bytes)
        .map_err(|_| ())?;
    if bytes.len() > MAX_FILE {
        return Err(());
    }
    let after = file.metadata().map_err(|_| ())?;
    let current = File::from(openat(directory, name, flags, Mode::empty()).map_err(|_| ())?)
        .metadata()
        .map_err(|_| ())?;
    let stable = same_file(&before, &after)
        && same_file(&after, &current)
        && u64::try_from(bytes.len()).ok() == Some(before.len());
    Ok((bytes, stable))
}

const MAX_FILE: usize = 16 * 1024 * 1024;
const MAX_LINE: usize = 256 * 1024;
const MAX_LINES: usize = 50_000;
const MAX_ANSWER: usize = 65_536;

// serde_json::Value alone silently accepts duplicate keys. Treat those logs as
// ambiguous instead of allowing an overwritten identity or turn boundary.
struct UniqueValue(Value);

impl<'de> Deserialize<'de> for UniqueValue {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct UniqueVisitor;
        impl<'de> Visitor<'de> for UniqueVisitor {
            type Value = UniqueValue;
            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a JSON value without duplicate fields")
            }
            fn visit_bool<E: serde::de::Error>(self, value: bool) -> Result<Self::Value, E> {
                Ok(UniqueValue(value.into()))
            }
            fn visit_i64<E: serde::de::Error>(self, value: i64) -> Result<Self::Value, E> {
                Ok(UniqueValue(value.into()))
            }
            fn visit_u64<E: serde::de::Error>(self, value: u64) -> Result<Self::Value, E> {
                Ok(UniqueValue(value.into()))
            }
            fn visit_f64<E: serde::de::Error>(self, value: f64) -> Result<Self::Value, E> {
                Number::from_f64(value)
                    .map(|number| UniqueValue(Value::Number(number)))
                    .ok_or_else(|| E::custom("invalid number"))
            }
            fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<Self::Value, E> {
                Ok(UniqueValue(value.into()))
            }
            fn visit_string<E: serde::de::Error>(self, value: String) -> Result<Self::Value, E> {
                Ok(UniqueValue(value.into()))
            }
            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::Null))
            }
            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(UniqueValue(Value::Null))
            }
            fn visit_seq<A: SeqAccess<'de>>(
                self,
                mut sequence: A,
            ) -> Result<Self::Value, A::Error> {
                let mut values = Vec::new();
                while let Some(value) = sequence.next_element::<UniqueValue>()? {
                    values.push(value.0);
                }
                Ok(UniqueValue(Value::Array(values)))
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut values = Map::new();
                while let Some(key) = map.next_key::<String>()? {
                    if values.contains_key(&key) {
                        return Err(serde::de::Error::custom("duplicate field"));
                    }
                    values.insert(key, map.next_value::<UniqueValue>()?.0);
                }
                Ok(UniqueValue(Value::Object(values)))
            }
        }
        deserializer.deserialize_any(UniqueVisitor)
    }
}

fn timestamp(value: &str) -> Option<(i64, u32)> {
    let b = value.as_bytes();
    if b.len() < 20
        || b[4] != b'-'
        || b[7] != b'-'
        || b[10] != b'T'
        || b[13] != b':'
        || b[16] != b':'
        || *b.last()? != b'Z'
    {
        return None;
    }
    let number = |range: std::ops::Range<usize>| -> Option<i64> {
        let digits = b.get(range)?;
        if !digits.iter().all(u8::is_ascii_digit) {
            return None;
        }
        std::str::from_utf8(digits).ok()?.parse().ok()
    };
    let (year, month, day, hour, minute, second) = (
        number(0..4)?,
        number(5..7)?,
        number(8..10)?,
        number(11..13)?,
        number(14..16)?,
        number(17..19)?,
    );
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let lengths = [
        31,
        if leap { 29 } else { 28 },
        31,
        30,
        31,
        30,
        31,
        31,
        30,
        31,
        30,
        31,
    ];
    if year < 1970
        || !(1..=12).contains(&month)
        || day < 1
        || day > lengths[usize::try_from(month - 1).ok()?]
        || hour > 23
        || minute > 59
        || second > 59
    {
        return None;
    }
    let fraction = &b[19..b.len() - 1];
    let nanos = if fraction.is_empty() {
        0
    } else {
        let digits = fraction.strip_prefix(b".")?;
        if digits.is_empty() || digits.len() > 9 || !digits.iter().all(u8::is_ascii_digit) {
            return None;
        }
        let parsed: u32 = std::str::from_utf8(digits).ok()?.parse().ok()?;
        parsed * 10_u32.pow(u32::try_from(9 - digits.len()).ok()?)
    };
    let adjusted_year = year - i64::from(month <= 2);
    let era = adjusted_year.div_euclid(400);
    let yoe = adjusted_year - era * 400;
    let adjusted_month = month + if month > 2 { -3 } else { 9 };
    let doy = (153 * adjusted_month + 2) / 5 + day - 1;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    Some((days * 86_400 + hour * 3_600 + minute * 60 + second, nanos))
}

fn valid_id(id: &Value) -> bool {
    id.as_str()
        .is_some_and(|s| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control))
        || id.as_i64().is_some()
        || id.as_u64().is_some()
}

pub(super) fn legacy_key(agent: &str, session: &str) -> String {
    let hash = Sha256::digest(format!("{agent}:{session}:1"));
    let mut bytes = [0; 16];
    bytes.copy_from_slice(&hash[..16]);
    bytes[6] = (bytes[6] & 15) | 0x40;
    bytes[8] = (bytes[8] & 63) | 0x80;
    uuid::Uuid::from_bytes(bytes).to_string()
}

fn each_line(
    bytes: &[u8],
    allow_large_agent_frames: bool,
    mut consume: impl FnMut(Value) -> Option<()>,
) -> Option<()> {
    if bytes.is_empty() || bytes.len() > MAX_FILE || bytes.last() != Some(&b'\n') {
        return None;
    }
    let mut count = 0;
    for line in bytes[..bytes.len() - 1].split(|byte| *byte == b'\n') {
        count += 1;
        if count > MAX_LINES || (line.len() > MAX_LINE && !allow_large_agent_frames) {
            return None;
        }
        let parsed: UniqueValue = serde_json::from_slice(line).ok()?;
        // Connection logs may contain large agent output that cannot create a
        // binding. Keep binding and client records within the stricter limit.
        if line.len() > MAX_LINE
            && (parsed.0.get("kind")?.as_str()? != "frame"
                || parsed.0.get("direction")?.as_str()? != "agent_to_client")
        {
            return None;
        }
        consume(parsed.0)?;
    }
    Some(())
}

#[expect(
    clippy::too_many_lines,
    reason = "Keep the ordered final-answer checks together"
)]
pub(super) fn answer(bytes: &[u8], agent: &str, item: &AttentionItem) -> Option<String> {
    if agent.is_empty()
        || item.subject_kind != AttentionSubjectKind::Session
        || item.kind != AttentionKind::TurnReady
        || legacy_key(agent, &item.subject_id) != item.source_operation_id
    {
        return None;
    }
    let creation = i64::try_from(item.created_at_ms / 1_000).ok()?;
    let mut previous = None;
    let mut request = None;
    let mut completed = false;
    let mut current = None::<String>;
    let mut seen = BTreeSet::new();
    let mut result = String::new();
    let mut last_is_answer = false;
    each_line(bytes, false, |event| {
        if event.get("session_id")?.as_str()? != item.subject_id {
            return None;
        }
        let time = timestamp(event.get("timestamp")?.as_str()?)?;
        if previous.is_some_and(|last| time < last) {
            return None;
        }
        previous = Some(time);
        if event.get("kind")?.as_str()? != "frame" {
            return Some(());
        }
        let payload = event.get("payload")?.as_object()?;
        if payload.get("jsonrpc")?.as_str()? != "2.0" {
            return None;
        }
        let direction = event.get("direction")?.as_str()?;
        let method = payload.get("method").and_then(Value::as_str);
        if direction == "client_to_agent" && method == Some("session/prompt") {
            let id = payload.get("id")?;
            if request.is_some()
                || !valid_id(id)
                || payload.get("params")?.get("sessionId")?.as_str()? != item.subject_id
            {
                return None;
            }
            request = Some(id.clone());
        } else if request.is_some()
            && direction == "agent_to_client"
            && method == Some("session/update")
        {
            let params = payload.get("params")?;
            if params.get("sessionId")?.as_str()? != item.subject_id {
                return None;
            }
            let update = params.get("update")?.as_object()?;
            let kind = update.get("sessionUpdate")?.as_str()?;
            if matches!(
                kind,
                "agent_message_chunk"
                    | "agent_thought_chunk"
                    | "user_message_chunk"
                    | "tool_call"
                    | "tool_call_update"
                    | "plan"
            ) {
                if completed {
                    return None;
                }
                last_is_answer = kind == "agent_message_chunk";
                if !last_is_answer {
                    current = None;
                    result.clear();
                }
            }
            if kind == "agent_message_chunk" {
                let id = update.get("messageId")?.as_str()?;
                if !valid_id(&Value::String(id.to_owned())) {
                    return None;
                }
                let content = update.get("content")?;
                if content.get("type")?.as_str()? != "text" {
                    return None;
                }
                let text = content.get("text")?.as_str()?;
                if text.contains('\0') {
                    return None;
                }
                if current.as_deref() != Some(id) {
                    if !seen.insert(id.to_owned()) {
                        return None;
                    }
                    current = Some(id.to_owned());
                    result.clear();
                }
                if result.len().checked_add(text.len())? > MAX_ANSWER {
                    return None;
                }
                result.push_str(text);
            }
        } else if request.is_some()
            && direction == "agent_to_client"
            && method.is_none()
            && payload.get("id") == request.as_ref()
        {
            if completed
                || payload.get("result")?.get("stopReason")?.as_str()? != "end_turn"
                || !last_is_answer
                || time.0 != creation
            {
                return None;
            }
            completed = true;
        }
        Some(())
    })?;
    if request.is_none() || !completed || result.is_empty() {
        None
    } else {
        Some(result)
    }
}

#[expect(
    clippy::option_option,
    reason = "Distinguish no matching binding from invalid evidence"
)]
fn connection_info(bytes: &[u8], session_id: &str) -> Option<Option<String>> {
    let mut project = None;
    let mut bindings = 0;
    let mut total_bindings = 0;
    let mut new_requests = 0;
    let mut loaded = false;
    let mut bound_before_new = false;
    let mut previous = None;
    each_line(bytes, true, |event| {
        let time = timestamp(event.get("timestamp")?.as_str()?)?;
        if previous.is_some_and(|last| time < last) {
            return None;
        }
        previous = Some(time);
        if event.get("kind")?.as_str()? == "session-bound" {
            if event.get("direction")?.as_str()? != "internal" {
                return None;
            }
            total_bindings += 1;
            if event.get("session_id")?.as_str()? == session_id {
                bindings += 1;
                bound_before_new |= new_requests == 0;
            }
        }
        if event.get("kind")?.as_str()? == "frame"
            && event.get("direction")?.as_str()? == "client_to_agent"
        {
            let payload = event.get("payload")?.as_object()?;
            match payload.get("method").and_then(Value::as_str) {
                Some("session/new") => {
                    new_requests += 1;
                    let cwd = payload.get("params")?.get("cwd")?.as_str()?;
                    if cwd.len() > 8_192
                        || cwd.chars().any(char::is_control)
                        || !Path::new(cwd).is_absolute()
                    {
                        return None;
                    }
                    project = Some(cwd.to_owned());
                }
                Some("session/load") => loaded = true,
                _ => {}
            }
        }
        Some(())
    })?;
    if bindings == 0 {
        Some(None)
    } else if bindings == 1
        && total_bindings == 1
        && new_requests == 1
        && !loaded
        && !bound_before_new
    {
        Some(Some(project?))
    } else {
        None
    }
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "test fixtures"
)]
mod tests {
    use super::*;
    use crate::{AttentionDraft, AttentionKind, AttentionStore, AttentionSubjectKind};
    use serde_json::{Value, json};

    const ID: &str = "11111111-2222-4333-8444-555555555555";
    const OP: &str = "8ffc0e0c-2d0b-41c2-acc5-3adb34f2efce";

    fn ready() -> AttentionItem {
        let directory = tempfile::tempdir().unwrap();
        let store = AttentionStore::new(directory.path(), None).unwrap();
        store
            .upsert(AttentionDraft {
                subject_kind: AttentionSubjectKind::Session,
                subject_id: ID.into(),
                session_name: None,
                phone_control: None,
                kind: AttentionKind::TurnReady,
                source_operation_id: OP.into(),
                created_at_ms: 1_796_453_601_000,
                linked_run_id: None,
                stage: None,
                code: None,
                withdrawal: None,
                result_id: None,
            })
            .unwrap()
            .items
            .remove(0)
    }

    #[expect(
        clippy::needless_pass_by_value,
        reason = "fixtures construct payloads inline"
    )]
    fn frame(time: &str, direction: &str, payload: Value) -> Value {
        json!({"timestamp":time,"direction":direction,"kind":"frame","session_id":ID,"payload":payload})
    }

    fn lines(values: &[Value]) -> Vec<u8> {
        let mut bytes = values
            .iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            .into_bytes();
        bytes.push(b'\n');
        bytes
    }

    #[test]
    fn only_a_single_matching_completed_final_answer_is_accepted() {
        let records = vec![
            frame(
                "2026-12-05T06:53:20.000Z",
                "client_to_agent",
                json!({"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":ID}}),
            ),
            frame(
                "2026-12-05T06:53:20.900Z",
                "agent_to_client",
                json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":ID,"update":{"sessionUpdate":"agent_message_chunk","messageId":"final","content":{"type":"text","text":"Final answer."}}}}),
            ),
            frame(
                "2026-12-05T06:53:21.500Z",
                "agent_to_client",
                json!({"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}),
            ),
        ];
        assert_eq!(
            answer(&lines(&records), "codex", &ready()).as_deref(),
            Some("Final answer.")
        );
        let mut ambiguous = records.clone();
        ambiguous.push(records[0].clone());
        assert!(answer(&lines(&ambiguous), "codex", &ready()).is_none());
        let mut changed = ready();
        changed.created_at_ms += 1_000;
        assert!(answer(&lines(&records), "codex", &changed).is_none());
        assert!(answer(&lines(&records), "other-agent", &ready()).is_none());
        let duplicate = String::from_utf8(lines(&records)).unwrap().replace(
            "\"messageId\":\"final\"",
            "\"messageId\":\"final\",\"messageId\":\"final\"",
        );
        assert!(answer(duplicate.as_bytes(), "codex", &ready()).is_none());
        let mut truncated = lines(&records);
        truncated.pop();
        assert!(answer(&truncated, "codex", &ready()).is_none());
        let mut oversized = records;
        oversized[1]["padding"] = json!("x".repeat(MAX_LINE));
        assert!(answer(&lines(&oversized), "codex", &ready()).is_none());
    }

    #[test]
    fn original_project_requires_one_unambiguous_session_binding() {
        let connection = vec![
            json!({"timestamp":"2026-12-05T06:40:00.000Z","direction":"client_to_agent","kind":"frame","payload":{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/project"}}}),
            json!({"timestamp":"2026-12-05T06:40:01.000Z","direction":"internal","kind":"session-bound","session_id":ID,"payload":{}}),
        ];
        assert_eq!(
            connection_info(&lines(&connection), ID),
            Some(Some("/project".into()))
        );
        let mut ambiguous = connection.clone();
        ambiguous.insert(1, connection[0].clone());
        assert!(connection_info(&lines(&ambiguous), ID).is_none());
        assert_eq!(
            connection_info(&lines(&connection), "different"),
            Some(None)
        );
    }

    #[test]
    fn large_connection_frames_are_ignored_only_when_they_are_agent_responses() {
        let response = json!({
            "timestamp":"2026-12-05T06:40:00.000Z",
            "direction":"agent_to_client",
            "kind":"frame",
            "payload":{"text":format!("{ID}{}", "x".repeat(MAX_LINE))},
        });
        assert_eq!(
            connection_info(&lines(std::slice::from_ref(&response)), ID),
            Some(None)
        );

        let mut request = response.clone();
        request["direction"] = json!("client_to_agent");
        assert!(connection_info(&lines(&[request]), ID).is_none());

        let mut binding = response.clone();
        binding["kind"] = json!("session-bound");
        binding["direction"] = json!("internal");
        binding["session_id"] = json!(ID);
        assert!(connection_info(&lines(&[binding]), ID).is_none());

        let duplicate = String::from_utf8(lines(std::slice::from_ref(&response)))
            .unwrap()
            .replace(
                "\"direction\":\"agent_to_client\"",
                "\"direction\":\"agent_to_client\",\"direction\":\"agent_to_client\"",
            );
        assert!(connection_info(duplicate.as_bytes(), ID).is_none());
        let duplicate_payload = String::from_utf8(lines(&[response]))
            .unwrap()
            .replace("\"text\":", "\"text\":\"ignored\",\"text\":");
        assert!(connection_info(duplicate_payload.as_bytes(), ID).is_none());
    }

    #[test]
    fn reads_only_matching_unchanged_files_without_starting_a_session() {
        use std::fs;
        let root = tempfile::tempdir().unwrap();
        let connections = root.path().join("connections");
        let session = root.path().join("sessions").join(ID);
        fs::create_dir_all(&connections).unwrap();
        fs::create_dir_all(&session).unwrap();
        let connection = vec![
            json!({"timestamp":"2026-12-05T06:40:00.000Z","direction":"client_to_agent","kind":"frame","payload":{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":root.path().to_str().unwrap()}}}),
            json!({"timestamp":"2026-12-05T06:40:01.000Z","direction":"internal","kind":"session-bound","session_id":ID,"payload":{}}),
        ];
        let records = vec![
            frame(
                "2026-12-05T06:53:20.000Z",
                "client_to_agent",
                json!({"jsonrpc":"2.0","id":4,"method":"session/prompt","params":{"sessionId":ID}}),
            ),
            frame(
                "2026-12-05T06:53:20.900Z",
                "agent_to_client",
                json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":ID,"update":{"sessionUpdate":"agent_message_chunk","messageId":"final","content":{"type":"text","text":"Final answer."}}}}),
            ),
            frame(
                "2026-12-05T06:53:21.500Z",
                "agent_to_client",
                json!({"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}),
            ),
        ];
        let connection_path = connections.join("aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jsonl");
        fs::write(&connection_path, lines(&connection)).unwrap();
        let unrelated = [
            json!({"timestamp":"2026-12-05T06:40:00.000Z","direction":"client_to_agent","kind":"frame","payload":{"jsonrpc":"2.0","method":"session/new","params":{"cwd":root.path().to_str().unwrap()}}}),
            json!({"timestamp":"2026-12-05T06:40:01.000Z","direction":"internal","kind":"session-bound","session_id":"22222222-2222-4222-8222-222222222222","payload":{}}),
            json!({"timestamp":"2026-12-05T06:40:02.000Z","direction":"agent_to_client","kind":"frame","payload":{"text":format!("{ID}{}", "x".repeat(MAX_LINE))}}),
        ];
        fs::write(
            connections.join("bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.jsonl"),
            lines(&unrelated),
        )
        .unwrap();
        fs::write(session.join("log.jsonl"), lines(&records)).unwrap();
        let snapshot = AttentionSnapshot {
            generation: 1,
            items: vec![ready()],
        };
        let found = collect(root.path(), &snapshot, &["codex".into()]).unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].answer, "Final answer.");
        assert_eq!(found[0].project, root.path().to_str().unwrap());
        let valid = || {
            revalidate(
                root.path(),
                &found[0].item,
                &found[0].agent,
                &found[0].connection_id,
                &found[0].log_digest,
                &found[0].connection_digest,
            )
        };
        assert!(valid().is_some());
        fs::write(session.join("log.jsonl"), b"changed\n").unwrap();
        assert!(valid().is_none());
        fs::write(session.join("log.jsonl"), lines(&records)).unwrap();
        let mut ambiguous = connection;
        ambiguous.push(ambiguous[1].clone());
        fs::write(connection_path, lines(&ambiguous)).unwrap();
        assert!(valid().is_none());
        assert!(
            collect(root.path(), &snapshot, &["codex".into()])
                .unwrap()
                .is_empty()
        );
    }
}
