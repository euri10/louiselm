//! Private Recall commands. Bench creates a separate disposable index.
mod embedding;
mod forget;
mod identity;
mod index;
mod inverted;
mod keyword;
mod log;
mod measure;
mod native;
mod proxy;
mod query;
mod redact;
mod vectors;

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
    "index", "forget", "sources", "search", "show", "schema", "bench", "eval", "models",
];
const SCHEMA: &str = include_str!("schema.sql");
#[derive(Clone, Copy, PartialEq, Eq, clap::ValueEnum, Serialize)]
#[serde(rename_all = "lowercase")]
enum Engine {
    Fts5,
    Tantivy,
}

impl Engine {
    fn schema(self) -> &'static str {
        match self {
            Self::Fts5 => SCHEMA,
            Self::Tantivy => concat!(include_str!("schema.sql"), include_str!("tantivy.sql")),
        }
    }

    fn open(self, path: &Path, write: bool) -> Result<Connection> {
        if !write && !path.try_exists()? {
            let db = Connection::open_in_memory()?;
            db.execute_batch(self.schema())?;
            Ok(db)
        } else {
            store::open_index(path, write, self.schema(), 3, self.application())
        }
    }

    fn application(self) -> i64 {
        match self {
            Self::Fts5 => 1_280_136_530,
            Self::Tantivy => 1_280_136_531,
        }
    }
}

const SEARCH: &[&str] = &[
    "event_id",
    "session_id",
    "canonical_session_id",
    "kind",
    "snippet",
    "agent",
    "project",
    "time_ms",
    "citation",
    "score",
    "explain",
    "matched_queries",
    "family",
];
const SHOW: &[&str] = &["event_id", "session_id", "kind", "text", "citation"];
const SOURCES: &[&str] = &["id", "format", "path", "state", "newest", "diagnostics"];

#[derive(Parser)]
#[command(version, about = "Search a private local transcript index")]
pub(crate) struct Cli {
    /// Keyword engine. Use a separate database for each engine.
    #[arg(long, global = true, value_enum, default_value = "fts5")]
    engine: Engine,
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
enum Models {
    /// Download multilingual-e5-small, or import it entirely offline.
    Install {
        #[arg(long)]
        from: Option<PathBuf>,
    },
    /// Check the local model without network access.
    Status,
}

#[derive(Clone, Copy, PartialEq, Eq, clap::ValueEnum, Serialize)]
#[serde(rename_all = "lowercase")]
enum Mode {
    Keyword,
    Semantic,
    Hybrid,
}

const SEMANTIC_WEIGHT: f64 = 0.15;

fn weight(value: &str) -> std::result::Result<f64, String> {
    value
        .parse()
        .ok()
        .filter(|x| (0.0..=1.0).contains(x))
        .ok_or_else(|| "Use a semantic weight between 0 and 1".into())
}

#[derive(Subcommand, Serialize)]
enum Command {
    /// Manage the model belonging to this --db.
    Models {
        #[command(subcommand)]
        action: Models,
    },
    /// Inspect source freshness and gaps.
    Sources(Page),
    /// Import local transcripts explicitly.
    Index {
        #[arg(long, required_unless_present_any = ["source","rebuild","vectors"])]
        all: bool,
        /// FORMAT=PATH, repeatable.
        #[arg(long, required_unless_present_any = ["all","rebuild","vectors"])]
        source: Vec<String>,
        /// Only catch up vectors from existing redacted turns.
        #[arg(long,conflicts_with_all=["rebuild","all","source"])]
        vectors: bool,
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
    /// Search by keywords, meaning, or both.
    Search {
        query: String,
        /// Up to four more queries to merge by Session.
        #[arg(value_name = "QUERY")]
        #[serde(skip_serializing_if = "Vec::is_empty")]
        additional: Vec<String>,
        #[arg(long, value_enum, default_value = "hybrid")]
        mode: Mode,
        /// Semantic share of hybrid reciprocal rank fusion.
        #[arg(long,default_value_t=SEMANTIC_WEIGHT,value_parser=weight)]
        weight: f64,
        #[command(flatten)]
        filters: Box<Filters>,
        #[arg(long)]
        explain: bool,
        #[command(flatten)]
        page: Page,
    },
    /// Read EVENT [--around K] or session ID [--tail N].
    Show {
        event: String,
        id: Option<String>,
        #[arg(long, default_value_t = 0)]
        around: u32,
        /// Select the last N Session events in original order before paging.
        #[arg(long, requires = "id", conflicts_with = "around", value_parser=clap::value_parser!(u32).range(1..))]
        tail: Option<u32>,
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
    /// List matching Sessions under this family root, including indirect descendants.
    #[arg(long, value_name = "ROOT")]
    family: Option<String>,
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
        "schema_version":1,"generation":generation,"newest":newest,"mode":"keyword","engine":if inverted::enabled(db)? { Engine::Tantivy } else { Engine::Fts5 },
        "coverage":{
            "state":state,"sources":total,"mirrors":mirrors,"gaps":partial,"retained":retained,
            "usage":if attached{"attached"}else{"missing"},"usage_generation":usage
        }
    }))
}

pub(super) fn execute(cli: Cli) -> Result<(Value, u8)> {
    // Resolve bare names before checking the parent of the index or its sidecars.
    let db_path = cli.db.map(std::path::absolute).transpose()?;
    let usage_path = cli.usage_db.map_or_else(
        || sources::state_root().map(|p| p.join("index.sqlite3")),
        Ok,
    )?;
    let usage_path = std::path::absolute(usage_path)?;
    if let Command::Bench(options) = &cli.command {
        let path = db_path
            .as_deref()
            .ok_or_else(|| Failure::query("bench requires a new private --db path"))?;
        return measure::bench(options, path, &usage_path, cli.engine);
    }
    let path = db_path.map_or_else(
        || sources::state_root().map(|p| p.with_file_name("recall").join("index.sqlite3")),
        Ok,
    )?;
    if std::path::absolute(&path)? == usage_path {
        return Err(Failure::storage("Choose a separate Recall database"));
    }
    let write = matches!(
        cli.command,
        Command::Index { dry_run: false, .. } | Command::Forget { dry_run: false, .. }
    );
    let db = cli.engine.open(&path, write)?;
    let usage = attach(&db, &usage_path)?;
    db.execute_batch(if write {
        "PRAGMA secure_delete=ON; BEGIN IMMEDIATE"
    } else {
        "BEGIN"
    })?;
    let before = store::generation(&db)?;
    let report = maintenance(&db, &path, &cli.command)?;
    let mut output = metadata(&db, usage)?;
    match &cli.command {
        Command::Models { action } => {
            let model = match action {
                Models::Install { from } => Some(embedding::install(&path, from.as_deref())?),
                Models::Status => embedding::load(&path)?,
            };
            output["installed"] = json!(model.is_some());
            output["model"] = json!("intfloat/multilingual-e5-small");
            output["model_fingerprint"] = json!(model.map(|m| m.fingerprint));
        }
        Command::Schema { command } => schema(command.as_deref(), &mut output)?,
        Command::Index {
            dry_run: false,
            vectors,
            ..
        } => {
            let mut model = embedding::load(&path)?;
            if *vectors && model.is_none() {
                return Err(Failure::query("Run models install before index --vectors"));
            }
            if model.is_some() || before != store::generation(&db)? {
                output["embedded"] = json!(vectors::refresh(&db, &path, model.as_mut())?);
            }
            output["model_fingerprint"] = json!(model.map(|m| m.fingerprint));
        }
        Command::Index { .. } | Command::Forget { .. } => (),
        Command::Eval { queries, k } => {
            measure::evaluate(&db, &mut output, usage, queries, *k, &path)?;
        }
        Command::Search {
            mode: Mode::Semantic | Mode::Hybrid,
            ..
        } => {
            let mut model = embedding::load(&path)?;
            let mut search = vectors::Search::new(&db, &path, model.as_mut())?;
            query::run(&db, &cli.command, &mut output, usage, &mut search)?;
        }
        _ => query::run(
            &db,
            &cli.command,
            &mut output,
            usage,
            &mut vectors::Search::default(),
        )?,
    }
    if let Some((key, value)) = report {
        output[key] = value;
    }
    if write && cli.engine == Engine::Tantivy {
        inverted::refresh(&db)?;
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
            ..
        } => Some(("changes", index::refresh(db, *all, source, true, *dry_run)?)),
        Command::Index { vectors: true, .. } if !index::outdated(db)? => None,
        Command::Index {
            all,
            source,
            vectors: false,
            ..
        } => Some(("changes", index::import(db, *all, source)?)),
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

fn schema(command: Option<&str>, output: &mut Value) -> Result<()> {
    if command.is_some_and(|s| !COMMANDS.contains(&s)) {
        return Err(Failure::query("Unknown schema command"));
    }
    output["fields"] = json!({"search":SEARCH,"show":SHOW,"sources":SOURCES});
    output["contract"] = json!({
        "search":{"min_queries":1,"max_queries":5,"syntax":"search QUERY [QUERY ...]",
                  "merge":"Per distinct query, take the first 200 Sessions and sum 1/(60+rank). Break ties by first encounter and rotate roots before paging.",
                  "representative":"Best individual rank, then input order. Score and explanation refer to that hit.",
                  "matched_queries":"Multiple queries only. One-based input positions matching this Session in the first 200 results per query.",
                  "canonical_session_id":"When usage groups a proxy hit under a different ID, try --session with this ID to search the native copy. Use session_id for the displayed source.",
                  "family":"later_round_hits counts Sessions in later rounds. input_truncated means a query's 200-Session limit cut this family short. Repeat with --family ROOT to filter before that limit."},
        "event_id":"Session plus logical ordinal",
        "show":"show EVENT [--around K] or show session ID [--tail N] in event order",
        "citation":"source path and 1-based line or ordered SQLite part",
        "newest":"last complete record by source id, compacted in sources order or paged via sources",
        "max_tokens":"text bytes (conservative), paged with next_cursor",
        "limit":1000,"max_bytes":32768,
        "score":"keyword coverage + BM25, semantic cosine, hybrid weighted RRF K=60",
        "ranking":"Best event per Session, then up to two per root per round in rank order.",
        "explain_variety":["best_per_session","root_rotation"],
        "engines":["fts5","tantivy"],"modes":["keyword","semantic","hybrid"],"semantic_weight":SEMANTIC_WEIGHT,
        "fallback":["model_unavailable","partial_coverage"],
        "commands":COMMANDS,
        "queries":"JSON array of {query, session_ids} or {query, event_ids} with nonempty ID arrays",
        "formats":["acp","claude","codex","copilot","gemini","opencode"],
        "exit":{"0":"success","2":"invalid_query","3":"storage_error","4":"partial index"}
    });
    Ok(())
}
