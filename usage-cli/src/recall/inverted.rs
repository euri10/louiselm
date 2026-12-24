//! Optional Tantivy postings. SQLite owns the redacted bodies and publication token.
use super::keyword;
use crate::{
    error::{Failure, Result},
    store,
};
use rusqlite::{Connection, types::Value};
use std::{
    collections::VecDeque,
    fs,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
};
use tantivy::{
    Index, IndexWriter, ReloadPolicy, TERMINATED, TantivyDocument, TantivyError, Term,
    query::{EnableScoring, PhraseQuery, Query, TermQuery},
    schema::{FAST, INDEXED, IndexRecordOption, Schema, TextFieldIndexing, TextOptions},
    tokenizer::{
        LowerCaser, NgramTokenizer, RemoveLongFilter, SimpleTokenizer, TextAnalyzer, Token,
        TokenStream, Tokenizer,
    },
};

impl From<TantivyError> for Failure {
    fn from(error: TantivyError) -> Self {
        let mut failure = Self::storage(
            "Tantivy operation failed. Check the private index or rebuild in a new --db",
        );
        failure.cause = Some(Box::new(error));
        failure
    }
}

pub(super) fn enabled(db: &Connection) -> Result<bool> {
    Ok(db.table_exists(Some("main"), "tantivy")?)
}

fn directory(db: &Connection) -> Result<PathBuf> {
    let id: String = db.query_row("SELECT hex(directory) FROM tantivy", [], |row| row.get(0))?;
    let path = db
        .path()
        .filter(|p| !p.is_empty())
        .ok_or_else(|| Failure::storage("Missing Tantivy database path"))?;
    Ok(Path::new(path).with_added_extension(format!("{id}.tantivy")))
}

pub(super) fn size(db: &Connection) -> Result<u64> {
    let mut total = 0;
    for file in fs::read_dir(directory(db)?)? {
        total += file?.metadata()?.len();
    }
    Ok(total)
}

// Tantivy assigns all n-grams position zero. Give consecutive trigrams
// consecutive positions so a phrase requires the exact contiguous substring.
#[derive(Clone)]
struct Grams(NgramTokenizer);
struct Positions<T>(T, usize);
impl Tokenizer for Grams {
    type TokenStream<'a> = Positions<<NgramTokenizer as Tokenizer>::TokenStream<'a>>;
    fn token_stream<'a>(&'a mut self, text: &'a str) -> Self::TokenStream<'a> {
        Positions(self.0.token_stream(text), 0)
    }
}
impl<T: TokenStream> TokenStream for Positions<T> {
    fn advance(&mut self) -> bool {
        if !self.0.advance() {
            return false;
        }
        self.0.token_mut().position = self.1;
        self.1 += 1;
        true
    }
    fn token(&self) -> &Token {
        self.0.token()
    }
    fn token_mut(&mut self) -> &mut Token {
        self.0.token_mut()
    }
}

const WORDS: &str = "tantivy_words";
const GRAMS: &str = "tantivy_grams";
fn analyzer(name: &str) -> Result<TextAnalyzer> {
    Ok(match name {
        WORDS => TextAnalyzer::builder(SimpleTokenizer::default())
            .filter(RemoveLongFilter::limit(512))
            .filter(LowerCaser)
            .build(),
        GRAMS => TextAnalyzer::builder(Grams(NgramTokenizer::all_ngrams(3, 3)?))
            .filter(LowerCaser)
            .build(),
        _ => return Err(Failure::storage("Invalid Tantivy tokenizer")),
    })
}

fn schema() -> Schema {
    let mut builder = Schema::builder();
    builder.add_i64_field("event", INDEXED | FAST);
    builder.add_f64_field("weight", FAST);
    for name in [WORDS, GRAMS] {
        let indexing = TextFieldIndexing::default()
            .set_tokenizer(name)
            .set_index_option(IndexRecordOption::WithFreqsAndPositions);
        builder.add_text_field(name, TextOptions::default().set_indexing_options(indexing));
    }
    builder.build()
}

fn open(path: &Path) -> Result<Index> {
    store::check_private(path, true)?;
    for entry in fs::read_dir(path)? {
        store::check_private(&entry?.path(), false)?;
    }
    Ok(Index::open_in_dir(path)?)
}

fn publish(db: &Connection, index: &Index, rebuild: bool, stamp: &str) -> Result<()> {
    for name in [WORDS, GRAMS] {
        index.tokenizers().register(name, analyzer(name)?);
    }
    let schema = index.schema();
    let event = schema.get_field("event")?;
    let weight = schema.get_field("weight")?;
    let words = schema.get_field(WORDS)?;
    let grams = schema.get_field(GRAMS)?;
    let mut writer: IndexWriter = index.writer_with_num_threads(2, 64_000_000)?;
    let sql = if rebuild {
        writer.delete_all_documents()?;
        "SELECT rowid,kind,body FROM events"
    } else {
        "SELECT event,kind,body FROM dirty LEFT JOIN events ON events.rowid=dirty.event"
    };
    let mut stmt = db.prepare(sql)?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let id: i64 = row.get(0)?;
        if !rebuild {
            writer.delete_term(Term::from_field_i64(event, id));
        }
        if let Some(body) = row.get::<_, Option<String>>(2)? {
            let mut doc = TantivyDocument::default();
            doc.add_i64(event, id);
            doc.add_f64(weight, keyword::weight(&row.get::<_, String>(1)?));
            doc.add_text(words, &body);
            if body.len() <= 4096 {
                doc.add_text(grams, &body);
            }
            writer.add_document(doc)?;
        }
    }
    let mut commit = writer.prepare_commit()?;
    commit.set_payload(stamp);
    commit.commit()?;
    if rebuild
        && !writer
            .garbage_collect_files()
            .wait()?
            .failed_to_delete_files
            .is_empty()
    {
        return Err(Failure::storage("Unable to purge obsolete Tantivy files"));
    }
    writer.wait_merging_threads()?;
    Ok(())
}

pub(super) fn refresh(db: &Connection) -> Result<()> {
    let path = directory(db)?;
    let (old, before, force): (Option<String>, i64, bool) =
        db.query_row("SELECT stamp,generation,rebuild FROM tantivy", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })?;
    let generation = store::generation(db)?;
    let index = if path.try_exists()? {
        open(&path)?
    } else {
        fs::DirBuilder::new().mode(0o700).create(&path)?;
        Index::create_in_dir(&path, schema())?
    };
    // A previous SQLite rollback can leave the sidecar ahead. Rebuild
    // directly from the surviving events, including any retained histories.
    let rebuild = force || old.is_none() || index.load_metas()?.payload != old;
    if !rebuild && before == generation {
        return Ok(());
    }
    let stamp: String = db.query_row("SELECT hex(randomblob(16))", [], |r| r.get(0))?;
    publish(db, &index, rebuild, &stamp)?;
    for file in fs::read_dir(&path)? {
        fs::set_permissions(file?.path(), fs::Permissions::from_mode(0o600))?;
    }
    db.execute(
        "UPDATE tantivy SET stamp=?,generation=?,rebuild=0",
        rusqlite::params![stamp, generation],
    )?;
    db.execute("DELETE FROM dirty", [])?;
    Ok(())
}

fn tokens(name: &str, text: &str) -> Result<Vec<String>> {
    let mut terms = Vec::new();
    analyzer(name)?
        .token_stream(text)
        .process(&mut |token| terms.push(token.text.clone()));
    Ok(terms)
}

// Only rendered hits need a body. Locate the same normalized token sequence.
pub(super) fn offset(body: &str, word: &str, name: &str) -> Result<usize> {
    let pattern = tokens(name, word)?;
    let mut window = VecDeque::new();
    let mut tokenizer = analyzer(name)?;
    let mut stream = tokenizer.token_stream(body);
    while stream.advance() {
        let t = stream.token();
        window.push_back((t.offset_from, t.text.clone()));
        if window.len() > pattern.len() {
            window.pop_front();
        }
        if let Some((at, _)) = window.front()
            && window.iter().map(|(_, s)| s).eq(&pattern)
        {
            return Ok(*at);
        }
    }
    Err(Failure::storage("Missing Tantivy match"))
}

pub(super) fn candidates(db: &Connection, words: &[&str], args: &mut Vec<Value>) -> Result<String> {
    let (stamp, generation): (Option<String>, i64) =
        db.query_row("SELECT stamp,generation FROM tantivy", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })?;
    if stamp.is_none() && store::generation(db)? == 0 {
        return Ok("SELECT NULL AS event,NULL AS position,NULL AS term,NULL AS relevance,NULL AS tokenizer WHERE 0".into());
    }
    let index = open(&directory(db)?)?;
    let reader = index
        .reader_builder()
        .reload_policy(ReloadPolicy::Manual)
        .try_into()?;
    let searcher = reader.searcher();
    // Check after pinning the snapshot so a concurrent writer cannot race
    // verification and give this SQLite reader a newer set of rowids.
    if generation != store::generation(db)?
        || stamp.is_none()
        || index.load_metas()?.payload != stamp
    {
        return Err(Failure::storage(
            "Tantivy index out of sync. Run index --rebuild",
        ));
    }
    db.execute_batch("CREATE TEMP TABLE IF NOT EXISTS postings(event INTEGER,position INTEGER,relevance REAL,tokenizer TEXT); DELETE FROM temp.postings")?;
    let mut insert = db.prepare("INSERT INTO temp.postings VALUES(?,?,?,?)")?;
    for (pos, word) in (0_i64..).zip(words) {
        for name in [WORDS, GRAMS] {
            let field = index.schema().get_field(name)?;
            let terms: Vec<_> = tokens(name, word)?
                .iter()
                .map(|s| Term::from_field_text(field, s))
                .collect();
            let query: Box<dyn Query> = match terms.len() {
                0 => continue,
                1 => Box::new(TermQuery::new(
                    terms[0].clone(),
                    IndexRecordOption::WithFreqs,
                )),
                _ => Box::new(PhraseQuery::new(terms)),
            };
            let weight = query.weight(EnableScoring::enabled_from_searcher(&searcher))?;
            for segment in searcher.segment_readers() {
                let ids = segment.fast_fields().i64("event")?;
                let weights = segment.fast_fields().f64("weight")?;
                let mut scorer = weight.scorer(segment, 1.0)?;
                while scorer.doc() != TERMINATED {
                    let doc = scorer.doc();
                    if !segment.is_deleted(doc) {
                        let Some((id, w)) = ids.first(doc).zip(weights.first(doc)) else {
                            return Err(Failure::storage("Missing Tantivy event metadata"));
                        };
                        insert.execute(rusqlite::params![
                            id,
                            pos,
                            f64::from(scorer.score()) * w,
                            name
                        ])?;
                    }
                    scorer.advance();
                }
            }
        }
    }
    args.push(serde_json::to_string(words)?.into());
    Ok(format!(
        "SELECT event,position,json_extract(?{},'$['||position||']') AS term,relevance,tokenizer FROM temp.postings",
        args.len()
    ))
}
