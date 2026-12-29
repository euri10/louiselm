//! Shared projection, pagination, and bounded result envelopes.
use super::{json_value, metrics};
use crate::{
    cli::Query,
    error::{Failure, Result},
    model, store,
};
use rusqlite::{Connection, params_from_iter, types::Value as SqlValue};
use serde_json::{Map, Value, json};

const PAGE_BYTES: usize = 32768;

pub(super) fn rows(
    connection: &Connection,
    query: &Query,
    sql: &str,
    mut parameters: Vec<SqlValue>,
    names: &[&str],
    documents: bool,
    discovery: &str,
) -> Result<Value> {
    let allowed = if documents && names.is_empty() {
        metrics::call_fields()
    } else {
        names.iter().map(|s| (*s).to_owned()).collect()
    };
    validate_fields(query.fields.as_deref(), &allowed, discovery)?;
    let generation = store::generation(connection)?;
    let signature = model::digest(format!("{sql}:{parameters:?}:{:?}", query.fields).as_bytes());
    let offset = cursor(query.cursor.as_deref(), generation, &signature)?;
    let limit_slot = parameters.len() + 1;
    parameters.extend([
        SqlValue::Integer(i64::from(query.limit) + 1),
        SqlValue::Integer(offset),
    ]);
    let sql = format!("{sql} LIMIT ?{limit_slot} OFFSET ?{}", limit_slot + 1);
    let mut statement = connection.prepare(&sql)?;
    let mut records = statement.query(params_from_iter(parameters))?;
    let mut response = json!({"schema_version":1,"generation":generation,"rows":[],"scope":query,"coverage":store::coverage(connection)?,"next_cursor":null});
    let overhead = serde_json::to_vec(&response)?.len();
    let mut row_bytes = 0;
    let mut more = false;
    let mut result = Vec::new();
    while let Some(row) = records.next()? {
        if result.len() == query.limit as usize {
            more = true;
            break;
        }
        let value = if documents {
            serde_json::from_str::<Value>(&row.get::<_, String>(0)?)?
        } else {
            let mut object = Map::new();
            for (i, name) in names.iter().enumerate() {
                let value = json_value(row.get(i)?);
                let value = if name.starts_with("option:") {
                    value
                        .as_str()
                        .and_then(|s| serde_json::from_str(s).ok())
                        .unwrap_or(Value::Null)
                } else {
                    value
                };
                object.insert((*name).to_owned(), value);
            }
            Value::Object(object)
        };
        // The empty envelope already includes both array brackets.
        let value = project(value, query.fields.as_deref());
        row_bytes += serde_json::to_vec(&value)?.len() + usize::from(!result.is_empty());
        result.push(value);
        if overhead + row_bytes > PAGE_BYTES {
            break;
        }
    }
    // Only the cursor can grow after the last row has been read.
    loop {
        if more {
            let end = offset
                .checked_add_unsigned(result.len() as u64)
                .ok_or_else(|| Failure::query("Cursor offset too large"))?;
            response["next_cursor"] = json!(format!("{generation}:{end}:{signature}"));
        }
        if serde_json::to_vec(&response)?.len() + row_bytes <= PAGE_BYTES {
            response["rows"] = Value::Array(result);
            return Ok(response);
        }
        if result.len() <= 1 {
            return Err(Failure::query(
                "One row exceeds the response budget; select fewer --fields",
            ));
        }
        if let Some(last) = result.pop() {
            row_bytes -= serde_json::to_vec(&last)?.len() + 1;
        }
        more = true;
    }
}

pub(super) fn validate_fields(
    fields: Option<&str>,
    allowed: &[String],
    discovery: &str,
) -> Result<()> {
    if let Some(fields) = fields {
        for field in fields.split(',') {
            if !allowed.iter().any(|name| name == field) {
                return Err(Failure::query(format!(
                    "Unknown projected field {field:?}; inspect louiselm-usage schema {discovery}. For stats, project only metrics and selected group dimensions."
                )));
            }
        }
    }
    Ok(())
}

pub(super) fn project(value: Value, fields: Option<&str>) -> Value {
    let Some(fields) = fields else {
        return value;
    };
    let mut object = Map::new();
    for field in fields.split(',') {
        let value = value.get(field).unwrap_or(&Value::Null);
        object.insert(field.to_owned(), value.clone());
    }
    Value::Object(object)
}

pub(super) fn cursor(cursor: Option<&str>, generation: i64, signature: &str) -> Result<i64> {
    let Some(cursor) = cursor else { return Ok(0) };
    let parts: Vec<_> = cursor.split(':').collect();
    if parts.len() != 3 || parts[0] != generation.to_string() || parts[2] != signature {
        return Err(Failure::query(
            "Cursor does not match this query/index generation; restart the query",
        ));
    }
    parts[1]
        .parse::<i64>()
        .ok()
        .filter(|n| *n >= 0)
        .ok_or_else(|| Failure::query("Invalid cursor offset"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::query::calls;
    use rusqlite::trace::{TraceEvent, TraceEventCodes};
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    fn query() -> Query {
        Query {
            limit: 1000,
            level: "all".into(),
            children: "all".into(),
            ..Query::default()
        }
    }

    #[test]
    fn capped_page_reads_coverage_once_and_resumes_at_first_omitted_call() -> Result<()> {
        let mut db = Connection::open_in_memory()?;
        db.execute_batch(include_str!("../schema.sql"))?;
        for id in 100..164 {
            db.execute(
                "INSERT INTO call_facts VALUES(?1,'source',json_object('id',?1,'tool',?2))",
                rusqlite::params![id, "é".repeat(512)],
            )?;
        }
        let reads = Arc::new(AtomicUsize::new(0));
        let counter = reads.clone();
        db.trace_v2(
            TraceEventCodes::SQLITE_TRACE_STMT,
            Some(move |event: TraceEvent<'_>| {
                if let TraceEvent::Stmt(_, sql) = event
                    && sql.starts_with("SELECT count(*)")
                {
                    counter.fetch_add(1, Ordering::Relaxed);
                }
            }),
        )?;
        let page = calls(&db, &query())?;
        assert_eq!(page["coverage"]["canonical_calls"], 64);
        assert!(serde_json::to_vec(&page)?.len() <= 32768);
        assert_eq!(
            reads.load(Ordering::Relaxed),
            2,
            "one source and one call count"
        );
        let cursor = serde_json::from_value::<String>(page["next_cursor"].clone())?;
        let next = calls(
            &db,
            &Query {
                cursor: Some(cursor),
                ..query()
            },
        )?;
        let count = page["rows"].as_array().map_or(0, Vec::len);
        assert!(count > 0 && count < 64);
        assert_eq!(next["rows"][0]["id"], 100 + count);
        Ok(())
    }

    #[test]
    fn final_row_can_use_the_full_budget_without_a_cursor() -> Result<()> {
        let db = Connection::open_in_memory()?;
        db.execute_batch(include_str!("../schema.sql"))?;
        db.execute(
            "INSERT INTO call_facts VALUES('1','source','{\"tool\":\"\"}')",
            [],
        )?;
        let free = 32768 - serde_json::to_vec(&calls(&db, &query())?)?.len();
        db.execute(
            "UPDATE call_facts SET data=json_object('tool',?1)",
            ["x".repeat(free)],
        )?;
        let full = calls(&db, &query())?;
        assert_eq!(serde_json::to_vec(&full)?.len(), 32768);
        assert!(full["next_cursor"].is_null());
        db.execute(
            "UPDATE call_facts SET data=json_object('tool',?1)",
            ["x".repeat(free + 1)],
        )?;
        assert!(
            matches!(calls(&db,&query()), Err(e) if e.exit==2 && e.message.contains("select fewer --fields"))
        );
        Ok(())
    }
}
