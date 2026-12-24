//! Aggregate measurements only. Query text, judgments and hits stay local.
use super::{
    Cli, Command, Engine, Mode, attach,
    embedding::{self, Model},
    index, keyword, metadata, query,
    vectors::{self, Search},
};
use crate::{
    error::{Failure, Result},
    model::lower_hex,
    store,
};
use clap::{Args, Parser};
use rusqlite::{Connection, params_from_iter};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    fs::{self, OpenOptions},
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::Instant,
};

#[derive(Args, Serialize)]
pub(super) struct Bench {
    #[arg(long, required_unless_present = "source")]
    all: bool,
    /// FORMAT=PATH, repeatable.
    #[arg(long, required_unless_present = "all")]
    source: Vec<String>,
    /// Use the queries from an eval set instead of the built-in workload.
    #[arg(long)]
    queries: Option<PathBuf>,
    /// Number of complete passes over the workload.
    #[arg(long,default_value_t=4,value_parser=clap::value_parser!(u32).range(1..=1000))]
    repeat: u32,
}

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum Case {
    Session {
        query: String,
        session_ids: Vec<String>,
    },
    Event {
        query: String,
        event_ids: Vec<String>,
    },
}

impl Case {
    fn parts(&self) -> (&str, &[String], usize) {
        // Event and Session are the first two columns of the ranked selection.
        match self {
            Self::Session { query, session_ids } => (query, session_ids, 1),
            Self::Event { query, event_ids } => (query, event_ids, 0),
        }
    }
}

fn read_cases(path: &Path) -> Result<Vec<Case>> {
    let invalid = || Failure::query("Expected a nonempty query set with session_ids or event_ids");
    let bytes = fs::read(path)?;
    let cases: Vec<Case> = serde_json::from_slice(&bytes).map_err(|e| {
        let mut failure = invalid();
        failure.cause = Some(Box::new(e));
        failure
    })?;
    if cases.is_empty() {
        return Err(invalid());
    }
    for case in &cases {
        let (text, ids, _) = case.parts();
        if ids.is_empty()
            || ids.iter().any(|id| id.trim().is_empty())
            || ids.iter().collect::<BTreeSet<_>>().len() != ids.len()
        {
            return Err(invalid());
        }
        keyword::terms(text)?;
    }
    Ok(cases)
}

fn search(text: &str, mode: Mode) -> Result<Command> {
    // Use the CLI's actual search defaults, independent of the invoking Session.
    Cli::try_parse_from(["louiselm-recall", "search", "--include-self", "--", text])
        .map(|mut cli| {
            if let Command::Search { mode: m, .. } = &mut cli.command {
                *m = mode;
            }
            cli.command
        })
        .map_err(|_| Failure::query("Invalid search query"))
}

fn count(n: usize) -> Result<u32> {
    u32::try_from(n).map_err(|_| Failure::query("Measurement set too large"))
}

fn score(
    db: &Connection,
    usage: bool,
    case: &Case,
    k: u32,
    mode: Mode,
    engine: &mut Search,
) -> Result<(f64, f64)> {
    let (text, expected, column) = case.parts();
    let mut args = Vec::new();
    let sql = query::selection(db, &search(text, mode)?, usage, None, &mut args, engine)?;
    let mut stmt = db.prepare(&sql)?;
    let mut rows = stmt.query(params_from_iter(args))?;
    let mut found = BTreeSet::new();
    let mut reciprocal = 0.0;
    let mut rank = 0_u32;
    // MRR uses the first relevant hit even beyond k or the JSON page budget.
    while let Some(row) = rows.next()? {
        rank = rank
            .checked_add(1)
            .ok_or_else(|| Failure::storage("Rank overflow"))?;
        let id: String = row.get(column)?;
        if expected.contains(&id) {
            if reciprocal == 0.0 {
                reciprocal = 1.0 / f64::from(rank);
            }
            if rank <= k {
                found.insert(id);
            }
        }
        if rank >= k && reciprocal > 0.0 {
            break;
        }
    }
    Ok((
        f64::from(count(found.len())?) / f64::from(count(expected.len())?),
        reciprocal,
    ))
}

const MODES: [(&str, Mode); 3] = [
    ("keyword", Mode::Keyword),
    ("semantic", Mode::Semantic),
    ("hybrid", Mode::Hybrid),
];

pub(super) fn evaluate(
    db: &Connection,
    out: &mut Value,
    usage: bool,
    path: &Path,
    k: u32,
    db_path: &Path,
) -> Result<()> {
    let cases = read_cases(path)?;
    let mut model = embedding::load(db_path)?;
    let mut engine = Search::new(db, db_path, model.as_mut())?;
    describe(db, out, cases.len())?;
    engine.describe(out);
    out["k"] = json!(k);
    let n = f64::from(count(cases.len())?);
    for (name, mode) in MODES {
        if mode != Mode::Keyword
            && let Some(reason) = engine.reason()
        {
            out["scores"][name] = json!({"unavailable":reason});
            continue;
        }
        let mut recall = 0.0;
        let mut mrr = 0.0;
        for case in &cases {
            let (r, rr) = score(db, usage, case, k, mode, &mut engine)?;
            recall += r;
            mrr += rr;
        }
        out["scores"][name] = json!({"recall_at_k":recall/n,"mrr":mrr/n});
    }
    Ok(())
}

fn describe(db: &Connection, out: &mut Value, queries: usize) -> Result<()> {
    // Fingerprint the indexed content, not live files that may have grown or vanished.
    let mut stmt = db.prepare(
        "SELECT id,kind,body,own_output,EXISTS(SELECT 1 FROM mirrors WHERE proxy=events.id)
         FROM events ORDER BY id",
    )?;
    let mut rows = stmt.query([])?;
    let mut hash = Sha256::new();
    let mut events = 0_u64;
    while let Some(row) = rows.next()? {
        for column in 0..3 {
            let bytes = row
                .get_ref(column)?
                .as_bytes()
                .map_err(|_| Failure::storage("Invalid indexed event"))?;
            hash.update((bytes.len() as u64).to_le_bytes());
            hash.update(bytes);
        }
        hash.update([row.get::<_, u8>(3)?, row.get::<_, u8>(4)?]);
        events += 1;
    }
    out["corpus"] = json!({"events":events,"sha256":lower_hex(&hash.finalize())});
    out["queries"] = json!(queries);

    let cpu = fs::read_to_string("/proc/cpuinfo")?;
    let model = cpu.lines().find_map(|s| {
        s.strip_prefix("model name")
            .and_then(|v| v.split_once(':'))
            .map(|(_, v)| v.trim())
    });
    out["machine"] = json!({"os":std::env::consts::OS,"arch":std::env::consts::ARCH,
        "cpu":model,"cpus":std::thread::available_parallelism()?.get(),"sqlite":rusqlite::version()});
    Ok(())
}

fn peak_rss() -> Result<u64> {
    fs::read_to_string("/proc/self/status")?
        .lines()
        .find_map(|s| s.strip_prefix("VmHWM:"))
        .and_then(|s| s.trim().strip_suffix(" kB"))
        .and_then(|n| n.parse::<u64>().ok())
        .and_then(|n| n.checked_mul(1024))
        .ok_or_else(|| Failure::storage("Linux peak RSS unavailable"))
}

fn ms(start: Instant) -> f64 {
    start.elapsed().as_secs_f64() * 1000.0
}

fn latency(
    db: &Connection,
    workload: &[String],
    repeat: u32,
    usage: bool,
    mode: Mode,
    engine: &mut Search,
) -> Result<Value> {
    let mut times = Vec::new();
    for _ in 0..repeat {
        for text in workload {
            let cmd = search(text, mode)?;
            let start = Instant::now();
            let mut page = metadata(db, usage)?;
            query::run(db, &cmd, &mut page, usage, engine)?;
            times.push(ms(start));
        }
    }
    times.sort_by(f64::total_cmp);
    // Nearest ranks on a nonempty workload. Count p95 from the top to avoid overflow.
    let n = times.len();
    Ok(json!({"samples":n,"p50":times[n.div_ceil(2)-1],"p95":times[n-1-n/20]}))
}

fn import(
    db: &Connection,
    all: bool,
    sources: &[String],
    path: &Path,
    model: Option<&mut Model>,
) -> Result<()> {
    db.execute_batch("BEGIN IMMEDIATE")?;
    index::import(db, all, sources)?;
    vectors::refresh(db, path, model)?;
    if super::inverted::enabled(db)? {
        super::inverted::refresh(db)?;
    }
    db.execute_batch("COMMIT")?;
    Ok(())
}

fn freshness(
    db: &Connection,
    path: &Path,
    usage: bool,
    mut model: Option<&mut Model>,
) -> Result<(f64, f64)> {
    // Use a private synthetic proxy archive, never append to an input log.
    // The disposable bench DB retains the probe after the measured generation.
    let probe = path.with_extension("probe.jsonl");
    let source = [format!(
        "acp={}",
        probe
            .to_str()
            .ok_or_else(|| Failure::query("Use a UTF-8 bench path"))?
    )];
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&probe)?;
    let result = (|| {
        let session = format!("recall-bench-{}", std::process::id());
        let marker = format!("recallprobe{}", std::process::id());
        writeln!(
            file,
            "{}",
            json!({"kind":"frame","session_id":session,"direction":"agent_to_client",
            "payload":{"jsonrpc":"2.0","id":2,"result":{"sessionId":session}}})
        )?;
        import(db, false, &source, path, model.as_deref_mut())?;
        let primed: bool = db.query_row(
            "SELECT EXISTS(SELECT 1 FROM sources WHERE path=? AND newest=1)
             AND NOT EXISTS(SELECT 1 FROM events WHERE native=?)",
            rusqlite::params![probe.canonicalize()?.to_str(), session],
            |row| row.get(0),
        )?;
        if !primed {
            return Err(Failure::storage(
                "Cannot establish a fresh benchmark Session",
            ));
        }
        let line = json!({"kind":"frame","session_id":session,"direction":"client_to_agent",
            "payload":{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{
                "sessionId":session,"prompt":[{"type":"text","text":marker}]}}});
        let start = Instant::now();
        writeln!(file, "{line}")?;
        import(db, false, &source, path, model.as_deref_mut())?;
        let refresh_ms = ms(start);
        let mut page = metadata(db, usage)?;
        query::run(
            db,
            &search(&marker, Mode::Keyword)?,
            &mut page,
            usage,
            &mut Search::default(),
        )?;
        if page["rows"][0]["event_id"] != format!("acp:{session}:1") {
            return Err(Failure::storage(
                "Appended benchmark event was not searchable",
            ));
        }
        Ok((refresh_ms, ms(start) - refresh_ms))
    })();
    drop(file);
    fs::remove_file(probe)?;
    result
}

pub(super) fn bench(
    options: &Bench,
    path: &Path,
    usage_path: &Path,
    keyword_engine: Engine,
) -> Result<(Value, u8)> {
    if path.try_exists()? || std::path::absolute(path)? == std::path::absolute(usage_path)? {
        return Err(Failure::query("Use a new private --db path for bench"));
    }
    let workload: Vec<String> = if let Some(path) = &options.queries {
        read_cases(path)?
            .iter()
            .map(|case| case.parts().0.to_owned())
            .collect()
    } else {
        [
            "acp-proxy",
            "session/update",
            "neovim",
            "redaction",
            "louiselm-recall",
        ]
        .map(str::to_owned)
        .into()
    };
    let start = Instant::now();
    let db = store::create_index(path, keyword_engine.schema())?;
    let usage = attach(&db, usage_path)?;
    let mut model = embedding::load(path)?;
    import(&db, options.all, &options.source, path, model.as_mut())?;
    let full_index_ms = ms(start);
    db.execute_batch("BEGIN")?;
    let mut out = metadata(&db, usage)?;
    out["workload"] = json!({"repeat":options.repeat,
        "source":if options.queries.is_some() {"query_set"} else {"builtin"}});
    out["full_index_ms"] = json!(full_index_ms);
    let extra = if keyword_engine == Engine::Tantivy {
        super::inverted::size(&db)?
    } else {
        0
    };
    out["index_bytes"] = json!(fs::metadata(path)?.len() + extra);
    let mut engine = Search::new(&db, path, model.as_mut())?;
    engine.describe(&mut out);
    for (name, mode) in MODES {
        out["search_ms"][name] = if mode != Mode::Keyword
            && let Some(reason) = engine.reason()
        {
            json!({"unavailable":reason})
        } else {
            latency(&db, &workload, options.repeat, usage, mode, &mut engine)?
        };
    }
    drop(engine);
    describe(&db, &mut out, workload.len())?;
    db.execute_batch("COMMIT")?;
    let (refresh, search) = freshness(&db, path, usage, model.as_mut())?;
    out["new_line_refresh_ms"] = json!(refresh);
    out["new_line_search_ms"] = json!(search);
    out["new_line_ms"] = json!(refresh + search);
    out["peak_rss_bytes"] = json!(peak_rss()?);
    let code = if out["coverage"]["state"] == "indexed" {
        0
    } else {
        4
    };
    Ok((out, code))
}
