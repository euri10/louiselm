# Recall performance ledger

Start with the six-event fixture below. For an index change, compare
[publication](#publication), [storage](#storage-and-append), the
[substring cutoff](#substring-cutoff) and [keyword engines](#keyword-engines).
For search, check [ranking](#choosing-the-defaults),
[time to the first result](#first-page-and-picker) and
[broad keywords with usage attached](#broad-keywords-with-usage-attached).

Use release builds on Linux. Watch full indexing under 5 minutes, search
under 300 ms and a new line searchable in under 2 seconds. CI checks the
commands and scores on fixtures only. Timing targets guide investigation.
Record `coverage.usage` and, when attached, `coverage.usage_generation` for every
new search measurement. Use the attached index for the main result and
label any run without it. The .18 through .27 retrieval comparisons ran
without usage.

## Reproduce the smoke run

From the repository root in `scripts/with-scratch`, use a fresh private
home and the wrapper's target directory. The explicit source is synthetic.

```sh
cargo build --release --locked --manifest-path usage-cli/Cargo.toml --bin louiselm-recall
demo=$(mktemp -d "$TMPDIR/recall.XXXXXXXX")
measure_demo() {
  env -i HOME="$demo" "${CARGO_TARGET_DIR:?}/release/louiselm-recall" "$@"
}
source_arg=acp=usage-cli/transcript/tests/proxy
queries=usage-cli/tests/fixtures/recall-queries.json
measure_demo index --source "$source_arg"
measure_demo eval --queries "$queries" --k 10
measure_demo bench --db "$demo/bench.db" --source "$source_arg" --queries "$queries"
```

Expect keyword recall@10 of 0.375 and MRR of 0.5. The old 0.75 and
0.5833 scores predate ranking changes. In the separate rotation fixture,
the expected Session appears fourth. MRR is 1/4 at both k=3 and k=4,
while recall moves from zero to one.

Run these gates from `usage-cli` on both builds.

```sh
cargo test --locked --test recall --test recall_measure
cargo test --locked --test recall trigram_scope
cargo test --locked --test recall --test recall_measure -- keyword_engines_share tantivy_
cargo fmt --check
cargo clippy --all-targets --all-features --locked -- -D warnings
cargo test --all-features --locked
RUSTDOCFLAGS='-D warnings' cargo doc --no-deps --all-features --locked
```

For the incremental check, copy the proxy fixture into a disposable
home. Index the copy. Duplicate the second Session frame, change the
prompt to `freshmarker` and append one newline-terminated record.
Run `index --source acp=PATH` and `search freshmarker`. Expect one
appended source and `acp:demo:7` in generation 2.

## How to compare runs

- `bench` requires a new private database and either `--all` or one or more
  `--source FORMAT=PATH` arguments. Full index time starts before exclusive
  creation and ends after commit. Size, coverage, generation and corpus
  describe that snapshot. Exit 4 signals incomplete coverage. Record gaps
  alongside any numbers from a partial index.
- Search measures the first default page in process on an open connection,
  including metadata and rendering. Both commands include the caller for
  reproducibility and exclude Recall tool output. Percentiles use nearest
  ranks across all passes, including the first. The default `--repeat 4`
  visits each query four times. Without `--queries` the workload uses
  `acp-proxy`, `session/update`, `neovim`, `redaction` and `louiselm-recall`.
- After search, the benchmark primes a synthetic ACP log beside the database.
  Freshness covers appending one prompt, refreshing that source, committing
  and finding its exact event. It excludes any scheduler delay. The temporary
  log is removed. Discard the benchmark database, which now includes the
  probe. RSS is the process high-water mark from Linux `VmHWM`.
- `eval` uses one read transaction. Each query names distinct expected
  event IDs or Session IDs. Recall@k averages the fraction of these IDs
  found among the first k hits per query, counting repeated IDs once.
  MRR averages reciprocal first relevant ranks over the full ranking.
  Misses contribute zero to both. The corpus digest covers indexed event
  IDs, kinds, bodies and exclusion flags in ID order.
- Run real measurements by hand only after redaction is available. Keep
  operator query sets and raw reports in private state outside Git.
  Record aggregate results, build, machine, corpus digest, generation,
  model fingerprint, workload and coverage here.

### Matched inputs

With permission, freeze the selected histories once inside a private
scratch HOME. Include a read-only SQLite backup for OpenCode. Keep paths
fixed. Start each build with a fresh `--db`. For the detached comparisons
point `--usage-db` at a separate absent path. Do not mix snapshots.
The comparisons below use Linux x86_64, SQLite 3.46.1 and release builds
(`cargo build --release --locked --bin louiselm-recall` from usage-cli).
For .9, .18 and .19 the toolchain was 1.99.0. No forced cache flush.

- For the subset, sort N Codex Session files by size then path. Use 24
  `--source codex=FILE` arguments at zero-based positions
  `floor((2i+1)N/48)`, i from 0 to 23. Run `bench --repeat 1` three
  times without discarded warmups. For full imports use `bench --all
  --repeat 1` unless specified otherwise.
- Reject overlap with other index, search and embedding jobs. Check
  process names only. Check suspension with the difference between
  CLOCK_BOOTTIME and CLOCK_MONOTONIC. Polling can miss brief jobs.
  Discard interrupted or suspended samples and their partial databases.
- Compare first-generation coverage and digest before judging speed.
  For historical scoring, remove only the synthetic append probe, its
  checkpoint, source and any vector in the disposable copy. In .19 the
  probe file was recreated empty and reimported with `index --source
  acp=PATH`. Verify generation 3 against generation 1 before scoring
  `eval --queries PRIVATE_FILE --k 10`. Keep private inputs mode 0600.
  Missing scores in timing-only subsets are intentional.

## Publication

Both .9 candidates started from `8379381f`. Two of three passes sufficed.
On the 94,081,147-byte subset, [the profile](recall-qtzlp.9/profile.csv)
times each stage in microseconds. The final row counts mirror refresh and
generation advance once. Publication took 82% despite a single transaction.
Skipping mirrors would lose citations.

Require a median gain above both 5% and the 36.79 ms baseline range,
confirmation at full size, equal coverage and corpus, and no loss in
resources or private scores. [Neither candidate](recall-qtzlp.9/samples.csv)
passed. Deferring FTS construction (`index.rs` blob `d0fd811b`) slowed
all subset runs. Trigram automerge 8 instead of 4 (`schema.sql` blob
`f3b7046d`) saved time at full size but used more memory and disk and
missed the subset threshold. Keep both rejected comparisons for .16.

| Pass | Lever against 8379381f | Subset median ms | Min–max ms | Delta | Decision |
| --- | --- | ---: | ---: | ---: | --- |
| Base | Per-event insert triggers | 5,469.46 | 5,452.92–5,489.71 | — | Reference |
| 1 | Defer both FTS indexes to one rebuild each | 7,468.91 | 7,128.03–9,225.82 | +36.6% | Reject |
| 2 | Raise trigram automerge from 4 to 8 | 5,934.15 | 5,372.82–6,383.41 | +8.5% | Reject |

**Word indexing took the most time at full scale.** With the current
substring cutoff, [the .16 profile](recall-qtzlp.16/README.md) measured
848 s for words, 599 s for the rest of event insertion and 319 s for
trigrams. Trigrams led in all six small profiles. The order changed as
SQLite spent more time flushing word data before the next row. Test
bounded multi-row inserts on initial import next. Keep both tokenizers
and every physical citation.

## Storage and append

For .10, compare `d49793a0` with schema blob `84afb123`. Require more
than 5% savings and more than the observed range with no private score
loss. Repeat one 534-event log three times and use one full run per
layout without warmup. For .12 compare `78e445f0` with timing split
`bd291ab8` on both builds. The candidate changed index, mirrors and
forget (blobs `d10461ed`, `a9d90237`, `3fed6cff`).

- Sharing event bodies between the FTS5 indexes (.10) saved 31.47% on
  matched histories with unchanged retrieval. Compare [table allocations](recall-qtzlp.10/dbstat.csv)
  with [import samples](recall-qtzlp.10/samples.csv).
- Recompute mirror occurrences on both sides for affected native IDs
  when appending (.12). The [append timings](recall-qtzlp.12/samples.csv)
  include commit and a first-hit check. The replay gain had to exceed
  both 5% and 181.72 ms, with every candidate below two seconds and no
  resource or [quality loss](recall-qtzlp.12/eval.csv). The fresh check
  took 179 ms. The probe had no native counterpart. Initial import,
  replacement, redaction changes and forget still rebuild all mirrors.

## Substring cutoff

Keep word search on every redacted body. Index substrings only through
4,096 UTF-8 bytes inclusive. Longer events can lose fragments across a
slash or underscore and partial command and error matches. Never truncate
the body. This was the first power of two covering at least 95% of each
observed non-output kind. A 2 KiB limit missed over 7% of calls.

The one .18 pass over `edd4245e` (schema `23f59cf1`, module `5a8795bf`)
changed the shared view used for insert,
update, delete and rebuild. [Samples](recall-qtzlp.18/samples.csv) cover
the 93,707,275-byte subset and three full runs per build. The subset gain
had to exceed 10% and 165.81 ms. Require smaller files, full confirmation,
unchanged corpus and coverage, no loss of retrieval and no increase in
median full RSS. The first RSS increase did not repeat. Overlapping and
suspended trials were excluded. [Ranks](recall-qtzlp.18/questions.csv)
show one extra hit among 13 and two worse ranks. That set cannot test all
fragment losses. Search and append latency gains were unproven.

The multibyte boundary test covers replacement and forget. A 4,097-byte
output loses its partial match. Both search and rebuild refused the old
schema 2 with exit 3 and left it unchanged. Use a fresh private database.

## Keyword engines

Keep FTS5. For Tantivy use a separate `--db` and specify
`--engine tantivy` on every call. Compare it to FTS5 at `bebf764f` with
the same [cutoff](#substring-cutoff). The original `edd4245e` indexed
substrings everywhere. The [publication cost](#publication) motivated
testing two Tantivy workers. SQLite retained bodies, filters and citations.

| Build | Index time | Index GB | Search p50 / p95 ms | Append to first hit ms | Peak RSS MB | Recall@10 | MRR |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Original FTS5 | 34m 41s | 14.494 | 321 / 737 | 521 | 369 | 12/13 | .401282 |
| Current FTS5 | 20m 57s | 8.537 | 96 / 457 | 319 | 338 | 13/13 | .449542 |
| Tantivy | 4m 23s | 7.635 | 77 / 1,161 | 1,117 | 1,054 | 13/13 | .435897 |

The single .19 pass (inverted index `c6211bb6`, SQL `b1f3ab19`, lockfile
`cc92387f`) beat the 10% and baseline range thresholds (111.35 ms
original, 861.27 ms short) on the 93,943,614-byte subset. One full run
per build over 16,432,309,866 frozen bytes confirmed the gain. Compare
[measurements](recall-qtzlp.19/samples.csv) including both stores before
append. No model was loaded. The p95 comes from just 20 searches
(`bench --all --repeat 4`). Higher tail latency, append time, peak RSS
and lower MRR ruled out switching. [Ranks](recall-qtzlp.19/questions.csv)
differ even with equal hit counts. BM25 weights affect the engines at
different stages. Raw scores are engine-specific.

## First page and picker

The [query plan](recall-qtzlp.11/plan.txt) and [stage counts](recall-qtzlp.11/stages.csv)
separate word and trigram work from ordering and rotation. Defer snippets
until rendering. Replay the winning tokenizer by row ID for visible hits.
On `8379381f`, compare `index --all` and the candidate search
(blobs `9054eb24`, `48a1d4b9`, `420aa3d9`). Require p95 improvement
above 5% and the 563.16 ms baseline range with no higher peak RSS or
lower private quality. All 20 pages matched byte for byte. [First-page samples](recall-qtzlp.11/samples.csv)
include four measured rounds and a `--repeat 6` control with two warmup
rounds. Even warm p95 exceeded 300 ms. Keep these inputs for .15.

**Show keywords first.** On the six-event E5 fixture, median time from
an edit to the first hit fell from 1,551 to 160 ms including debounce.
Preview followed at 164 ms and hybrid at 1,645 ms. Moving the selection,
editing or closing cancels reranking. A failed refinement leaves the
keyword page usable. These fixture times isolate model startup.

The picker change (`recall.lua` blob `26761f50`, `recall_cli.lua` blob
`99372aa1`) starts with a keyword request. The [picker comparison](recall-qtzlp.14/picker.csv) used `72e09866`
and the six-event fixture in a private HOME. Run headless Neovim with
`-u NONE -i NONE` and the checkout on runtimepath. Edit the search line.
Sample first result, preview and hybrid status in order every 2 ms.
Use two processes with one warmup and three samples each. Pass 1 of 3
beat both 300 ms and the 650.82 ms baseline range. Hybrid time is an
upper bound if already visible at preview. Repeating the keyword leg
may delay final order. No model stays resident.

### Broad keywords with usage attached

**Keep indexed alias lookup and one winner per Session.** Broad first-page
p95 fell from 2,708 to 442 ms across 60 paired runs. The 300 ms goal
remains open. All ranked results matched.

For .15, start at `346c766c` with clean inputs. Commit `cf471760` adds
tests only. Use one private, read-only copy of each database. Recall
generation 1 had 1,623,102 events, 10,712 sources, 30 gaps and 81,287
mirrors. Usage was attached at generation 17,543. No model was loaded.
The old 375.54 ms observation came from a different setup.

Build from usage-cli with `cargo build --release --locked --bin louiselm-recall`.
Use Rust 1.101.0, SQLite 3.46.1 and three build jobs. On an AMD Ryzen
AI 7 PRO 350, pin the measurement processes to CPU 4. Replay the five
built-in inputs in order. Compile a scratch probe with `rustc -O` and
the release dependencies. Use the same timer as `measure::latency`
on an open connection. Time metadata
and the first keyword page, then hash the page outside the timer.
Check the hashes against the release CLI with `--include-self`.

The [pilot](recall-qtzlp.15/samples.csv) ran with an emulator. After two
warmups, 12 rounds gave input 3 a median of 3,002.25 ms and a median
absolute deviation of 116.52 ms. For each of at most three passes, require
both its median and nearest-rank p95 to fall by more than 5% and twice
that relative deviation (7.77%). Require unchanged results and no rise
in peak RSS for the retained build.

The [stage measurements](recall-qtzlp.15/stages.csv) time independent
prefixes of the query on input 3. Read every row of each stage, or 21
for the page query including its lookahead. Round 0 warms the cache.
The busy baseline took 126 ms through keyword scoring and 2,688 ms
through filtering (medians of three runs). The plan scanned 1,848
usage aliases for each event. Giving the extracted key
[text affinity](https://www.sqlite.org/datatype3.html#affinity_of_expressions)
let SQLite build an automatic covering index. The filtered median
fell to 244 ms. In four alternating rounds under load, the broad page
median fell from 2,632 to 465 ms.

The first quiet comparison of `query.rs` blob `fb934e37` gave 2,706
versus 485 ms p95 over ten rounds. Peak RSS was 43,848 versus 44,176
KiB. This ruled out shipping the alias change alone. The next cost was
carrying all 42,608 events through winner selection for just 2,065 Sessions.

Pass 2 groups by Session and orders the winners by `min(position)`.
SQLite takes the [other columns from the minimum row](https://www.sqlite.org/lang_select.html#bareagg)
when there is one plain minimum. Positions are unique even when scores
tie. Each winning event keeps its original ranks and citation.

Use the [quiet blocks](recall-qtzlp.15/conditions.csv) `quiet1` and
`quiet2` below. Alternate builds for each input and reverse their order
each round and block. Each block has two warmups and ten measured
rounds. The broad p95 uses 20 samples. The mixed p95 uses 100.
Monitor process names every 200 ms. Require zero emulators and competing
jobs, one-minute load at most 4 on 16 logical CPUs, active CPU below 25%
and under 1 ms of suspension. The pilot, rough, pair, triples and
[separate CLI memory runs](recall-qtzlp.15/rss.csv) are diagnostic only.
They counted I/O wait as busy. The final comparisons record it separately.

| Pass | Build | Broad median (min–max), ms | Broad p95, ms | Mixed p95, ms | Peak KiB |
| --- | --- | ---: | ---: | ---: | ---: |
| Base | `cf471760` | 2,475 (2,415–2,597) | 2,581 | 2,505 | 43,896 |
| 1 | `3075da61` aliases | 452 (443–525) | 487 | 456 | 44,248 |
| 2 | `543bee43` grouped | 402 (384–456) | 409 | 404 | 43,484 |

Keep the two changes together. Grouping cut broad p95 by a further
16% and won all 20 pairs. The combined gain was 84% with a lower peak.

**Reject pass 3.** Source paths took 4,777,982 bytes for 44,784 keyword
candidates. The trial kept the source check before ranking, carried row
IDs through the sort and fetched citation fields for winners. Compare `543bee43` with
the trial (`query.rs` blob `43464b36`, `ranking.sql` blob `490f0527`)
in `final1` and `final2` under the same protocol.

| Build | Broad median (min–max), ms | Broad p95, ms | Mixed p95, ms | Peak KiB |
| --- | ---: | ---: | ---: | ---: |
| Base | 2,523 (2,405–2,978) | 2,795 | 2,663 | 43,872 |
| Grouped | 387 (372–723) | 668 | 407 | 43,448 |
| Deferred citations | 363 (347–684) | 451 | 383 | 41,852 |

Two slow grouped pages moved p95 sharply. The trial won 17 of 20
pairs, but its median gain of 6.05% missed the 7.77% threshold. Remove
the extra joins. The rebuilt release binary matched `543bee43` byte for
byte. This used all three passes.

**Confirmation.** Exclude `confirm1` and `confirm2` because other builds
overlapped. In `confirm3` and `confirm4`, broad p95 fell from 2,597 to
414 ms and mixed p95 from 2,504 to 385 ms. Pool these two blocks with
`quiet1`, `quiet2`, `final1` and `final2` to include the slow pages.
The retained build won all 60 broad pairs. Even its fastest page took
372 ms. The 300 mixed pages per build gave p95 of 2,571 and 404 ms.

| Build | Broad median (min–max), ms | Broad p95, ms | Peak KiB |
| --- | ---: | ---: | ---: |
| `cf471760` | 2,465 (2,402–2,978) | 2,708 | 43,896 |
| `543bee43` | 389 (372–723) | 442 | 43,484 |

Compare [all ranked rows](recall-qtzlp.15/results.csv) from
`query::selection` without a page limit. Inputs 1–5 are the built-ins.
Inputs 6–18 are the private keyword controls. Inputs 19 and 20 restrict
input 3 to children and roots respectively. Input 21 merges all five
built-ins. Hash the column names and each typed value in row order,
including exact score bits, both leg ranks and family counts. The page
hashes include snippets and cursors. Pages 6 and 7 continue input 3.
Cursor hashes depend on the private paths. All 40,076 rows and seven
pages matched across builds. The [checks](recall-qtzlp.15/checks.csv)
also compare `eval --queries PRIVATE_FILE --k 10`. Every build scored
5/13 and MRR 0.213675 on corpus
`a62e3b04a6dfc68b5c4bb3f085cb431b0dfad5c5edf6e06dc3bfd8cd49073601`.
The fixture smoke run, focused checks and all four Cargo gates above
passed on the baseline, each trial and the restored build (113 tests).

### Paired turns and backfill

For .14, sort eligible users by count then native ID after grouping by
that ID. Take offset 125 then every 250th group. Copy user and Agent rows
for the 11 groups with ordinals, Sessions, projects and bodies. Hide
ineligible users so they still end turns. On three fresh copies run
`index --vectors` with no warmup. Include startup and check passage count
against manifest span bytes divided by 1,536. [Samples](recall-qtzlp.14/samples.csv)
support pairing user turns with replies and a short header. Keep all
overlapping tokenizer-checked chunks. One vector for every event would
take about 31 hours at the sample rate. Turn sizes vary.

Use `models install` on a fresh private path before `bench --all --repeat 4`.
Compare [full import](recall-qtzlp.14/bench.json), [evaluation](recall-qtzlp.14/eval.json)
and [backfills](recall-qtzlp.14/catchup.csv) by corpus, coverage and model.
The full index had 30 gaps (exit 4). Warm searches exclude model and map
setup. The first backfill produced 191,618 passages. Repetition recomputed
zero turns and preserved generation 3.

| Mode | Warm p50 / p95 (ms) | Recall@10 | MRR |
| --- | ---: | ---: | ---: |
| Keyword | 291.04 / 1,093.53 | 12/13 | 0.401282 |
| Hybrid | 1,249.87 / 1,673.97 | 12/13 | 0.388462 |
| Semantic | 586.87 / 601.35 | 4/13 | 0.128331 |

## Choosing the defaults

Use the ordinal-1 Codex source of each judged Session. From other
single-source Codex Sessions with 1–8 user events and files still present,
sort by Session ID and take the midpoint of each of 96 equal-count bins.
Check fork headers and include the originals. Require all 13 judged IDs.
The detached tuning set contained 112 Sessions and 550 vectorized user
events with no gaps or mirrors. E5 revision
`614241f622f53c4eeff9890bdc4f31cfecc418b3` had model and policy fingerprint
`16b0f2a71a4a6c1194d742dc05db349f07fe7b5c147703897343fe01ba3bb9d4`.

Each row uses the same ranking. The sweep varied BM25 column weights
and the semantic share in scratch builds of `eval`. The final release run
reproduced the selected row. Keyword recall@10 was 1.0000 throughout.

| Message / plan / call / output | Semantic share | Keyword MRR | Hybrid recall@10 | Hybrid MRR |
| --- | ---: | ---: | ---: | ---: |
| 1 / .9 / .8 / .6 | .35 | .9231 | 1.0000 | .8846 |
| 1 / .9 / .8 / .6 | .55 | .9231 | .6154 | .5704 |
| 1 / .9 / .8 / .6 | .05 or .15 | .9231 | 1.0000 | .9231 |
| 1 / .9 / .8 / .2 | .35 | .9615 | 1.0000 | .8654 |
| 1 / .9 / .4 / .2 | .35 | .9615 | 1.0000 | .8654 |
| 1 / .9 / .6 / .4 | .35 | .9615 | 1.0000 | .8654 |
| 1 / 1 / 1 / 1 | .35 | .9615 | 1.0000 | .9615 |
| 1 / .9 / .6 / .4 | .05 | .9615 | 1.0000 | .9615 |
| **1 / .9 / .6 / .4** | **.15** | **.9615** | **1.0000** | **.9615** |

Choose the highest MRR among runs retaining all 13 hits. The selected
weights preserve the preference for messages over identical tool output
and give meaning search the larger of the two tied shares with that
preference. No plans occurred in the sample, so the plan weight stays at
0.9. These are tuning scores on 13 issue-title queries with one judged
Session each. They cannot establish generalization to paraphrases, other
Agents or the full corpus.

A separate natural-language sweep (.22) used 12 questions and 13
keyword controls. The first top-ten natural hit at weight 0.47 cost a
keyword hit. At 0.55 only five controls still hit. The sweep used a
scratch evaluator with `--weight` and unchanged corpus, generation,
coverage and model. Keep the default.

## Merging and family rotation

The CLI defaults to hybrid search with semantic weight 0.15 when available.
The operator declined E5 activation (.21). The [Recall skill](../../skills/louiselm-recall/SKILL.md)
keeps precise terms intact and rewrites natural questions once into up to
five short keyword queries. Only the original 12 judgments had maintainer
confirmation. Held-out results had Agent checks only. One-pass rewriting
found 5/12 original and 7/12 held-out Sessions. Interactive investigation
found 8/12 and 6/12. Neither result establishes general superiority.

For each distinct input take up to 200 Sessions after rotation. Add
`1/(60+rank)` for each matching list, break ties by first encounter and
rotate again before paging. Two Sessions per family per round leave room
for other families. Use `--family ROOT` before the limit for a truncated
family, or `--session ID` to check a single hit. The three blind .27
trials favored 60 over 1 for top-ten hits, while 1 had higher pooled
MRR@10. These repeated the same questions.

Adding E5 lost a keyword hit even in the most keyword-heavy merge.
[Blinded ranks](recall-qtzlp.26/ranks.csv) compare the same 12 original,
12 held-out and 13 keyword questions. [Passage costs](recall-qtzlp.26/costs.csv)
cover 37 judged Sessions and the 64 other vector-bearing Sessions with the
lowest Session SHA-256. With the same E5 model, tokenizer, eligible turns,
maximum passage score and 3:1 merge, halve window and overlap from
1,200/200 to 600/100 characters. Restrict keyword lists without backfill.
The smaller pool makes retrieval easier. Finer passages did not justify
a full re-index.

## Native-only controls

Use .20 and .23 only for comparisons across tools. The input excluded
proxy logs. The Recall build predates the substring cutoff. The tools
kept different records. Compare whole stores, including archives and
mirrors. Faster full import came with higher peak memory in both other
tools. These runs cannot isolate the engine cost.

For historical replay freeze 2,429 Codex and 70 Claude regular JSONL files
in that order, sorted by path under each root. Hash home-relative UTF-8
path, NUL, unsigned 64-bit big-endian size and bytes for each file.
The reference digest is
`e173026c493f15f3a346611f5ad5bfde64e7d6614679ab352492dc4e0c153306`.
Use a fresh private Cargo home and scratch per tool. Run offline inside
Bubblewrap with `--unshare-all --new-session --die-with-parent --clearenv`,
private HOME and XDG directories under `/private` and read-only input
mounts. No watcher or automatic updates. Time whole processes including
workers and check peak RSS with wait4 and VmHWM. Exclude active competing
jobs and changes over 1 ms in boottime minus monotonic time.

- For ctx at `ba005285` use Rust 1.97.1 and
  `cargo build --release --locked -p ctx --bin ctx -j 3`. Set
  `CTX_DATA_ROOT=/private/ctx-data` with manual indexing and Blame off.
  Run `ctx import --all --no-blame --format json` then
  `ctx search --format json --backend lexical --refresh off --include-current-session --limit 20 -- QUERY`.
- With Recall at `edd4245e`, set `--db /private/index.sqlite3 --usage-db /private/absent`.
  Run `index --source codex=/private/.codex/sessions --source claude=/private/.claude/projects`
  then `search --mode keyword --include-self --limit 20 -- QUERY`.
  Compare Session IDs with `--fields session_id` and `--limit 200` for quality.
- For cass at `a53c2b82` use nightly-2026-08-31. Prepare dependencies
  with `cargo fetch --locked --target x86_64-unknown-linux-gnu` before isolation.
  Use `CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 cargo build --offline --locked --release --bin cass -j 4`,
  `--data-dir /private/data`, `CASS_AUTO_REFRESH=0`, `CASS_SKIP_UPDATE=1`.
  One file exceeded 100 MiB (exit 9). Set
  `CASS_CODEX_MAX_SOURCE_BYTES=209715200` and run
  `cass index --full --json --no-progress-events` from empty.
  Use `cass search --no-maintenance --mode MODE --fields minimal --json --limit N -- QUERY`
  with 20 for timing and 200 for quality. Count glob expansion errors
  (exit 9, reproduced with `--robot-meta`) as misses.
  Run lexical first. Verify all five MiniLM files against revision
  `c9745ed1d9f207416be6d2e6f8de32d1f16199bf` before
  `cass models install --yes --model minilm --from-file /model` and
  `cass models verify --model minilm --json`. Repeat
  `cass models backfill --tier quality --embedder minilm --max-batches 12 --json`
  until publication. Include reloads and checkpoints in elapsed time.
