//! SQLite owns turn identities and checksums. Flat little-endian shards can
//! be replaced independently: readers never trust a mismatched file.
use super::{
    Mode,
    embedding::{self, DIM, Model},
    redact,
};
use crate::{
    error::{Failure, Result},
    model::digest,
    store,
};
use mmap_snapshot::Mmap;
use rusqlite::{Connection, params};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs,
    io::Write,
    ops::Range,
    path::{Path, PathBuf},
};
use tempfile::NamedTempFile;

const WIDTH: usize = DIM * 4;
const USERS:&str="e.kind='user' AND e.own_output=0 AND NOT EXISTS(SELECT 1 FROM mirrors WHERE proxy=e.id)
 AND NOT EXISTS(SELECT 1 FROM mirrors m JOIN events p ON p.id=m.proxy WHERE m.canonical=e.id AND p.own_output=1)";

pub(super) fn file(path: &Path, native: &str) -> PathBuf {
    path.with_added_extension(format!("{}.f32", digest(native.as_bytes())))
}

pub(super) fn exists(db: &Connection) -> Result<bool> {
    Ok(db.table_exists(None, "vectors")?)
}

fn snapshot(path: &Path) -> Result<Option<Mmap>> {
    if !path.try_exists()? {
        return Ok(None);
    }
    store::check_private(path, false)?;
    Ok(Some(Mmap::open(path)?))
}

struct Turn {
    id: String,
    text: String,
}

// Read only centrally redacted events. A new user prompt always ends the
// preceding turn, even when that prompt is a hidden mirror.
fn turns(db: &Connection, native: &str) -> Result<Vec<Turn>> {
    let mut stmt = db.prepare_cached(&format!(
        "SELECT e.id,e.session,e.kind,e.body,coalesce(e.project,''),({USERS}),e.own_output
 FROM events e WHERE e.native=? AND e.kind IN ('user','agent') ORDER BY e.session,e.ordinal"
    ))?;
    let mut rows = stmt.query([native])?;
    let mut turns = Vec::new();
    let mut current = None;
    while let Some(row) = rows.next()? {
        let session: String = row.get(1)?;
        let body: String = row.get(3)?;
        if row.get::<_, String>(2)? == "user" {
            current = None;
            if row.get::<_, bool>(5)? {
                let project = row
                    .get::<_, String>(4)?
                    .chars()
                    .take(80)
                    .collect::<String>();
                let source = session.split(':').next().unwrap_or_default();
                turns.push(Turn {
                    id: row.get(0)?,
                    text: format!("[{source} {project}]\nUser: {body}"),
                });
                current = Some(session);
            }
        } else if current.as_ref() == Some(&session)
            && !row.get::<_, bool>(6)?
            && let Some(turn) = turns.last_mut()
        {
            turn.text.push_str("\nAgent: ");
            turn.text.push_str(&body);
        }
    }
    Ok(turns)
}

#[derive(PartialEq)]
struct Entry {
    id: String,
    content: String,
    range: Range<usize>,
    checksum: String,
}

fn entries(db: &Connection, native: &str, fingerprint: &str, map: &[u8]) -> Result<Vec<Entry>> {
    let mut stmt=db.prepare_cached("SELECT event,content,start,end,checksum FROM vectors WHERE native=? AND fingerprint=? ORDER BY start")?;
    let mut rows = stmt.query([native, fingerprint])?;
    let mut result = Vec::new();
    while let Some(row) = rows.next()? {
        let offset = |i| {
            usize::try_from(row.get::<_, i64>(i)?)
                .map_err(|_| Failure::storage("Invalid vector offset"))
        };
        let range = offset(2)?..offset(3)?;
        let checksum: String = row.get(4)?;
        if let Some(bytes) = map.get(range.clone())
            && !bytes.is_empty()
            && bytes.len().is_multiple_of(WIDTH)
            && digest(bytes) == checksum
        {
            result.push(Entry {
                id: row.get(0)?,
                content: row.get(1)?,
                range,
                checksum,
            });
        }
    }
    Ok(result)
}

fn rebuild(db: &Connection, path: &Path, native: &str, model: &mut Model) -> Result<usize> {
    let old = snapshot(path)?;
    let bytes = old.as_deref().unwrap_or_default();
    let cached = entries(db, native, &model.fingerprint, bytes)?;
    let mut data = Vec::new();
    let mut next = Vec::new();
    let mut changed = 0;
    for turn in turns(db, native)? {
        let content = digest(turn.text.as_bytes());
        let start = data.len();
        if let Some(hit) = cached.iter().find(|e| e.content == content) {
            data.extend_from_slice(&bytes[hit.range.clone()]);
        } else {
            let passages = embedding::chunks(model.engine.as_ref(), &turn.text)?;
            for batch in passages.chunks(8) {
                for vector in embedding::embed(model.engine.as_mut(), batch)? {
                    data.extend(vector.into_iter().flat_map(f32::to_le_bytes));
                }
            }
            changed += 1;
        }
        next.push(Entry {
            id: turn.id,
            content,
            range: start..data.len(),
            checksum: digest(&data[start..]),
        });
    }
    if data == bytes && cached == next {
        return Ok(0);
    }
    if data != bytes {
        let mut tmp = NamedTempFile::new_in(
            path.parent()
                .ok_or_else(|| Failure::storage("Missing vector directory"))?,
        )?;
        tmp.write_all(&data)?;
        tmp.persist(path).map_err(|e| e.error)?;
    }
    db.execute("DELETE FROM vectors WHERE native=?", [native])?;
    let mut insert = db.prepare_cached("INSERT INTO vectors VALUES(?,?,?,?,?,?,?)")?;
    for entry in next {
        insert.execute(params![
            native,
            entry.id,
            model.fingerprint,
            entry.content,
            i64::try_from(entry.range.start)
                .map_err(|_| Failure::storage("Vector file too large"))?,
            i64::try_from(entry.range.end)
                .map_err(|_| Failure::storage("Vector file too large"))?,
            entry.checksum
        ])?;
    }
    Ok(changed)
}

pub(super) fn refresh(
    db: &Connection,
    path: &Path,
    mut model: Option<&mut Model>,
) -> Result<usize> {
    if model.is_none() && !exists(db)? {
        return Ok(0);
    }
    db.execute_batch("CREATE TABLE IF NOT EXISTS vectors(
 native TEXT,event TEXT PRIMARY KEY,fingerprint TEXT,content TEXT,start INTEGER,end INTEGER,checksum TEXT);
 CREATE INDEX IF NOT EXISTS vector_session ON vectors(native);")?;
    let mut stmt = db.prepare(&format!(
        "SELECT native,max(eligible) FROM (
         SELECT native,0 AS eligible FROM vectors UNION ALL
         SELECT e.native,1 FROM events e WHERE {USERS}) GROUP BY native"
    ))?;
    let natives = stmt
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?)))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut changed = 0;
    for (native, eligible) in natives {
        let shard = file(path, &native);
        if eligible && let Some(engine) = model.as_deref_mut() {
            changed += rebuild(db, &shard, &native, engine)?;
        } else {
            db.execute("DELETE FROM vectors WHERE native=?", [&native])?;
            if shard.try_exists()? {
                store::check_private(&shard, false)?;
                fs::remove_file(shard)?;
            }
        }
    }
    Ok(changed)
}

struct Shard {
    map: Mmap,
    entries: Vec<Entry>,
}

#[derive(Default)]
pub(super) struct Search<'a> {
    model: Option<&'a mut Model>,
    shards: Vec<Shard>,
    coverage: f64,
}

impl<'a> Search<'a> {
    pub fn new(db: &Connection, path: &Path, model: Option<&'a mut Model>) -> Result<Self> {
        let Some(model) = model else {
            return Ok(Self::default());
        };
        let mut shards = Vec::new();
        let mut total = 0_u32;
        let mut count = 0_u32;
        let table = exists(db)?;
        let mut stmt = db.prepare(&format!(
            "SELECT e.native,count(*) FROM events e WHERE {USERS} GROUP BY e.native"
        ))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let native: String = row.get(0)?;
            total = total
                .checked_add(row.get(1)?)
                .ok_or_else(|| Failure::storage("Too many indexed turns"))?;
            if table && let Some(map) = snapshot(&file(path, &native))? {
                let entries = entries(db, &native, &model.fingerprint, &map)?;
                count = count
                    .checked_add(
                        u32::try_from(entries.len())
                            .map_err(|_| Failure::storage("Too many vectors"))?,
                    )
                    .ok_or_else(|| Failure::storage("Too many vectors"))?;
                shards.push(Shard { map, entries });
            }
        }
        Ok(Self {
            model: Some(model),
            shards,
            coverage: f64::from(count) / f64::from(total.max(1)),
        })
    }

    pub fn reason(&self) -> Option<&'static str> {
        if self.model.is_none() {
            Some("model_unavailable")
        } else if self.coverage < 1.0 {
            Some("partial_coverage")
        } else {
            None
        }
    }

    pub fn describe(&self, out: &mut Value) {
        out["coverage"]["vectors"] = json!(self.coverage);
        out["model_fingerprint"] = json!(self.model.as_ref().map(|m| &m.fingerprint));
    }

    pub fn describe_mode(&self, requested: Mode, out: &mut Value) -> Result<()> {
        // Explicit keyword searches never inspect the installation or shards.
        if requested == Mode::Keyword {
            return Ok(());
        }
        self.describe(out);
        let reason = self.reason();
        if requested == Mode::Semantic
            && let Some(code) = reason
        {
            return Err(Failure::query(format!(
                "{code}. Run models install and index --vectors before semantic search"
            )));
        }
        let mode = if reason.is_some() {
            Mode::Keyword
        } else {
            requested
        };
        out["mode"] = json!(mode);
        out["fallback"] = json!(reason);
        Ok(())
    }

    pub fn scores(&mut self, query: &str) -> Result<String> {
        let model = self
            .model
            .as_mut()
            .ok_or_else(|| Failure::query("Run models install"))?;
        let text = format!("query: {}", redact::Rules::new()?.clean(query));
        if !model.engine.fits(&text)? {
            return Err(Failure::query("Shorten the query to fit the E5 tokenizer"));
        }
        let vector = embedding::embed(model.engine.as_mut(), &[text])?
            .pop()
            .ok_or_else(|| Failure::storage("Missing query vector"))?;
        Ok(serde_json::to_string(&scan(&self.shards, &vector))?)
    }
}

// One score per user event, independent of how many passages it produced.
fn scan<'a>(shards: &'a [Shard], query: &[f32]) -> BTreeMap<&'a str, f32> {
    let mut scores = BTreeMap::new();
    for shard in shards {
        for entry in &shard.entries {
            let best = shard.map[entry.range.clone()]
                .as_chunks::<WIDTH>()
                .0
                .iter()
                .map(|v| {
                    v.as_chunks::<4>()
                        .0
                        .iter()
                        .zip(query)
                        .map(|(bytes, q)| f32::from_le_bytes(*bytes) * q)
                        .sum::<f32>()
                })
                .fold(f32::NEG_INFINITY, f32::max);
            scores.insert(entry.id.as_str(), best);
        }
    }
    scores
}
