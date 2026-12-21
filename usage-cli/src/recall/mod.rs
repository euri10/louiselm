//! Private Recall commands. Bench creates a separate disposable index.
mod forget;
mod identity;
mod index;
mod keyword;
mod log;
mod measure;
mod native;
mod proxy;
mod query;
mod redact;

use crate::{
    error::{Failure, Result},
    sources, store,
};
use clap::{Args, Parser, Subcommand};
use rusqlite::Connection;
use serde::Serialize;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

const COMMANDS: &[&str] = &[
    "index", "forget", "sources", "search", "show", "schema", "bench", "eval",
];
const SCHEMA: &str = include_str!("schema.sql");
const SEARCH: &[&str] = &[
    "event_id",
    "session_id",
    "kind",
    "snippet",
    "agent",
    "project",
    "time_ms",
    "citation",
    "score",
    "explain",
];
const SHOW: &[&str] = &["event_id", "session_id", "kind", "text", "citation"];
const SOURCES: &[&str] = &["id", "format", "path", "state", "newest", "diagnostics"];

#[derive(Parser)]
#[command(version, about = "Search a private local transcript index")]
pub(crate) struct Cli {
    /// Private Recall file.
    #[arg(long, global = true)]
    db: Option<PathBuf>,
    /// Optional read-only usage index for historical filters.
    #[arg(long, global = true)]
    usage_db: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}
#[derive(Subcommand, Serialize)]
enum Command {
    /// Inspect source freshness and gaps.
    Sources(Page),
    /// Import local transcripts explicitly.
    Index {
        #[arg(long, required_unless_present_any = ["source","rebuild"])]
        all: bool,
        /// FORMAT=PATH, repeatable.
        #[arg(long, required_unless_present_any = ["all","rebuild"])]
        source: Vec<String>,
        /// Reprocess selected sources, or all known paths when none are specified.
        #[arg(long)]
        rebuild: bool,
        /// Preview the rebuild without writing a store.
        #[arg(long, requires = "rebuild")]
        dry_run: bool,
    },
    /// Remove a Session and exclude it from later imports.
    Forget {
        #[arg(long)]
        session: String,
        #[arg(long)]
        dry_run: bool,
        /// Permit reimport on the next index.
        #[arg(long)]
        allow: bool,
    },
    /// Time a fresh index, searches and a synthetic append in a new --db.
    Bench(measure::Bench),
    /// Score ranked results against a JSON query set without refreshing the index.
    Eval {
        #[arg(long)]
        queries: PathBuf,
        #[arg(long, default_value_t=10, value_parser=clap::value_parser!(u32).range(1..=1000))]
        k: u32,
    },
    /// Rank keyword and code substring matches.
    Search {
        query: String,
        #[command(flatten)]
        filters: Box<Filters>,
        #[arg(long)]
        explain: bool,
        #[command(flatten)]
        page: Page,
    },
    /// Read EVENT or session ID.
    Show {
        event: String,
        id: Option<String>,
        #[arg(long, default_value_t = 0)]
        around: u32,
        #[command(flatten)]
        page: Page,
    },
    /// List fields and paging conventions.
    Schema { command: Option<String> },
}
#[derive(Args, Serialize)]
struct Page {
    #[arg(long,default_value_t=20,value_parser=clap::value_parser!(u32).range(1..=1000))]
    limit: u32,
    /// Conservative text budget, one UTF-8 byte per token.
    #[arg(long,default_value_t=32768,value_parser=clap::value_parser!(u32).range(1..))]
    max_tokens: u32,
    #[arg(long, value_delimiter = ',')]
    fields: Vec<String>,
    #[arg(long)]
    #[serde(skip)]
    cursor: Option<String>,
}
#[derive(Args, Serialize)]
struct Filters {
    #[arg(long)]
    project: Option<String>,
    #[arg(long)]
    session: Option<String>,
    #[arg(long)]
    agent: Option<String>,
    #[arg(long)]
    provider: Option<String>,
    #[arg(long)]
    model: Option<String>,
    /// `KEY=JSON_VALUE`, repeatable.
    #[arg(long)]
    option: Vec<String>,
    #[arg(long)]
    parent_session: Option<String>,
    #[arg(long,value_parser=["root","child","all"],default_value="all")]
    children: String,
    /// Inclusive RFC3339 timestamp.
    #[arg(long)]
    since: Option<String>,
    /// Exclusive RFC3339 timestamp.
    #[arg(long)]
    until: Option<String>,
    #[arg(long)]
    include_self: bool,
    #[arg(long)]
    include_recall: bool,
}

fn attach(db: &Connection, path: &Path) -> Result<bool> {
    if !path.try_exists()? {
        return Ok(false);
    }
    store::check_private(path, false)?;
    store::check_private(
        path.parent()
            .ok_or_else(|| Failure::query("Invalid usage path"))?,
        true,
    )?;
    let path = path.canonicalize()?;
    let path = path
        .to_str()
        .ok_or_else(|| Failure::query("Use a UTF-8 usage path"))?
        .replace('%', "%25")
        .replace('?', "%3f")
        .replace('#', "%23");
    db.execute(
        "ATTACH DATABASE ? AS usage",
        [format!("file:{path}?mode=ro")],
    )?;
    if !db.is_readonly("usage")?
        || db.query_row("PRAGMA usage.application_id", [], |r| r.get::<_, i64>(0))? != 1_280_136_533
        || db.query_row("PRAGMA usage.user_version", [], |r| r.get::<_, i64>(0))? != 3
    {
        return Err(Failure::storage(
            "Expected a read-only usage index at --usage-db",
        ));
    }
    Ok(true)
}

fn metadata(db: &Connection, attached: bool) -> Result<Value> {
    let generation = store::generation(db)?;
    let usage: Option<i64> = if attached {
        Some(db.query_row(
            "SELECT value FROM usage.meta WHERE key='generation'",
            [],
            |r| r.get(0),
        )?)
    } else {
        None
    };
    let (total, partial, newest): (i64, i64, String) = db.query_row(
        "SELECT count(*), count(*) FILTER(WHERE state NOT IN ('indexed','retained')),
                json_group_object(id,newest) FROM sources",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    let mirrors: i64 = db.query_row("SELECT count(*) FROM mirrors", [], |row| row.get(0))?;
    let retained: i64 = db.query_row(
        "SELECT count(*) FROM sources WHERE state='retained'",
        [],
        |r| r.get(0),
    )?;
    let state = if total == 0 {
        "not_indexed"
    } else if partial > 0 {
        "partial"
    } else {
        "indexed"
    };
    // When hashes alone exhaust the budget, use the same order as sources.
    let newest: Value = if newest.len() <= 24576 {
        serde_json::from_str(&newest)?
    } else {
        let lines: String = db.query_row(
            "SELECT json_group_array(newest) FROM (SELECT newest FROM sources ORDER BY id)",
            [],
            |row| row.get(0),
        )?;
        if lines.len() <= 24576 {
            json!({"in_sources_order":serde_json::from_str::<Value>(&lines)?})
        } else {
            json!({"pages":"sources","generation":generation})
        }
    };
    Ok(json!({
        "schema_version":1,"generation":generation,"newest":newest,"mode":"keyword",
        "coverage":{
            "state":state,"sources":total,"mirrors":mirrors,"gaps":partial,"retained":retained,
            "usage":if attached{"attached"}else{"missing"},"usage_generation":usage
        }
    }))
}

pub(super) fn execute(cli: Cli) -> Result<(Value, u8)> {
    let usage_path = cli.usage_db.map_or_else(
        || sources::state_root().map(|p| p.join("index.sqlite3")),
        Ok,
    )?;
    if let Command::Bench(options) = &cli.command {
        let path = cli
            .db
            .as_deref()
            .ok_or_else(|| Failure::query("bench requires a new private --db path"))?;
        return measure::bench(options, path, &usage_path);
    }
    let path = cli.db.map_or_else(
        || sources::state_root().map(|p| p.with_file_name("recall").join("index.sqlite3")),
        Ok,
    )?;
    if std::path::absolute(&path)? == std::path::absolute(&usage_path)? {
        return Err(Failure::storage("Choose a separate Recall database"));
    }
    let write = matches!(
        cli.command,
        Command::Index { dry_run: false, .. } | Command::Forget { dry_run: false, .. }
    );
    let db = if !write && !path.try_exists()? {
        let db = Connection::open_in_memory()?;
        db.execute_batch(SCHEMA)?;
        db
    } else {
        store::open_index(&path, write, SCHEMA, 2, 1_280_136_530)?
    };
    let usage = attach(&db, &usage_path)?;
    db.execute_batch(if write {
        "PRAGMA secure_delete=ON; BEGIN IMMEDIATE"
    } else {
        "BEGIN"
    })?;
    let report = maintenance(&db, &path, &cli.command)?;
    let mut output = metadata(&db, usage)?;
    match &cli.command {
        Command::Schema { command } => {
            if command.as_deref().is_some_and(|s| !COMMANDS.contains(&s)) {
                return Err(Failure::query("Unknown schema command"));
            }
            output["fields"] = json!({"search":SEARCH,"show":SHOW,"sources":SOURCES});
            output["contract"] = json!({
                "event_id":"Session plus logical ordinal",
                "citation":"source path and 1-based line or ordered SQLite part",
                "newest":"last complete record by source id, compacted in sources order or paged via sources",
                "max_tokens":"text bytes (conservative), paged with next_cursor",
                "limit":1000,"max_bytes":32768,
                "score":"distinct word coverage plus weighted BM25 normalized below 1",
                "commands":COMMANDS,
                "queries":"JSON array of {query, session_ids} or {query, event_ids} with nonempty ID arrays",
                "formats":["acp","claude","codex","copilot","gemini","opencode"],
                "exit":{"0":"success","2":"invalid_query","3":"storage_error","4":"partial index"}
            });
        }
        Command::Index { .. } | Command::Forget { .. } => (),
        Command::Eval { queries, k } => measure::evaluate(&db, &mut output, queries, *k)?,
        _ => query::run(&db, &cli.command, &mut output, usage)?,
    }
    if let Some((key, value)) = report {
        output[key] = value;
    }
    db.execute_batch("COMMIT")?;
    let exit = if matches!(cli.command, Command::Index { dry_run: false, .. })
        && output["coverage"]["state"] != "indexed"
    {
        4
    } else {
        0
    };
    Ok((output, exit))
}

fn maintenance(
    db: &Connection,
    path: &Path,
    command: &Command,
) -> Result<Option<(&'static str, Value)>> {
    Ok(match command {
        Command::Index {
            all,
            source,
            rebuild: true,
            dry_run,
        } => Some(("changes", index::refresh(db, *all, source, true, *dry_run)?)),
        Command::Index { all, source, .. } => Some(("changes", index::import(db, *all, source)?)),
        Command::Forget {
            session,
            allow,
            dry_run,
        } => Some(("forget", forget::run(db, path, session, *allow, *dry_run)?)),
        _ if index::outdated(db)? => {
            return Err(Failure::storage(
                "Redaction rules changed. Run index --rebuild",
            ));
        }
        _ => None,
    })
}
