//! Keyword engine boundary. Return ranked candidates keyed by event rowid.
//! Each word contributes once, even when both tokenizers match it.
use crate::error::{Failure, Result};
use rusqlite::types::Value;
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

pub(super) fn ranked(query: &str, args: &mut Vec<Value>) -> Result<String> {
    let mut seen = BTreeSet::new();
    let mut legs = Vec::new();
    for word in query.split_whitespace() {
        if !seen.insert(word.to_lowercase()) {
            continue;
        }
        if seen.len() > 32 || word.len() > 256 || word.contains('\0') {
            return Err(Failure::query("Use up to 32 words of 256 bytes each"));
        }
        args.push(word.to_owned().into());
        let label = args.len();
        args.push(format!("\"{}\"", word.replace('"', "\"\"")).into());
        let term = args.len();
        for table in ["words", "grams"] {
            if table == "grams" && word.chars().count() < 3 {
                continue;
            }
            legs.push(format!(
                "SELECT rowid AS event,{label} AS position,?{label} AS term,
 -bm25({table},{MESSAGE},{PLAN},{CALL},{OUTPUT}) AS relevance,
 snippet({table},-1,'','','…',24) AS excerpt
 FROM {table} WHERE {table} MATCH ?{term}"
            ));
        }
    }
    if legs.is_empty() {
        return Err(Failure::query("Provide a nonempty search query"));
    }
    // Saturate the weighted BM25 tie-breaker below one whole word.
    Ok(format!(
        "WITH candidates AS MATERIALIZED ({}),
 matches AS (SELECT event,term,max(relevance) AS best,excerpt
 FROM candidates GROUP BY event,term ORDER BY event,position),
 ranked AS (SELECT event,count(*)+sum(best)/(1+sum(best)) AS score,
 json_group_array(term) AS matched,min(excerpt) AS snippet FROM matches GROUP BY event)",
        legs.join(" UNION ALL ")
    ))
}
