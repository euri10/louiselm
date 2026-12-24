//! Keyword engine boundary. Return ranked candidates keyed by event rowid.
//! Each word contributes once, even when both tokenizers match it.
use crate::error::{Failure, Result};
use rusqlite::{Connection, types::Value};
use std::collections::BTreeSet;

// FTS column order in schema.sql. See the private-query comparison in the ledger.
const MESSAGE: f64 = 1.0;
const PLAN: f64 = 0.9;
const CALL: f64 = 0.6;
const OUTPUT: f64 = 0.4;

pub(super) fn weight(kind: &str) -> f64 {
    match kind {
        "plan" => PLAN,
        "tool_call" => CALL,
        "tool_output" => OUTPUT,
        _ => MESSAGE,
    }
}

fn phrase(word: &str) -> String {
    format!("\"{}\"", word.replace('"', "\"\""))
}

// FTS5 counts overlapping trigrams, so even a 64-token fragment spans
// only 66 characters. Locate that exact fragment in the redacted body.
fn context(body: &str, fragment: &str) -> Result<String> {
    let at = body
        .find(fragment)
        .ok_or_else(|| Failure::storage("Missing trigram fragment"))?;
    Ok(window(body, at))
}

fn window(body: &str, at: usize) -> String {
    const WINDOW: usize = 160;
    // Shift the window back when the match is near the end of the event.
    let following = body[at..].chars().take(WINDOW - 48).count();
    let start = body[..at]
        .char_indices()
        .rev()
        .nth(WINDOW - following - 1)
        .map_or(0, |(i, _)| i);
    let mut text: String = body[start..].chars().take(WINDOW).collect();
    if start + text.len() < body.len() {
        text.push('…');
    }
    if start > 0 {
        text.insert(0, '…');
    }
    text
}

// Only the page needs text. Replay the winning MATCH by rowid, keeping the
// same lexical minimum across terms as the original FTS aggregation.
pub(super) fn snippet(db: &Connection, event: i64, matches: &[(String, String)]) -> Result<String> {
    if let Some((word, tokenizer)) = matches.first()
        && tokenizer.starts_with("tantivy_")
    {
        let body: String = db.query_row("SELECT body FROM events WHERE rowid=?", [event], |r| {
            r.get(0)
        })?;
        let start = super::inverted::offset(&body, word, tokenizer)?;
        return Ok(window(&body, start));
    }
    let mut best = None;
    for (word, tokenizer) in matches {
        let sql = match tokenizer.as_str() {
            "words" => {
                "SELECT snippet(words,-1,'','','…',24) FROM words WHERE rowid=?1 AND words MATCH ?2"
            }
            "grams" => {
                "SELECT snippet(grams,-1,'','','',64),coalesce(message,summary,invocation,output)
                 FROM grams WHERE rowid=?1 AND grams MATCH ?2"
            }
            _ => return Err(Failure::storage("Invalid keyword tokenizer")),
        };
        let mut stmt = db.prepare_cached(sql)?;
        let mut rows = stmt.query(rusqlite::params![event, phrase(word)])?;
        let row = rows
            .next()?
            .ok_or_else(|| Failure::storage("Missing keyword hit"))?;
        let text = if tokenizer == "grams" {
            context(&row.get::<_, String>(1)?, &row.get::<_, String>(0)?)?
        } else {
            row.get(0)?
        };
        if best.as_ref().is_none_or(|current| &text < current) {
            best = Some(text);
        }
    }
    match best {
        Some(text) => Ok(text),
        // Semantic-only hit.
        None => Ok(db.query_row(
            "SELECT substr(body,1,240) FROM events WHERE rowid=?",
            [event],
            |r| r.get(0),
        )?),
    }
}

pub(super) fn terms(query: &str) -> Result<Vec<&str>> {
    let mut seen = BTreeSet::new();
    let mut words = Vec::new();
    for word in query.split_whitespace() {
        if !seen.insert(word.to_lowercase()) {
            continue;
        }
        if seen.len() > 32 || word.len() > 256 || word.contains('\0') {
            return Err(Failure::query("Use up to 32 words of 256 bytes each"));
        }
        words.push(word);
    }
    if words.is_empty() {
        return Err(Failure::query("Provide a nonempty search query"));
    }
    Ok(words)
}

fn fts(words: &[&str], args: &mut Vec<Value>) -> String {
    let mut legs = Vec::new();
    for &word in words {
        args.push(word.to_owned().into());
        let label = args.len();
        args.push(phrase(word).into());
        let term = args.len();
        for table in ["words", "grams"] {
            if table == "grams" && word.chars().count() < 3 {
                continue;
            }
            legs.push(format!(
                "SELECT rowid AS event,{label} AS position,?{label} AS term,
 -bm25({table},{MESSAGE},{PLAN},{CALL},{OUTPUT}) AS relevance,
 '{table}' AS tokenizer
 FROM {table} WHERE {table} MATCH ?{term}"
            ));
        }
    }
    legs.join(" UNION ALL ")
}

pub(super) fn ranked(db: &Connection, query: &str, args: &mut Vec<Value>) -> Result<String> {
    let words = terms(query)?;
    let legs = if super::inverted::enabled(db)? {
        super::inverted::candidates(db, &words, args)?
    } else {
        fts(&words, args)
    };
    // Saturate the weighted BM25 tie-breaker below one whole word.
    Ok(format!(
        "WITH candidates AS MATERIALIZED ({legs}),
 matches AS (SELECT event,term,max(relevance) AS best,tokenizer
 FROM candidates GROUP BY event,term ORDER BY event,position),
 ranked AS (SELECT event,count(*)+sum(best)/(1+sum(best)) AS score,
 json_group_array(json_array(term,tokenizer)) AS matched FROM matches GROUP BY event)"
    ))
}
