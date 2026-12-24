//! Forget both physical copies of a Session. Keep only a hashed exclusion.
use super::{index, vectors};
use crate::{
    error::{Failure, Result},
    model::digest,
    store,
};
use rusqlite::Connection;
use serde_json::{Value, json};
use std::{fs, path::Path};

pub(super) fn run(
    db: &Connection,
    path: &Path,
    session: &str,
    allow: bool,
    preview: bool,
) -> Result<Value> {
    let id = match session.split_once(':') {
        Some(("acp" | "claude" | "codex" | "opencode" | "copilot" | "gemini", id))
            if !id.contains(":agent:") =>
        {
            id
        }
        _ => session,
    };
    if id.trim().is_empty() {
        return Err(Failure::query("Specify a nonempty Session ID"));
    }
    let hash = digest(id.as_bytes());
    let events: i64 = db.query_row(
        "SELECT count(*) FROM events WHERE native=?1 OR session=?1",
        [id],
        |r| r.get(0),
    )?;
    let excluded: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM forgotten WHERE id=?)",
        [&hash],
        |r| r.get(0),
    )?;
    // Native child Sessions share a shard. Invalidate the whole shard when
    // removing one of its members, even when the file has already vanished.
    let native: String = db.query_row(
        "SELECT coalesce((SELECT native FROM events WHERE session=?1 LIMIT 1),?1)",
        [id],
        |r| r.get(0),
    )?;
    let vectors = vectors::file(path, &native);
    let bytes = if vectors.try_exists()? {
        store::check_private(&vectors, false)?;
        fs::metadata(&vectors)?.len()
    } else {
        0
    };
    let plan = json!({"dry_run":preview,"allow":allow,"events":events,"vector_bytes":bytes,"excluded":excluded});
    if preview || (allow && !excluded) || (!allow && excluded && events == 0 && bytes == 0) {
        return Ok(plan);
    }
    if allow {
        db.execute("DELETE FROM forgotten WHERE id=?", [hash])?;
        // Reconsider excluded files and connection bindings on the next import.
        db.execute("UPDATE checkpoints SET digest='' WHERE context='null' OR json_type(context,'$.projects') IS NOT NULL", [])?;
    } else {
        db.execute("INSERT OR IGNORE INTO forgotten VALUES(?)", [&hash])?;
        db.execute("UPDATE checkpoints SET context='null' WHERE source IN (SELECT source FROM events WHERE native=?1 OR session=?1)",[id])?;
        db.execute("UPDATE checkpoints SET context=json_remove(context,'$.projects.'||?1) WHERE json_type(context,'$.projects.'||?1) IS NOT NULL",[&hash])?;
        db.execute("DELETE FROM events WHERE native=?1 OR session=?1", [id])?;
        purge(db)?;
        if vectors::exists(db)? {
            db.execute("DELETE FROM vectors WHERE native=?", [native])?;
        }
        if vectors.try_exists()? {
            fs::remove_file(vectors)?;
        }
    }
    index::changed(db, None)?;
    Ok(plan)
}

pub(super) fn purge(db: &Connection) -> Result<()> {
    if super::inverted::enabled(db)? {
        db.execute("UPDATE tantivy SET rebuild=1", [])?;
        return Ok(());
    }
    // FTS5 delete markers alone leave old terms in segment pages.
    db.execute_batch(
        "INSERT INTO words(words) VALUES('rebuild'); INSERT INTO grams(grams) VALUES('rebuild');",
    )?;
    Ok(())
}
