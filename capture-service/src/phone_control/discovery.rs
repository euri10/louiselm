//! Closed, bounded responses for authenticated Session discovery.

use serde::Deserialize;
use serde_json::Value;

use super::authority::Refusal;
use super::{Request, fixed, valid_string};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SessionList {
    v: u64,
    #[serde(rename = "type")]
    kind: String,
    controller_id: String,
    operation_id: String,
    list_revision: u64,
    #[serde(rename = "unchecked")]
    _unchecked: bool,
    #[serde(rename = "hidden_count")]
    _hidden_count: u16,
    sessions: Vec<SessionSummary>,
    next_after: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SessionSummary {
    subject_id: String,
    name: String,
    agent: String,
    project: String,
    status: String,
    truncated: bool,
    name_truncated: bool,
    local_id: Option<String>,
    session_id: Option<String>,
    unread_turn_id: Option<String>,
    failure: Option<String>,
    failure_resets_at: Option<u64>,
}

/// The editor's own short name, such as session-5. It repeats across editors and restarts.
fn valid_local_id(id: &str) -> bool {
    id.strip_prefix("session-").is_some_and(|number| {
        (1..=6).contains(&number.len())
            && !number.starts_with('0')
            && number.bytes().all(|byte| byte.is_ascii_digit())
    })
}

/// A reset time (Unix seconds, up to year 9999) belongs only to a confirmed usage limit.
pub(super) fn valid_failure_reset(failure: Option<&str>, resets_at: Option<u64>) -> bool {
    resets_at
        .is_none_or(|time| failure == Some("usage_limit") && (1..=253_402_300_799).contains(&time))
}

fn valid_summary(row: &SessionSummary) -> bool {
    !row.agent.is_empty()
        && row.project.starts_with('/')
        && (!row.name_truncated || row.truncated)
        && [&row.name, &row.agent, &row.project]
            .into_iter()
            .all(|value| valid_string(value) && value.len() <= 512)
        && row.local_id.as_deref().is_none_or(valid_local_id)
        && row.session_id.as_ref().is_none_or(|id| {
            valid_string(id)
                && id
                    .strip_prefix(&row.agent)
                    .and_then(|suffix| suffix.strip_prefix('/'))
                    .is_some_and(|acp| !acp.is_empty())
        })
        && row.unread_turn_id.as_ref().is_none_or(|turn| {
            row.status != "disposing" && matches!(fixed::<16>(turn), Ok(bytes) if bytes != [0; 16])
        })
        && matches!(
            row.failure.as_deref(),
            None | Some("error" | "usage_limit" | "warning")
        )
        && valid_failure_reset(row.failure.as_deref(), row.failure_resets_at)
        && matches!(
            row.status.as_str(),
            "starting"
                | "ready"
                | "admitting"
                | "configuring"
                | "preparing"
                | "prompting"
                | "running"
                | "waiting_permission"
                | "cancelling"
                | "disposing"
                | "error"
        )
}

pub(super) fn validate_session_list(bytes: &[u8], request: &Request) -> Result<Value, Refusal> {
    if bytes.len() >= super::MAX_FRAME {
        return Err(Refusal::Unavailable);
    }
    // A controller may return the same closed refusal as any other read.
    let value: Value = serde_json::from_slice(bytes).map_err(|_| Refusal::Unavailable)?;
    if value.get("type").and_then(Value::as_str) == Some("error") {
        return super::socket::validate_read_response(bytes, request);
    }
    // Serde also accepts positional arrays for structs and null for Option.
    // Check object shape here, then decode the original bytes to catch duplicate keys.
    let rows = value["sessions"].as_array().ok_or(Refusal::Unavailable)?;
    if rows.iter().any(|row| {
        row.as_object()
            .is_none_or(|fields| fields.values().any(Value::is_null))
    }) {
        return Err(Refusal::Unavailable);
    }
    let page: SessionList = serde_json::from_slice(bytes).map_err(|_| Refusal::Unavailable)?;
    let payload = fixed::<17>(&request.payload).map_err(|_| Refusal::Unavailable)?;
    let (limit, after) = payload.split_last().ok_or(Refusal::Unavailable)?;
    if page.v != 3
        || !(1..=super::MAX_INTEGER).contains(&page.list_revision)
        || page.kind != "session_list"
        || page.controller_id != request.controller_id
        || page.operation_id != request.operation_id
        || page.sessions.len() > usize::from(*limit)
    {
        return Err(Refusal::Unavailable);
    }
    let mut previous = <[u8; 16]>::try_from(after).map_err(|_| Refusal::Unavailable)?;
    for row in &page.sessions {
        let id = fixed::<16>(&row.subject_id).map_err(|_| Refusal::Unavailable)?;
        if id <= previous || !valid_summary(row) {
            return Err(Refusal::Unavailable);
        }
        previous = id;
    }
    if !page.next_after.is_empty()
        && page.sessions.last().map(|row| &row.subject_id) != Some(&page.next_after)
    {
        return Err(Refusal::Unavailable);
    }
    Ok(value)
}

#[cfg(test)]
#[allow(clippy::unwrap_used, reason = "closed discovery fixture assertions")]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn session_list_requires_an_intact_v3_page_and_advancing_cursor() {
        let page: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/session-list-v3.json"
        ))
        .unwrap();
        let mut request: Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":page["controller_id"], "subject_id":"00".repeat(16),
            "action":49, "payload":format!("{}32","00".repeat(16)), "payload_hash":"07".repeat(32),
            "operation_id":page["operation_id"], "expected_revision":0, "interaction":0, "signature":""
        })).unwrap();
        let validate =
            |value: &Value| validate_session_list(&serde_json::to_vec(value).unwrap(), &request);
        let refused = Err(Refusal::Unavailable);
        assert_eq!(validate(&page), Ok(page.clone()));
        let mut partial = page.clone();
        partial["hidden_count"] = json!(65535);
        partial["unchecked"] = json!(true);
        assert_eq!(validate(&partial), Ok(partial.clone()));
        partial.as_object_mut().unwrap().remove("unchecked");
        assert_eq!(validate(&partial), refused);
        let mut missing = page.clone();
        missing.as_object_mut().unwrap().remove("hidden_count");
        assert_eq!(validate(&missing), refused);
        let mut short = page.clone();
        short["next_after"] = page["sessions"][0]["subject_id"].clone();
        assert_eq!(validate(&short), Ok(short.clone()));
        for (field, value) in [
            ("v", json!(1)),
            ("v", json!(2)),
            ("hidden_count", json!(-1)),
            ("hidden_count", json!(65536)),
            ("hidden_count", json!(1.5)),
            ("hidden_count", json!("1")),
            ("hidden_count", Value::Null),
            ("unchecked", json!(1)),
            ("list_revision", json!(0)),
            ("list_revision", json!(super::super::MAX_INTEGER + 1)),
            ("next_after", json!("44".repeat(16))),
            ("extra", json!(true)),
            (
                "sessions",
                json!([page["sessions"][0], page["sessions"][0]]),
            ),
        ] {
            let mut bad = page.clone();
            bad[field] = value;
            assert_eq!(validate(&bad), refused, "{field}");
        }
        for (field, value) in [
            ("local_id", json!("session-0")),
            ("local_id", json!("session-05")),
            ("local_id", json!("session-1234567")),
            ("local_id", json!("session-5 ")),
            ("local_id", json!("private name")),
            ("local_id", Value::Null),
            ("session_id", json!("other/id")),
            ("session_id", json!("codex/")),
            ("session_id", json!(format!("codex/{}", "x".repeat(8187)))),
            ("failure", json!("limit")),
            ("failure", Value::Null),
            ("session_id", Value::Null),
            ("unread_turn_id", Value::Null),
            ("unread_turn_id", json!("00".repeat(16))),
            ("unread_turn_id", json!("AA".repeat(16))),
            ("name_truncated", json!(true)),
            ("name", json!("é".repeat(257))),
            ("status", json!("disposed")),
            ("status", json!("disposing")),
            ("preview", json!("text")),
        ] {
            let mut bad = page.clone();
            bad["sessions"][0][field] = value;
            assert_eq!(validate(&bad), refused, "{field}");
        }
        let mut bare = page.clone();
        let row = bare["sessions"][0].as_object_mut().unwrap();
        for field in ["local_id", "session_id", "unread_turn_id", "failure"] {
            row.remove(field);
        }
        row.insert("status".into(), json!("disposing"));
        assert_eq!(validate(&bare), Ok(bare.clone()));
        bare["sessions"][0]
            .as_object_mut()
            .unwrap()
            .remove("name_truncated");
        assert_eq!(validate(&bare), refused);
        let encoded = page.to_string();
        let duplicate = encoded.replace("\"failure\":", "\"failure\":\"warning\",\"failure\":");
        assert_eq!(
            validate_session_list(duplicate.as_bytes(), &request),
            refused
        );
        let mut oversized = encoded.as_bytes().to_vec();
        oversized.resize(super::super::MAX_FRAME, b' ');
        assert_eq!(validate_session_list(&oversized, &request), refused);
        request.payload = format!("{}32", "33".repeat(16));
        assert_eq!(validate_session_list(encoded.as_bytes(), &request), refused);
    }

    #[test]
    fn a_reset_time_belongs_only_to_a_usage_limit_row() {
        let mut page: Value = serde_json::from_str(include_str!(
            "../../../android/app/src/test/resources/session-list-v3.json"
        ))
        .unwrap();
        let request: Request = serde_json::from_value(json!({
            "grant_id":"04".repeat(16), "grant_revision":1, "period_id":"05".repeat(16),
            "receiver_identity":"06".repeat(32), "controller_id":page["controller_id"], "subject_id":"00".repeat(16),
            "action":49, "payload":format!("{}32","00".repeat(16)), "payload_hash":"07".repeat(32),
            "operation_id":page["operation_id"], "expected_revision":0, "interaction":0, "signature":""
        })).unwrap();
        let mut accepts = |failure: &str, resets_at: Value| {
            page["sessions"][0]["failure"] = json!(failure);
            page["sessions"][0]["failure_resets_at"] = resets_at;
            validate_session_list(page.to_string().as_bytes(), &request).is_ok()
        };
        assert!(accepts("usage_limit", json!(1_798_300_800)));
        assert!(!accepts("error", json!(1_798_300_800)));
        for bad in [
            json!(0),
            json!(1.5),
            json!(253_402_300_800_u64),
            Value::Null,
        ] {
            assert!(!accepts("usage_limit", bad));
        }
    }
}
