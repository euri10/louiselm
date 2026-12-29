//! E5 is always constructed from local bytes. Only install can contact the Hub.
use crate::{
    error::{Failure, Result},
    model::{digest, lower_hex},
    store,
};
use fastembed::{
    InitOptionsUserDefined, Pooling, TextEmbedding, TokenizerFiles, UserDefinedEmbeddingModel,
};
use sha2::{Digest, Sha256};
use std::{
    fs::{DirBuilder, File},
    io::{Read, Write},
    os::unix::fs::DirBuilderExt,
    path::Path,
};
use tempfile::NamedTempFile;

const REVISION: &str = "614241f622f53c4eeff9890bdc4f31cfecc418b3";
const FILES: [&str; 5] = [
    "config.json",
    "special_tokens_map.json",
    "tokenizer_config.json",
    "tokenizer.json",
    "onnx/model.onnx",
];
const MAX_TOKENS: usize = 512;
const WINDOW: usize = 1200;
const OVERLAP: usize = 200;
pub(super) const DIM: usize = 384;

pub(super) trait Embedder {
    fn fits(&self, text: &str) -> Result<bool>;
    fn embed(&mut self, texts: &[String]) -> Result<Vec<Vec<f32>>>;
}

pub(super) struct Model {
    pub fingerprint: String,
    pub engine: Box<dyn Embedder>,
}

fn invalid(error: impl Into<Box<dyn std::error::Error + Send + Sync>>) -> Failure {
    let mut failure = Failure::storage(
        "Cannot load multilingual-e5-small. Retry models install with a valid model directory",
    );
    failure.cause = Some(error.into());
    failure
}

impl Embedder for TextEmbedding {
    fn fits(&self, text: &str) -> Result<bool> {
        let options = tokenizers::EncodeOptions::default()
            .without_truncation()
            .without_padding();
        let enc = self
            .tokenizer
            .encode(text, &options)
            .wait()
            .map_err(invalid)?;
        Ok(enc.first().is_some_and(|x| x.ids().len() <= MAX_TOKENS))
    }
    fn embed(&mut self, texts: &[String]) -> Result<Vec<Vec<f32>>> {
        TextEmbedding::embed(self, texts, Some(8)).map_err(invalid)
    }
}

fn download(name: &str, limit: u64) -> Result<Vec<u8>> {
    let url =
        format!("https://huggingface.co/intfloat/multilingual-e5-small/resolve/{REVISION}/{name}");
    let bytes = ureq::get(&url)
        .call()
        .and_then(|mut response| response.body_mut().with_config().limit(limit).read_to_vec())
        .map_err(|err| {
            let mut failure = Failure::storage(format!(
                "Cannot download {name}. Retry models install or use --from DIR"
            ));
            failure.cause = Some(Box::new(err));
            failure
        })?;
    if name == "onnx/model.onnx"
        && digest(&bytes) != "ca456c06b3a9505ddfd9131408916dd79290368331e7d76bb621f1cba6bc8665"
    {
        return Err(Failure::storage("Unexpected E5 download digest"));
    }
    Ok(bytes)
}

// Publish all five files as one private, atomic snapshot. Lengths also
// delimit their contributions to the cache fingerprint.
pub(super) fn install(db: &Path, from: Option<&Path>) -> Result<Model> {
    let path = db.with_added_extension("e5");
    let parent = path
        .parent()
        .ok_or_else(|| Failure::query("Specify a private --db directory"))?;
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(parent)?;
    store::check_private(parent, true)?;
    if path.try_exists()? {
        store::check_private(&path, false)?;
    }
    let mut file = NamedTempFile::new_in(parent)?;
    for name in FILES {
        let limit = limit(name);
        let bytes = if let Some(root) = from {
            let path = root.join(name);
            let mut bytes = Vec::new();
            File::open(path)?.take(limit + 1).read_to_end(&mut bytes)?;
            bytes
        } else {
            download(name, limit)?
        };
        file.write_all(&(bytes.len() as u64).to_le_bytes())?;
        file.write_all(&bytes)?;
    }
    let mut model = read(file.path())?;
    embed(model.engine.as_mut(), &["query: test".into()])?;
    file.persist(path).map_err(|e| e.error)?;
    Ok(model)
}

fn limit(name: &str) -> u64 {
    if name == FILES[4] {
        600_000_000
    } else {
        32_000_000
    }
}

pub(super) fn load(db: &Path) -> Result<Option<Model>> {
    let path = db.with_added_extension("e5");
    if !path.try_exists()? {
        return Ok(None);
    }
    store::check_private(
        path.parent()
            .ok_or_else(|| Failure::query("Specify a private directory"))?,
        true,
    )?;
    store::check_private(&path, false)?;
    read(&path).map(Some)
}

fn read(path: &Path) -> Result<Model> {
    let mut file = File::open(path)?;
    let mut hash = Sha256::new();
    hash.update(format!("e5:mean:v1:{DIM}:{WINDOW}:{OVERLAP}:{MAX_TOKENS}"));
    let mut part = |name: &str| -> Result<Vec<u8>> {
        let mut raw = [0; 8];
        file.read_exact(&mut raw)?;
        let len = u64::from_le_bytes(raw);
        if len == 0 || len > limit(name) {
            return Err(Failure::storage("Invalid model file. Run models install"));
        }
        let mut bytes = Vec::new();
        (&mut file).take(len).read_to_end(&mut bytes)?;
        if bytes.len() as u64 != len {
            return Err(Failure::storage("Incomplete model. Run models install"));
        }
        hash.update(raw);
        hash.update(&bytes);
        Ok(bytes)
    };
    let files = TokenizerFiles {
        config_file: part(FILES[0])?,
        special_tokens_map_file: part(FILES[1])?,
        tokenizer_config_file: part(FILES[2])?,
        tokenizer_file: part(FILES[3])?,
    };
    let model = UserDefinedEmbeddingModel::new(part(FILES[4])?, files).with_pooling(Pooling::Mean);
    let engine = TextEmbedding::try_new_from_user_defined(
        model,
        InitOptionsUserDefined::new()
            .with_max_length(MAX_TOKENS)
            .with_intra_threads(4),
    )
    .map_err(invalid)?;
    Ok(Model {
        fingerprint: lower_hex(&hash.finalize()),
        engine: Box::new(engine),
    })
}

pub(super) fn embed(engine: &mut dyn Embedder, texts: &[String]) -> Result<Vec<Vec<f32>>> {
    let vectors = engine.embed(texts)?;
    if vectors.len() != texts.len()
        || vectors
            .iter()
            .any(|v| v.len() != DIM || v.iter().any(|x| !x.is_finite()))
    {
        return Err(Failure::storage(
            "Expected finite 384-dimensional E5 vectors",
        ));
    }
    Ok(vectors)
}

pub(super) fn chunks(engine: &dyn Embedder, body: &str) -> Result<Vec<String>> {
    let mut remaining = body;
    let mut chunks = Vec::new();
    while !remaining.is_empty() {
        let mut len = remaining.chars().take(WINDOW).count();
        loop {
            let text = format!(
                "passage: {}",
                remaining.chars().take(len).collect::<String>()
            );
            if engine.fits(&text)? {
                chunks.push(text);
                break;
            }
            len /= 2;
            if len == 0 {
                return Err(Failure::storage("E5 tokenizer cannot fit a passage"));
            }
        }
        let step = len.saturating_sub(OVERLAP).max(1);
        let Some((next, _)) = remaining.char_indices().nth(step) else {
            break;
        };
        if remaining.chars().nth(len).is_none() {
            break;
        }
        remaining = &remaining[next..];
    }
    Ok(chunks)
}

#[cfg(test)]
#[allow(clippy::unwrap_used, reason = "Controlled offline embedding fixtures")]
mod tests {
    use super::*;
    use crate::recall::{Cli, Mode, SCHEMA, query, vectors};
    use clap::Parser;
    use serde_json::json;
    use std::{cell::RefCell, rc::Rc};

    struct Fake(Rc<RefCell<Vec<String>>>, usize);
    impl Embedder for Fake {
        fn fits(&self, t: &str) -> Result<bool> {
            Ok(t.chars().count() <= self.1)
        }
        fn embed(&mut self, texts: &[String]) -> Result<Vec<Vec<f32>>> {
            self.0.borrow_mut().extend_from_slice(texts);
            Ok(texts
                .iter()
                .map(|t| {
                    let mut v = vec![0.; DIM];
                    let axis = if t == "query: tie" {
                        2
                    } else {
                        usize::from(t.contains("bleu") || t.contains("blue"))
                    };
                    v[axis] = 1.;
                    v
                })
                .collect())
        }
    }

    #[test]
    fn unicode_overlap_and_token_limit() {
        let body = format!("{}{}fin", "é".repeat(1000), "漢".repeat(200));
        let full = chunks(&Fake::new(2000), &body).unwrap();
        assert_eq!(full.len(), 2);
        assert_eq!(full[0].chars().count(), 1209);
        assert_eq!(full[1], format!("passage: {}fin", "漢".repeat(200)));
        let small = chunks(&Fake::new(512), &body).unwrap();
        assert!(small.iter().all(|s| s.chars().count() <= 512));
        assert!(small.last().unwrap().ends_with("fin"));
    }

    impl Fake {
        fn new(limit: usize) -> Self {
            Self(Rc::default(), limit)
        }
    }

    fn run(
        db: &rusqlite::Connection,
        search: &mut vectors::Search,
        args: &[&str],
    ) -> crate::error::Result<serde_json::Value> {
        let mut out = json!({"coverage":{}});
        let cmd = Cli::try_parse_from(
            ["recall", "search", "--include-self", "--explain"]
                .into_iter()
                .chain(args.iter().copied()),
        )
        .unwrap()
        .command;
        query::run(db, &cmd, &mut out, false, search)?;
        Ok(out)
    }

    fn check_fusion(db: &rusqlite::Connection, search: &mut vectors::Search) {
        let tied = run(db, search, &["tie", "--mode", "semantic"]).unwrap();
        assert_eq!(tied["rows"][0]["event_id"], "e1");
        assert_eq!(tied["rows"][1]["event_id"], "e4");
        assert_eq!(tied["rows"][0]["score"], tied["rows"][1]["score"]);
        let hybrid = run(db, search, &["print bleu", "--limit", "1"]).unwrap();
        let top = &hybrid["rows"][0];
        assert_eq!(top["event_id"], "e1");
        assert_eq!(top["explain"]["keyword_rank"], 1);
        assert_eq!(top["explain"]["semantic_rank"], 2);
        assert!((top["score"].as_f64().unwrap() - (0.85 / 61.0 + 0.15 / 62.0)).abs() < 1e-12);
        let cursor = hybrid["next_cursor"].as_str().unwrap();
        let next = run(
            db,
            search,
            &["print bleu", "--limit", "1", "--cursor", cursor],
        )
        .unwrap();
        assert_eq!(next["rows"][0]["event_id"], "e4");
        assert!(next["rows"][0]["explain"]["keyword_rank"].is_null());
        let stale = run(
            db,
            search,
            &[
                "print bleu",
                "--limit",
                "1",
                "--mode",
                "semantic",
                "--cursor",
                cursor,
            ],
        )
        .unwrap_err();
        assert_eq!(stale.message, "Invalid or stale cursor");
        let rerank = run(db, search, &["print bleu", "--weight", "1"]).unwrap();
        assert_eq!(rerank["rows"][0]["event_id"], "e4");
        for mode in ["semantic", "hybrid"] {
            let page = run(db, search, &["print", "bleu", "--mode", mode]).unwrap();
            assert_eq!(page["rows"][0]["event_id"], "e1");
            assert_eq!(page["rows"][1]["event_id"], "e4");
            for row in page["rows"].as_array().unwrap() {
                assert_eq!(row["matched_queries"], json!([1, 2]));
                assert_eq!(row["explain"]["semantic_rank"], 1);
            }
        }
        let no = run(db, search, &["hello", "--session", "other"]).unwrap();
        assert_eq!(no["rows"], json!([]));
    }
    #[test]
    fn turns_cache_scan_and_fusion() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("private/test.db");
        let db = crate::store::create_index(&db_path, SCHEMA).unwrap();
        let calls = Rc::new(RefCell::new(Vec::new()));
        let mut model = Model {
            fingerprint: "a".into(),
            engine: Box::new(Fake(calls.clone(), 2000)),
        };
        db.execute_batch("INSERT INTO sources VALUES('s','acp','fixture','indexed',1,'{}')")
            .unwrap();
        for (i, (kind, body)) in [
            ("agent", "orphan"),
            ("user", "print"),
            ("tool_output", "ignore"),
            ("agent", "reply"),
            ("user", "hello"),
            ("agent", "late"),
        ]
        .iter()
        .enumerate()
        {
            db.execute("INSERT INTO events(id,session,native,source,line,ordinal,kind,body,own_output,project) VALUES(?1,'acp:s','s','s',?2,?2,?3,?4,0,'demo')",rusqlite::params![format!("e{i}"),u32::try_from(i).unwrap(),kind,body]).unwrap();
        }
        db.execute(
            "UPDATE events SET body=? WHERE id='e5'",
            [format!("{}blue", "z".repeat(1270))],
        )
        .unwrap();
        vectors::refresh(&db, &db_path, Some(&mut model)).unwrap();
        assert_eq!(calls.borrow().len(), 3);
        assert!(calls.borrow()[0].contains("reply") && calls.borrow()[0].contains("demo"));
        assert!(
            !calls
                .borrow()
                .iter()
                .any(|t| t.contains("ignore") || t.contains("orphan"))
        );
        vectors::refresh(&db, &db_path, Some(&mut model)).unwrap();
        assert_eq!(calls.borrow().len(), 3);
        db.execute("UPDATE events SET body='new' WHERE id='e3'", [])
            .unwrap();
        vectors::refresh(&db, &db_path, Some(&mut model)).unwrap();
        assert_eq!(calls.borrow().len(), 4);
        model.fingerprint = "b".into();
        vectors::refresh(&db, &db_path, Some(&mut model)).unwrap();
        assert_eq!(calls.borrow().len(), 7);
        let mut search = vectors::Search::new(&db, &db_path, Some(&mut model)).unwrap();
        let out = run(&db, &mut search, &["bleu", "--mode", "semantic"]).unwrap();
        assert_eq!(out["mode"], json!(Mode::Semantic));
        assert_eq!(out["rows"][0]["event_id"], "e4");
        assert_eq!(out["rows"].as_array().unwrap().len(), 1);
        assert_eq!(calls.borrow().last().unwrap(), "query: bleu");
        let fused = run(&db, &mut search, &["print bleu"]).unwrap();
        assert_eq!(fused["rows"].as_array().unwrap().len(), 1);
        assert_eq!(fused["rows"][0]["event_id"], "e1");
        assert_eq!(fused["rows"][0]["explain"]["keyword_rank"], 1);
        assert_eq!(fused["rows"][0]["explain"]["semantic_rank"], 2);
        drop(search);
        // Keep the same shard and turn contents, but make both hits eligible.
        db.execute("UPDATE events SET session='acp:other' WHERE ordinal>=4", [])
            .unwrap();
        let mut search = vectors::Search::new(&db, &db_path, Some(&mut model)).unwrap();
        check_fusion(&db, &mut search);
        drop(search);
        let shard = db_path.with_added_extension(format!("{}.f32", digest(b"s")));
        let file = std::fs::OpenOptions::new()
            .write(true)
            .open(&shard)
            .unwrap();
        file.set_len((DIM * 4) as u64).unwrap();
        let mut partial = vectors::Search::new(&db, &db_path, Some(&mut model)).unwrap();
        let fallback = run(&db, &mut partial, &["print"]).unwrap();
        assert_eq!(fallback["mode"], "keyword");
        assert_eq!(fallback["fallback"], "partial_coverage");
        assert_eq!(fallback["coverage"]["vectors"], 0.5);
        assert_eq!(fallback["rows"][0]["event_id"], "e1");
        drop(partial);
        assert_eq!(
            vectors::refresh(&db, &db_path, Some(&mut model)).unwrap(),
            1
        );
    }

    #[test]
    fn redact_before_embedding_and_forget() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("private/test.db");
        let db = crate::store::create_index(&path, SCHEMA).unwrap();
        let fixture = dir.path().join("log.jsonl");
        let input = include_str!("../../transcript/tests/proxy/sessions/demo/log.jsonl")
            .replace("find violet", "find sk-privatefixture")
            .replace("let found", "let found password=neverprint");
        std::fs::write(&fixture, input).unwrap();
        crate::recall::index::import(&db, false, &[format!("acp={}", fixture.display())]).unwrap();
        let calls = Rc::new(RefCell::new(Vec::new()));
        let mut model = Model {
            fingerprint: "a".into(),
            engine: Box::new(Fake(calls.clone(), 2000)),
        };
        vectors::refresh(&db, &path, Some(&mut model)).unwrap();
        assert_eq!(calls.borrow().len(), 1);
        assert!(calls.borrow()[0].starts_with("passage: "));
        assert_eq!(calls.borrow()[0].matches("[REDACTED]").count(), 2);
        assert!(!calls.borrow()[0].contains("privatefixture"));
        assert!(!calls.borrow()[0].contains("neverprint"));
        db.execute("UPDATE events SET own_output=1 WHERE kind='agent'", [])
            .unwrap();
        vectors::refresh(&db, &path, Some(&mut model)).unwrap();
        assert!(!calls.borrow()[1].contains("found"));
        let mut search = vectors::Search::new(&db, &path, Some(&mut model)).unwrap();
        run(&db, &mut search, &["sk-privatefixture"]).unwrap();
        assert_eq!(calls.borrow().last().unwrap(), "query: [REDACTED]");
        crate::recall::forget::run(&db, &path, "demo", false, false).unwrap();
        assert_eq!(
            db.query_row("SELECT count(*) FROM vectors", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert!(
            !path
                .with_added_extension(format!("{}.f32", digest(b"demo")))
                .exists()
        );
    }
}
