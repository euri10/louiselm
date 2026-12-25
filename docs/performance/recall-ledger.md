# Recall performance ledger

Use release builds on Linux. Watch full indexing under 5 minutes, search
under 300 ms and a new line searchable in under 2 seconds. CI checks the
commands and scores on fixtures only. Timing targets guide investigation.
Record `coverage.usage` and, when attached, `usage_generation` for every
new search measurement. Use the attached index for the main result and
label any run without it. The .18 through .27 retrieval comparisons ran
without usage.

## 2026-12-21 · Synthetic proxy smoke run

Release build of the measurement change over `a07d89b2`, Linux x86_64,
AMD Ryzen AI 7 PRO 350 w/ Radeon 860M, 16 available CPUs, SQLite 3.46.1.
Generation 1 held six events from two sources with zero gaps or mirrors.
The indexed corpus SHA-256 was
`ce191e5dd9f9a64f9fe0e1a9c10be929cbe3423eec6a2441a5cdd0add59bcbde`.
No usage index was attached. The model fingerprint was null.

| Metric | Keyword result | Target |
| --- | ---: | ---: |
| Full index | 46.63 ms | < 300,000 ms |
| SQLite file | 90,112 bytes | — |
| Process peak RSS | 6,127,616 bytes | — |
| Search p50 / p95, 16 samples | 0.224 / 0.703 ms | < 300 ms |
| Appended line through first hit | 5.06 ms | < 2,000 ms |
| Recall@10 / MRR, four queries | 0.75 / 0.5833 | — |

All three times fell below target on this tiny fixture. Meaning and hybrid
reported `model_unavailable`. The real runs below used different workloads
and corpora.

## Reproduce the smoke run

From the repository root, use a fresh disposable home. Remove it after use.

```sh
cargo build --release --locked --manifest-path usage-cli/Cargo.toml --bin louiselm-recall
demo=$(mktemp -d)
measure_demo() {
  env -i HOME="$demo" usage-cli/target/release/louiselm-recall "$@"
}
source_arg=acp=usage-cli/transcript/tests/proxy
queries=usage-cli/tests/fixtures/recall-queries.json
measure_demo index --source "$source_arg"
measure_demo eval --queries "$queries" --k 10
measure_demo bench --db "$demo/bench.db" --source "$source_arg" --queries "$queries"
```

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

## 2026-12-21 · Incremental indexing from the CLI

The release build for `louiselm-recall-qtzlp.3` over `26c4eca9` took a
median **10.87 ms** from append to first hit across ten trials. The slowest
trial took 13.08 ms. Each trial used a fresh disposable home with a copy of
`usage-cli/transcript/tests/proxy` and an initial six-event index. No usage
index or model was attached.

For each trial, copy the second Session frame, change the prompt text to
`freshmarker` and append it as one newline-terminated record. Time from
opening the log for append through decoding the result of two separate
release CLI invocations, `index --source acp=PATH` and `search freshmarker`.
All ten reported one appended source and returned `acp:demo:7` in
generation 2. This includes process startup and prefix verification on the
small fixture. Larger histories require separate measurements.

## 2026-12-21 · Keyword search across operator histories

All three timing targets were missed. The median search alone took
1.59 seconds. The 300 ms target applies to the first page on an open
connection, so CLI startup cannot explain the difference.

| Metric | Keyword result | Target | Multiple of target |
| --- | ---: | ---: | ---: |
| Full index | 4,364,974.51 ms | < 300,000 ms | 14.55× |
| Search p50 | 1,594.61 ms | < 300 ms | 5.32× |
| Search p95 | 11,474.78 ms | < 300 ms | 38.25× |
| Appended line through first hit | 11,233.05 ms | < 2,000 ms | 5.62× |
| SQLite file | 19,549,327,360 bytes | — | — |
| Process peak RSS | 414,797,824 bytes | — | — |

The release build at `6cf1c827` ran `bench --all` after redaction landed.
Both `--db` and `--usage-db` pointed to distinct, unused paths in a fresh
private scratch directory. No usage index was attached. Four passes over
the five built-in queries gave 20 samples. The model fingerprint was null
and hybrid reported `model_unavailable`. The host ran Linux x86_64 on an
AMD Ryzen AI 7 PRO 350 w/ Radeon 860M with 16 available CPUs and SQLite
3.46.1. Cargo checks ran concurrently during part of indexing.

**Partial coverage (exit 4).** Before the synthetic append, generation 1
held 1,533,373 events, 77,987 mirrors and zero retained sources. Of 10,499
sources, 824 had gaps. The 450 ACP sources with gaps included 273 with
malformed records, 184 with a missing connection and 3 with an incomplete
tail. The 374 Codex sources with gaps included 369 with overlapping
Sessions and 7 with malformed records. A source can have several diagnoses.
The indexed corpus SHA-256 was
`d3ceef56e1c9680f458037395a754e715eee26a652e7d2f2fd40555497996578`.

On the same build and machine, `eval --k 10` found 11 of 13 expected
Sessions in the first ten hits (recall@10 0.8462, MRR 0.3425). Each
private query used keywords from a closed issue title. Its sole expected
Session was the assignee, verified against an indexed mention of the issue
ID. This measures finding a known Session and omits other relevant hits.
The model fingerprint remained null. The synthetic probe added one event
and one partial source, so this check used generation 3 with 1,533,374
events and 825 gaps in 10,500 sources. Its corpus SHA-256 was
`bdb78f0a04a8a0620b17bcfb444fcf1b10ed7b81ef255f1231ab55c39954b109`.

## 2026-12-21 · Multilingual E5 on a private proxy sample

Release build of `louiselm-recall-qtzlp.4` over `0bddb10a`, Linux x86_64,
AMD Ryzen AI 7 PRO 350 w/ Radeon 860M, 16 available CPUs, SQLite 3.46.1.
No usage index was attached. After explicit `models install` on a fresh
private `--db`, `bench` indexed 30,238 events. All 523 user turns had
current vectors across 1,516 passages.

| Mode | Warm p50 / p95 (ms) | Recall@10 | MRR |
| --- | ---: | ---: | ---: |
| Keyword | 34.08 / 96.22 | 0.7000 | 0.4604 |
| Hybrid, semantic weight 0.35 | 50.06 / 118.19 | 0.7833 | 0.5541 |
| Meaning only | 32.49 / 42.17 | 0.3500 | 0.1814 |

Warm search used four passes over the five built-in queries per mode with
the model and vector maps open. All p95 values met the 300 ms target.
Separate fresh-process searches for `acp-proxy` with `--include-self
--fields event_id` took 2.265 s hybrid and 2.442 s semantic, one run each.
Loading the model on each CLI invocation matters for interactive use.

Full indexing took 220.85 s and append through first keyword hit including
vector catch-up took 460.59 ms. Both met their targets on this sample.
SQLite occupied 170,201,088 bytes and peak RSS was 1,384,050,688 bytes.

- Select the midpoint of each of 64 equal-count bins of proxy Session
  logs ordered by size. Include connection files containing any sampled
  Session ID as a byte substring. This selected 732 connection logs,
  including incidental matches. Generation 1 had 24 gaps in 796 sources
  and zero mirrors. `bench` exited 4 for partial source coverage.
- Remove only the synthetic benchmark Session with `forget` on the disposable
  store. Generation 4 had the same event digest and full vector coverage,
  with the removed probe log accounting for one additional gap.
- For each Session, take the first user event in ordinal order with at
  least three distinct alphabetic words of 4–32 characters, lowercased
  and excluding the redaction marker. Use the first three as the query
  and the event ID as the sole judgment. `eval --k 10` scored 60 queries.
  This measures recovery from literal fragments. It favors keyword matches
  and cannot establish paraphrase or cross-language quality.
- Corpus SHA-256 `062b3efc69c01ad60fb22d1cb1482e978f13dc6d346d0430d8128ab0cfdbb243`.
  E5 revision `614241f622f53c4eeff9890bdc4f31cfecc418b3`, model and policy
  fingerprint `16b0f2a71a4a6c1194d742dc05db349f07fe7b5c147703897343fe01ba3bb9d4`.

## 2026-12-22 · Coverage audit of generation 1

The revised parsers leave **30 of 10,499 sources with gaps** (23 ACP,
7 Codex), down from 824. This is a reconstruction from the read-only
default index and source prefixes. The default database still reports
824 until rebuilt. No full index or timing run was needed.

| Sources with each diagnostic | Before | After | Evidence |
| --- | ---: | ---: | --- |
| ACP `malformed_record` | 273 | 6 | Six lines start with NUL bytes before other data. |
| ACP `source_redacted` | 0 | 11 | The proxy masked 15 prompts and 225 chunks. These used to count as malformed. |
| ACP `missing_connection` | 184 | 3 | 256 scalar `session-bound` payloads matched their outer IDs and resolved 181 bindings. Three Sessions have no binding in the connection logs. |
| ACP `incomplete_tail` | 3 | 3 | Three connection logs end in unterminated runs of NUL bytes. |
| Codex `malformed_record` | 7 | 7 | Six NUL-only lines and two JSON strings cut off at newline. |
| Codex `overlapping_session` | 369 | 0 | Copied ancestor headers redirected fork events to the same native Session and ordinal. |

Each row counts sources once. Ten ACP and two Codex sources had two
diagnoses before the fix. All 369 collisions were against another Codex
file at ordinal 1, including 296 fork files and 73 other rollouts. Proxy
mirrors have distinct event IDs. The 58,261 Codex matches among the
77,987 original mirrors count as expected duplication.

To check the counts, use the generation 1 `sources` diagnostics and
verify the input prefixes against `checkpoints` before replay.
The checks used the `louiselm-recall-qtzlp.13` changes over `726c5c6d`.

- A fresh private CLI index of 309 sources reproduced all 30 remaining
  gaps (exit 4) and 761 mirrors. It included all originally malformed
  sources, incomplete tails, unbound Sessions, relevant connection logs
  and five small fork/parent pairs. Matching the new binding keys to the
  original 184 missing IDs confirmed 181 repairs.
- Parsing all 2,394 Codex prefixes without storing events gave 2,394
  distinct rollout owners. In 365 files one copied header followed the
  owner and in seven files two did. Each link matched `forked_from_id`.
  Checking all 953,476 emitted events against the first header rules out native
  ordinal conflicts between these files.

## 2026-12-22 · Session variety and weight tuning

Hybrid MRR rose from **0.8846 to 0.9615** while all 13 expected Sessions
stayed in the first ten hits. The release builds used `be5cc0d7` before
and `louiselm-recall-qtzlp.6` over that commit after. Both ran
`eval --queries "$HOME/.local/state/louiselm/recall/eval-queries.json" --k 10`
with the same private scratch `--db` and an unused `--usage-db` path.

| Mode | Recall@10 before | Recall@10 after | MRR before | MRR after |
| --- | ---: | ---: | ---: | ---: |
| Keyword | 1.0000 | 1.0000 | 0.9231 | 0.9615 |
| Semantic | 0.6154 | 0.6154 | 0.4730 | 0.4764 |
| Hybrid | 1.0000 | 1.0000 | 0.8846 | 0.9615 |

### Choosing the defaults

Each row below uses the new ranking. The sweep varied BM25 column weights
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

### Sample and coverage

- Use the original private generation 1 index read-only for source selection.
  Take the Codex source at ordinal 1 of each judged Session. Among other
  Codex Sessions with one source still on disk and 1–8 user events, sort by
  Session ID and take the midpoint of each of 96 equal-count bins. Index
  those native files in scratch. Three ordinal-1 paths belonged to forks
  with copied headers. Add the three original logs after checking their
  first header. Verify all 13 judged IDs are present before scoring.
- Generation 2 held 39,851 events in 112 Sessions from 112 sources, zero
  gaps, retained sources or mirrors. All 550 user events had vectors
  across 2,754 passages. No usage index was attached. Fixed inputs below
  exercise parent links separately.
- Linux x86_64, AMD Ryzen AI 7 PRO 350 w/ Radeon 860M, 16 available CPUs,
  SQLite 3.46.1. Corpus SHA-256
  `03f7e94aa9a2bf2b6e46ef36f60572026bb7632e790de7be0843cd2215de88c7`.
  E5 revision `614241f622f53c4eeff9890bdc4f31cfecc418b3`, model and policy
  fingerprint `16b0f2a71a4a6c1194d742dc05db349f07fe7b5c147703897343fe01ba3bb9d4`.

### Acceptance evidence

| Case | Passing check and observation |
| --- | --- |
| Best event and root rotation | `rotation_precedes_paging_and_preserves_leg_ranks` kept one winner per Session and interleaved two families before the limit. |
| Ties | `ties_use_newest_then_numeric_ordinal_then_id` put missing time last, ordinal 2 before 10 and IDs in ascending order. |
| Weights | The release comparison above matched the selected sweep row. `private_search_contract`, `caller_and_own_output` and `turns_cache_scan_and_fusion` checked the reported weights and RRF calculation. |
| Explanations | The rotation test and `coverage_beats_time_and_rotation_explains_both_directions` checked untouched, promoted and delayed hits with original leg ranks. |
| Search and eval | The rotation and fusion tests covered filters, cursors, fallback, semantic and hybrid winners. `eval_counts_rotated_sessions_beyond_cutoff` found a usage-linked child at rank 3 with MRR 1/3 at both cutoffs. |
| Ancestry | `usage_links_cross_unmatched_sessions_and_cycles_terminate` collapsed a recorded alias, followed an unmatched parent, grouped siblings under an absent root and returned through a cycle. |

## 2026-12-22 · Recall storage (louiselm-recall-qtzlp.10)

**Pass 1 of 3 allowed, kept.** Sharing event bodies between the two FTS5
indexes saved **6,174,339,072 bytes (31.47%)** on the same histories.
Keyword recall@10 stayed at 10/13 (0.769231) and MRR at 0.331742.
The index now occupies 82.47% of the 16,307,360,484 source bytes.

The first profile opened the existing 19,549,327,360-byte default index
with `mode=ro&immutable=1`. Each tokenizer held 3,076,263,936 bytes of
content in addition to the events. The paired runs below used a newer
frozen input. In `docs/performance/recall-qtzlp.10/`, `dbstat.csv`
lists every table and index for all three profiles. `samples.csv` records
the individual measurements.

| SQLite allocation in bytes | Before | With external content |
| --- | ---: | ---: |
| `events` | 3,630,419,968 | 3,630,419,968 |
| `grams_content` | 3,087,167,488 | 0 |
| `words_content` | 3,087,167,488 | 0 |
| `grams_data` | 7,770,140,672 | 7,770,140,672 |
| `words_data` | 1,432,821,760 | 1,432,821,760 |
| `sqlite_schema` | 8,192 | 4,096 |
| Remaining tables, indexes and locking page | 614,486,016 | 614,486,016 |
| **Full file** | **19,622,211,584** | **13,447,872,512** |

**Why stop above half?** The two FTS data tables together occupy
9,202,962,432 bytes, already above the 8,153,680,242-byte budget.
The trigram query matches quoted sequences longer than three characters.
Removing positions would break that match. Capping indexed bodies would
lose substring hits beyond the cap. No further measured source of
redundant text justified changing those semantics or dropping citations.

### Storage comparison protocol

- Lower `bench.index_bytes` wins. Require over 5% savings and more than
  the observed baseline range, with no drop on either private metric.
  Three fresh builds of one 8,010,229-byte Codex log (534 events) had
  median 13,750,272 bytes before and 9,519,104 after, range zero for both.
  One full build per layout, no warmups. The small repeats check size
  stability. They cannot establish full-run timing variance.
- Linux x86_64, Ryzen AI 7 PRO 350, 16 CPUs, SQLite 3.46.1,
  Rust and Cargo 1.99.0. From `usage-cli`, use
  `cargo build --release --locked --bin louiselm-recall`.
  Use `d49793a0` with no initial crate edits for both builds, isolating concurrent
  parser and ranking edits. The only production change was
  `src/recall/schema.sql`, Git blob `84afb123b36f4e0e4ef73710677b6e6c7710789f`.
  The new view projects the same four weighted columns for both tokenizers.
- Inside `scripts/with-scratch`, freeze the recognized histories once under
  a private home, including a SQLite backup of OpenCode. Use identical
  paths for both runs. Run `bench --all --repeat 1` with a fresh private
  `--db`, absent `--usage-db` and no model. Use `--source codex=FILE`
  in place of `--all` for the repeats. Parallel Cargo work and cache state
  varied. Full indexing took 2,402.43 and 1,930.91 seconds respectively,
  peak RSS 418,885,632 and 397,410,304 bytes. These single runs do not establish a speedup.
- Both full runs exited 4 with partial coverage. Generation 1 had 817 gaps
  in 9,332 sources, 78,457 mirrors and no retained sources. Profile after
  the append probe with `SELECT name,pgsize FROM dbstat WHERE aggregate=1`.
  Neither file grew from the probe. Each had zero free pages and one
  4,096-byte locking page outside the B-trees.
- Delete just the synthetic probe event, checkpoint and source in scratch.
  Run `eval --queries "$HOME/.local/state/louiselm/recall/eval-queries.json" --k 10`
  with the operator's query path and the same database flags. Generation 3
  matched generation 1 in both runs, including coverage and all 1,536,887
  events, SHA-256 `35d88eac770f7838d4b864ad9fed27ef11553c7be144a7ff192b868f7c752c97`.
  Delete each database before creating the next.
- Cargo fmt, locked all-feature Clippy (all targets, warnings denied),
  tests and rustdoc (no deps, warnings denied) passed before (73 tests),
  after (74) and on `0a81f21c` with the change (82).
  `one_body_serves_both_search_indexes` went from three copies to one.
  The freshness suite checked source edits, retained redaction and forget.

## 2026-12-22 · Keyword first page (louiselm-recall-qtzlp.11)

### Search profile

The slowest query matched 43,987 word rows and 44,233 trigram rows.
Computing their snippets took about 10.5 seconds. The whole ranking
without snippets, including Session variety, took 381 ms.

| Built-in query | Words | Grams | Score | Filter | Order | Rotate | Metadata |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| acp-proxy | 2.8 / 13.8 / 949.0 | 17.9 / 23.6 / 1895.8 | 42.2 | 61.0 | 73.4 | 96.3 | 5.3 |
| session/update | 10.8 / 22.2 / 289.1 | 35.3 / 78.7 / 587.7 | 95.8 | 103.7 | 109.5 | 113.8 | 4.8 |
| neovim | 1.0 / 30.4 / 3197.3 | 11.3 / 53.5 / 7381.1 | 129.2 | 225.6 | 277.0 | 380.6 | 4.4 |
| redaction | 0.4 / 6.7 / 413.8 | 122.2 / 238.7 / 1185.5 | 248.2 | 258.1 | 259.3 | 274.0 | 4.7 |
| louiselm-recall | 1.1 / 2.5 / 34.4 | 40.6 / 80.1 / 142.9 | 81.1 | 88.9 | 90.2 | 98.2 | 4.6 |

All figures are milliseconds. Each tokenizer shows MATCH count, then
materialization with BM25, then with BM25 and snippet. Score through
Rotate are cumulative probes of both legs with excerpts replaced by NULL.
Count the ranked rows, materialized filtered joins and ordered events
separately, then fetch the rotated page with LIMIT 21. These independent
SQL probes ran once each after the baseline. Plans and cache state can
differ, so use them for attribution only. Metadata is the median of four
in-process observations including freshness and coverage. See
`recall-qtzlp.11/stages.csv` for counts and `recall-qtzlp.11/plan.txt` for
EXPLAIN QUERY PLAN. Both FTS scans use MATCH, followed by indexed joins
and temporary B-trees for grouping, ordering and rotation.

### Search comparison protocol

- Lower first-page keyword p95 wins. Allow 3 passes. Require a gain
  above both 5% and the previous slowest query's four-sample range
  (initially 563.16 ms), unchanged private quality and no higher peak RSS.
  Four repetitions give a noise check, with limited precision in the tail.
- Export clean `usage-cli` and `rust-toolchain.toml` from `8379381f`,
  including Session variety, into `scripts/with-scratch`. Isolate search
  changes from concurrent indexer work. Linux x86_64, Ryzen AI 7 PRO 350,
  16 CPUs, Rust/Cargo 1.99.0, system SQLite 3.46.1.
  Use `cargo build --release --locked --bin louiselm-recall`.
- Run `index --all` once with a fresh private `--db`, missing `--usage-db`
  and no model. Exit 4, generation 1, 14,413,230,080 bytes, 1,606,496
  events, 10,613 sources, 30 gaps, 80,122 mirrors, zero retained. Corpus
  SHA-256 `634d7ed27dea982a8930aa0f49e6f6c52c636ed1f931df940a9e08cc516c28b0`.
- Replay the search portion of `bench --all --repeat 4` in scratch.
  In `measure::bench` replace exclusive creation and import with read-only
  `open_index` and omit the append probe. Keep the workload, open
  transaction, `latency` loop and nearest ranks. Record metadata elapsed
  inside the timer and compare serialized page digests outside it. All five
  fixture pages matched stock CLI keyword search with `--include-self`.
  No warmup or cache flush. Each run includes all 20 pages in built-in order.
  Check `ps` before each timing sample and poll during runs every 250 ms.
  Discard overlapping runs. No retained sample overlapped a detected
  Recall index or bench process.
- Run `eval --queries "$HOME/.local/state/louiselm/recall/eval-queries.json" --k 10`
  against the same snapshot. Compare scores and, privately, the ordered
  event and Session IDs consumed by each judgment. Semantic and hybrid
  were unavailable on this keyword index.

### Pass 1 · Defer snippets to rendering

Carry each term's winning tokenizer through ranking. Replay only those
matches by rowid for rendered rows, preserving the minimum excerpt across
terms. The three changed blobs over the pin, in `src/recall`, are
`keyword.rs` (`9054eb24`), `query.rs` (`48a1d4b9`) and `ranking.sql`
(`420aa3d9`). See `recall-qtzlp.11/samples.csv` for raw milliseconds.

| Build | p50 | p95 | Median | Min–max | Peak RSS bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| base | 1663.04 | 11101.01 | 1673.95 | 180.13–11335.56 | 45,158,400 |
| one | 260.57 | 893.01 | 285.59 | 117.25–1097.91 | 44,867,584 |

Keep the 92.0% p95 reduction. All 20 pages matched byte for byte.
Both private runs found 12 of 13 at ten (0.923077), MRR 0.402137,
with identical ordered IDs in all 13 evaluations. An overlapping eval
was discarded and repeated without collecting timing data.
Cargo fmt, locked all-target Clippy and rustdoc with warnings denied,
and locked all-feature tests passed before (82) and after (83).
The new characterization passed on both paths for word/trigram ties,
quoted terms, multi-term excerpts and Unicode cursor continuation.

### Repeat and observed floor

The first five candidate pages included both of its slowest samples.
Repeat both builds with `--repeat 6`, allowing two complete warmup rounds
before the same four measured rounds. The CSV keeps all six rounds for
`warmbase` and `warmone`. The process guard discarded two interrupted
attempts. All 30 pages per completed run matched the originals.

| Warm build | p50 | p95 | Median | Min–max | Peak RSS bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| warmbase | 2253.20 | 15234.48 | 2390.80 | 199.05–15494.08 | 52,641,792 |
| warmone | 242.46 | 804.27 | 247.87 | 107.44–874.25 | 44,707,840 |

**Stop after 1 of 3 passes.** The lowest observed p95 was 804.27 ms,
above 300 ms. The fastest `neovim` page still took 375.54 ms. Its
498.71 ms warm range exceeds even the entire 155 ms between filtering
and rotation in the profile. Other builds were active on this host.
The repeat supports the large gain from deferred snippets but cannot
resolve a smaller improvement to ranking.

Next, measure on a quieter host. For the 42,185 filtered events, test
selecting the unique minimum position per Session with GROUP BY before
rotation in `ranking.sql`. Check that the winner carries its original
leg ranks and all cursor pages keep their order (louiselm-recall-qtzlp.15).

## 2026-12-23 · Append to first hit (louiselm-recall-qtzlp.12)

**Keep pass 1 of 3 and stop.** A fresh `bench --all --repeat 1` found
the exact appended event first in 179.01 ms, below 2,000 ms. On the
same real index, median time fell 99.0% (7,567.29 ms). The private
scores held. Raw measurements are in `recall-qtzlp.12/samples.csv`
and `recall-qtzlp.12/eval.csv`.

| Run | Refresh ms | Search ms | Total ms | Total min–max ms |
| --- | ---: | ---: | ---: | ---: |
| Fresh baseline | 9,959.55 | 45.90 | 10,005.45 | One run |
| Baseline replay | 7,570.45 | 74.14 | 7,644.59 | 7,622.68–7,804.40 |
| Pass 1 replay | 39.27 | 38.03 | 77.30 | 75.01–126.42 |
| Fresh pass 1 | 140.56 | 38.45 | 179.01 | One run |

`new_line_refresh_ms` covers the write through commit.
`new_line_search_ms` covers metadata through checking the first
keyword hit. `new_line_ms` is their sum. Replay columns show
independent medians. Require a median reduction above both 5% and
the baseline range of 181.72 ms, all candidate totals below 2,000 ms,
unchanged quality and no resource regression on the matched workload.

The probe already refreshes one explicit source. Rebuilding every
mirror took a median 7,520.87 ms inside refresh. Pass 1 recomputes
occurrences on both sides for each affected native ID using the
existing index. The median fell to 0.19 ms for mirror work. The probe
has no native counterpart. Its initial import still rebuilds all
mirrors, outside the append timer, as do replacements, changes to
redaction rules and forget. A large Session can cost more to refresh.

### Reproduction and checks

- Archive the clean `usage-cli` and `rust-toolchain.toml` at `78e445f0`
  inside `scripts/with-scratch`. Both builds include the timing split
  in `measure.rs` (blob `bd291ab8`). Pass 1 changes `index.rs`
  (`d10461ed`), `mirrors.sql` (`a9d90237`) and `forget.rs` (`3fed6cff`).
  Use `cargo build --release --locked --bin louiselm-recall` on Linux
  x86_64, Ryzen AI 7 PRO 350, 16 CPUs, Rust/Cargo 1.99.0, SQLite 3.46.1.
- Check `ps -eo pid,comm,args` before each sample and poll at 250 ms
  intervals during it. Wait out other Recall index or bench processes.
  No retained timing overlapped a detected run. No warmup or cache
  flush. Other host load varied. Check the six-event fixture first.
- Run the built-in workload with a fresh private `--db`, absent
  `--usage-db` and no model. Both full runs exited 4 with 30 gaps in
  10,627 sources. Keep only one full database at a time. Live inputs
  grew by 216 events between imports. Treat these runs as independent
  confirmations. Whole-process peak RSS rose from 400.75 to 421.93 MB
  on the different inputs.
- For comparison replay the append portion three times per build on
  the first database. In scratch only, reopen it with `open_index`
  and `synchronous=EXTRA`, skip creation, bulk import and the search
  workload, and time mirror SQL with `Instant`. Run the same `freshness`
  function. After each probe remove just its synthetic event, checkpoint
  and source. Median process peak RSS was 23.81 then 23.77 MB, with
  overlapping ranges. Three samples resolve only large changes.
- Use `eval --queries "$HOME/.local/state/louiselm/recall/eval-queries.json" --k 10`
  for scores only. Discard two attempts that overlapped another bench
  and collect untimed scores separately. Generations 9 and 15 matched
  the first import's fingerprint, 1,608,567 events and 80,444 mirrors.
  Both and the fresh confirmation scored 12/13 at ten, MRR 0.401282.
  Semantic and hybrid were unavailable.
- The CLI test caught missing phase timings. A new freshness test
  caught deletion of an unrelated mirror, then verified repeated
  occurrences and streamed edits against rebuild. Existing prefix,
  torn-tail and split-secret tests passed. After formatting the new
  test, Cargo fmt, locked all-target Clippy and rustdoc with warnings
  denied, and locked all-feature tests passed (83 before, 84 after).

## 2026-12-22–23 · Full indexing (louiselm-recall-qtzlp.9)

**The fastest complete trial took 33 min 18 s, 6.66× the five-minute
target.** It used more memory and disk and missed the repeated sample
threshold. Both candidates were reverted. The retained build took
39 min 48 s on the frozen histories. Neither time is a lower bound.

The baseline was a clean archive of `8379381f`, including the fork parser
and shared bodies. Both candidates used that revision to isolate concurrent
search and append edits. The budget was 3 passes with one change each.
To keep a change, require a reduction in median `bench.full_index_ms`
above both 5% and the 36.79 ms baseline range (0.673%) on the repeated sample, plus full
confirmation, equal corpus and coverage, no private score loss and
no resource regression. Raw measurements are in
`docs/performance/recall-qtzlp.9/samples.csv` and `profile.csv`.

- Linux x86_64, Ryzen AI 7 PRO 350, 16 CPUs, SQLite 3.46.1, Rust and
  Cargo 1.99.0. In usage-cli run
  `cargo build --release --locked --bin louiselm-recall`.
  Inside `scripts/with-scratch` freeze recognized histories once under
  a private HOME, including a read-only SQLite backup of OpenCode.
  Keep discovery paths fixed. Use `bench --all --repeat 1` with a fresh
  private `--db`, absent `--usage-db`, built-in queries and no model.
  Check `ps -eo pid,comm,args` before each run and poll every second.
  Wait out other louiselm-recall index/bench processes and discard
  overlaps. Other host load and filesystem caches were uncontrolled.
- One full run each for the baseline and pass 2. For three repeats
  replace `--all` with 24 `--source codex=FILE` arguments, midpoints
  of equal-count bins sorted by size then path under .codex/sessions
  (94,081,147 bytes). No discarded warmup runs. The baseline profiler ran first
  on the subset. A fixture smoke test verified six events, the recorded
  fixture hash and the removal of the synthetic append probe.
- After each full run delete only the synthetic probe event, checkpoint
  and source from scratch. Require generation 3 to match generation 1
  in coverage and SHA-256 before accepting
  `eval --queries "$HOME/.local/state/louiselm/recall/eval-queries.json" --k 10`
  using the operator's query path. Discard each database before the next.

A scratch build timed the first import with `Instant` around `Refresh::read`,
the event redaction loop, `publish` and `changed`. Of 5,514 ms, `publish` took
4,527 ms (82%), reading took 247 ms, redaction 600 ms and mirror refresh
15 ms. The writer already uses one transaction. Skipping native mirrors
would lose physical citations. Even eliminating read and redaction on this
sample would leave the bulk of the time in the writer.

| Pass | Lever against 8379381f | Subset median ms | Min–max ms | Delta | Decision |
| --- | --- | ---: | ---: | ---: | --- |
| Base | Per-event insert triggers | 5,469.46 | 5,452.92–5,489.71 | — | Reference |
| 1 | Defer both FTS indexes to one rebuild each | 7,468.91 | 7,128.03–9,225.82 | +36.6% | Reject |
| 2 | Raise trigram automerge from 4 to 8 | 5,934.15 | 5,372.82–6,383.41 | +8.5% | Reject |

Pass 1 disabled triggers on the connection only during import with no
prior sources, restored them and reused the redaction rebuild before
commit. Clippy flagged `refresh` at 107 lines. Extracting `import_sources`
kept trigger restoration on import errors. The tested `index.rs` blob was
`d0fd811b304a1dadfccf84df9f7a1f87d5919db0`. All three runs were slower,
with a wide range. The 8,285 events matched. Restored the baseline byte
for byte before continuing.

Pass 2 targeted repeated segment merges in the largest table, `grams_data`
(7.77 GB in the storage profile). Add only
`INSERT INTO grams(grams,rank) VALUES('automerge',8);` after creating
`grams` in `schema.sql` (blob `f3b7046dd45be5f67069b6c4f3e2958cc1d9ba2e`).
The full comparison tests whether the effect changes with more segments.

| Full run | Index ms | File bytes | Peak RSS bytes | Recall@10 | MRR |
| --- | ---: | ---: | ---: | ---: | ---: |
| Base | 2,388,197.65 | 14,392,684,544 | 408,305,664 | 12/13 | 0.402137 |
| Pass 2 | 1,998,306.03 | 14,405,091,328 | 434,999,296 | 12/13 | 0.402137 |

Both indexed 1,606,394 events from 16,354,644,868 input bytes with
SHA-256 `91102778431e416fc3a357cc8173a127604e118d7cf1813b73fb1684adf0cf12`.
Both exited 4 with partial coverage, 30 gaps in 10,613 sources, 80,117
mirrors and zero retained sources. Both private keyword evaluations
exited 0. Semantic and hybrid reported `model_unavailable`.

**Stop after 2 of 3 passes.** Neither passed both thresholds and the
resource checks. Pass 2 took 16.3% less time in the single full pair
but added 12,406,784 file bytes and 26,693,632 peak RSS bytes. The
subset median went the other way and its range widened to 1,011 ms.
Full-run variance is unknown. Use the CLI's monotonic interval for
indexing, as wall time jumped during the baseline. The process guard
discarded interrupted attempts, including those interrupted at eval.
No third pass or retained code change. Original-to-final delta is zero
by byte comparison of the restored code. All scratch copies were removed.

The [campaign record](recall-qtzlp.9/README.md) lists gates and artifacts.
Follow-up `louiselm-recall-qtzlp.16` separates word, trigram and other
write costs at full scale.

## 2026-12-23 · Full meaning search and keyword-first picker (louiselm-recall-qtzlp.14)

**Show keywords first.** On the six-event E5 fixture, median time from
an edit to the first hit fell from 1,551 to 160 ms including debounce.
Preview followed at 164 ms and hybrid at 1,645 ms. Moving the selection,
editing or closing cancels reranking. A failed refinement leaves the
keyword page usable. These fixture times isolate model startup.

A fresh scratch `bench --all --repeat 4` on 72e09866 indexed 1,611,026
events in 15,078.49 s including embedding. It covered all 89,017 eligible
turns. The 30 gaps in 10,649 sources explain exit 4. Usage was detached.
Warm latencies cover 20 searches per mode with E5 already loaded.
Private `eval --k 10` used 13 queries and the same corpus after removing
the synthetic append probe. Hybrid used the default semantic weight 0.15.

| Mode | Warm p50 / p95 (ms) | Recall@10 | MRR |
| --- | ---: | ---: | ---: |
| Keyword | 291.04 / 1,093.53 | 12/13 | 0.401282 |
| Hybrid | 1,249.87 / 1,673.97 | 12/13 | 0.388462 |
| Semantic | 586.87 / 601.35 | 4/13 | 0.128331 |

Hybrid added no top-ten recall on this small set and lowered MRR by
0.01282. All three p95s exceeded 300 ms. The append took 4,141 ms
including 4,096 ms of refresh. Peak RSS was 1,485,553,664 bytes.

**Keep paired turns.** A size-stratified sample of 368 turns from the
operator's earlier snapshot produced 642 passages at 14.54 passages/s.
At that rate even one passage per physical event would take 30.8 hours.
The sample projected 2 h 58 min and 238 MB for 88,988 eligible turns.
Keep the existing redacted user message, paired replies and short header
with all overlapping tokenizer-checked chunks. The full scratch corpus
averaged 2.15 passages per turn versus 1.74 in the sample.

A separate `index --vectors` on that scratch corpus took **11,603.89 s**
(3 h 13 min) for 191,618 passages, 294,325,248 bytes of flat vectors
across 2,692 shards. SQLite occupied 14,494,539,776 bytes at bench time.
Repetition took 12.18 s, recomputed zero turns and preserved generation 3.
See the [campaign record and raw aggregates](recall-qtzlp.14/README.md).

The operator snapshot remains keyword-only. Its E5 sidecar was absent.
Operator catch-up and measurements on that snapshot are tracked in
louiselm-recall-qtzlp.21 pending authorization for the additional file.

## 2026-12-24 · Native history reference (louiselm-recall-qtzlp.20)

**Importing 10.44 GB took ctx 3 min 35 s and Recall 24 min 49 s.**
ctx used 12.45× the peak memory and 14.65% fewer index bytes. This is one
pair of full runs with different record policies. It cannot isolate the cost
of Tantivy versus FTS5 or estimate run-to-run variance. Recall here predates
the 4,096-byte trigram cutoff in `bebf764f`.

| Keyword measurement | ctx 2.7.1 | Recall edd4245e |
| --- | ---: | ---: |
| Full import, ms | 215,040.376 | 1,488,905.112 |
| Lexical index, bytes | 9,561,103,474 | 11,202,818,048 |
| Import peak RSS, bytes | 4,577,210,368 | 367,521,792 |
| Indexed Sessions | 2,495 | 2,495 |
| Documents / events | 981,907 | 985,066 |
| Search median across 20 calls, ms | 65.11 | 147.55 |
| Search p95, nearest rank, ms | 135.87 | 282.69 |

Each cell below gives the median and all four CLI samples in milliseconds.
Q1–Q5 follow the [built-in order](#how-to-compare-runs). A fresh process
served each first page, including sandbox startup, opening the index and
rendering JSON. Four ordered passes, no discarded warmup or cache flush.

| Query | ctx median (passes 1–4) | Recall median (passes 1–4) |
| --- | --- | --- |
| Q1 | 67.9315 (228.762, 70.480, 64.794, 65.383) | 92.864 (169.645, 88.766, 92.612, 93.116) |
| Q2 | 81.6745 (135.872, 82.691, 80.117, 80.658) | 119.394 (175.448, 119.597, 117.668, 119.191) |
| Q3 | 59.721 (86.640, 60.602, 56.579, 58.840) | 281.113 (371.089, 282.687, 277.295, 279.539) |
| Q4 | 51.6425 (74.683, 51.304, 48.431, 51.981) | 222.2145 (237.466, 218.427, 221.876, 222.553) |
| Q5 | 63.085 (83.273, 60.595, 64.838, 61.332) | 92.147 (125.458, 92.317, 90.485, 91.977) |

### What the indexes contain

- ctx exited 0 with 1,624,219 ignored records. It rejected 8,947
  records across 699 sources. Its lexical projection includes messages,
  Codex reasoning summaries, calls and tool output. A Codex terminal result
  can combine invocation and output. Encrypted reasoning without readable
  text and private Claude thinking are skipped. See the pinned ctx
  `docs/search.md`, Codex `nativepath/rows.rs` and Claude
  `nativepath/record.rs`. ctx preserves transcript content without
  Recall's redaction. Its entire data root occupied 9,561,158,470 file
  bytes, including the `search/lexical` tree reported above.
- Recall exited 4 with malformed records in seven Codex files. Its redacted
  events comprised 83,350 user and 66,820 Agent messages, 250,275 thoughts
  (including Claude thinking and Codex summaries), 295,253 calls and
  289,368 outputs. See `usage-cli/src/recall/native.rs`. Both word and
  trigram indexes covered all event lengths. The measured database had no usage
  attachment or proxy mirrors. The rejection and gap counts use
  different definitions.

### Keyword retrieval quality

| Private set | ctx recall@10 | Recall recall@10 | ctx MRR@200 | Recall MRR@200 |
| --- | ---: | ---: | ---: | ---: |
| Keyword | 12/13 | 13/13 | 0.685814 | 0.657051 |
| Natural language (.22) | 0/12 | 0/12 | 0 | 0.003255 |

Each question had one expected Session. All 25 IDs were already native.
A read-only immutable lookup of operator generation 1 confirmed each
`events.session` and `events.native` pair. Joining `mirrors.canonical`
to its proxy confirmed the same native ID for all 13 keyword and eight
natural questions. The four without proxy mirrors stayed in the sample.
`ctx locate session` and Recall SQL confirmed all targets in both indexes.

For each set, take the first matching rank through 200, scoring a miss
as zero. Run both keyword searches with `--limit 200`, matching
ctx `provider` plus `provider_session_id` and Recall `--fields session_id`.
ctx caps the CLI at 200. It reached its lexical work limit on
natural questions 7, 8 and 12. These scores describe returned results.
Recall's separate `eval --queries FILE --k 10` over the full ranking
gave MRR 0.657051 and 0.003838 respectively, with the same recall@10
and corpus SHA-256
`49b3fac4e100ac74d5c51faeee162c06e692a3828ba369e4ab3627c6f6a1d2c1`.

| Set in file order | First matching ranks (0 means absent through 200) |
| --- | --- |
| ctx keyword | 8, 5, 4, 1, 3, 1, 1, 1, 1, 1, 1, 138, 1 |
| Recall keyword | 8, 4, 2, 1, 1, 2, 2, 2, 1, 1, 1, 6, 1 |
| ctx natural | All 12 absent |
| Recall natural | 96, 188, 0, 0, 0, 0, 0, 0, 183, 0, 56, 0 |

### Reproduction and exclusions

- Debian 13 x86_64, Ryzen AI 7 PRO 350, 16 CPUs, SQLite 3.46.1. Freeze only regular
  JSONL files under `.codex/sessions` (2,429 files, 10,291,083,995 bytes)
  then `.claude/projects` (70 files, 147,950,175 bytes). Within each tree
  use Python path order. Hash each home-relative UTF-8 path, NUL, unsigned
  64-bit big-endian size and bytes into one SHA-256 stream.
  `e173026c493f15f3a346611f5ad5bfde64e7d6614679ab352492dc4e0c153306`.
  ctx certified and Recall checkpoints summed to 10,439,034,170 bytes each.
- Clone `https://github.com/ctxrs/ctx.git` at
  `ba0052855d72cfc4b4496ad3c39ca0767c2ab98b` in empty private scratch.
  Build inside Bubblewrap with Rust 1.97.1 and private Cargo home using
  `cargo build --release --locked -p ctx --bin ctx -j 3`. Run with
  `CTX_DATA_ROOT=/private/ctx-data`, manual indexing, Blame disabled,
  automatic upgrades off. Use `ctx import --all --no-blame --format json`
  and `ctx search --format json --backend lexical --refresh off --include-current-session --limit 20 -- QUERY`.
  The manual import starts a finite worker. Semantic indexing requires
  a separate opt-in and was disabled. Neither tool built vectors.
- From the clean `edd4245e` archive in `usage-cli`, Rust 1.99.0,
  `cargo build --release --locked --bin louiselm-recall -j 2`.
  Use `--db /private/index.sqlite3 --usage-db /private/absent` with
  `index --source codex=/private/.codex/sessions --source claude=/private/.claude/projects`
  and `search --mode keyword --include-self --limit 20 -- QUERY`.
  Both binaries first retrieved both providers in a two-Session fixture.
- Use `scripts/with-scratch` and run each CLI in offline Bubblewrap with
  a fresh private home at `/private`, clear environment, private XDG
  directories and read-only input mounts. Remove ctx data before Recall.
  Measure process lifetime on the monotonic clock and largest single-process
  peak RSS using Linux wait4 and descendant VmHWM, including the ctx worker.
  Check `ps` before, every 200 ms during and after each sample for other
  Recall, ctx, cass, benchmark or embedding jobs. Host load otherwise varied.
- The 2026-12-23 18:05–20:52 CET suspension overlapped **zero** .20 samples.
  Both measured runs started after midnight CET. Reject a change above 1 ms
  in boottime minus monotonic time. Discarded four ctx imports flagged by
  the process guard, stopped a fifth partial retry and rebuilt from empty.
  A trace caught an exited ctx worker during teardown. Excluding zombies
  retained the check for active jobs. No detected overlap or suspension
  in retained samples. Reference only, zero optimization passes.

## 2026-12-24 · cass on the frozen native histories (louiselm-recall-qtzlp.23)

**cass built its keyword index in 5 min 3 s. Its median first page took
471 ms**, slower than both other CLIs. MiniLM added **9 h 38 min 18 s**
and found two natural-language targets in the first ten hits. This run
cannot isolate model cost. cass embedded passages from the message archive,
including tool output. Recall embeds selected turns, and the same-input
Recall and ctx runs above used keywords only.

### Indexing the same 10,439,034,170 bytes

| Measurement | cass 0.12.0 | ctx 2.7.1 | Recall edd4245e |
| --- | ---: | ---: | ---: |
| Full keyword import, ms | 302,687.038 | 215,040.376 | 1,488,905.112 |
| Import peak RSS, bytes | 9,035,018,240 | 4,577,210,368 | 367,521,792 |
| Lexical index, bytes | 4,218,576,991 | 9,561,103,474 | 11,202,818,048 |
| Whole keyword data directory, bytes | 11,497,002,448 | 9,561,158,470 | 11,202,818,048 |
| Indexed Sessions | 2,495 | 2,495 | 2,495 |
| Messages / documents / events | 887,558 | 981,907 | 985,066 |
| Separate MiniLM backfill, ms | 34,697,777.338 | — | — |
| Backfill peak RSS, bytes | 3,365,441,536 | — | — |
| Vector directory, bytes | 3,550,121,041 | — | — |

The cass Quill directory alone excludes the 4,260,347,904-byte archive,
3,017,178,894-byte raw mirror and bookkeeping. Recall stores events and
both FTS indexes in one database. Compare whole stores for disk planning.
A second clean cass import for the embedding repeat took 418,863.553 ms
with 5,762,260,992 bytes peak RSS. The same Session and message counts
recurred. Its final data root occupied 15,138,472,648 bytes including
91,336,108 model bytes. The vector directory includes the 1,639,610,688-byte
published file, serving data and replay cache. Sizes sum regular file lengths.

Both cass archives contain 2,425 Codex and 70 Claude source paths. Four
Codex files produced no conversation. Seven partially indexed files reported
malformed JSON lines. A synthetic marker check of the archive found Codex
calls, tool output and plaintext reasoning events, but no summary-only or
encrypted reasoning payloads. Claude tool use and results survived, private
thinking did not. The archive had 554,712 Agent, 20,685 user, 16,293 developer
and 295,868 tool messages. For messages over 2,000 characters, cass samples
up to eight 510-character windows including both ends before canonicalization
(`src/search/canonicalize.rs` in cass). The final manifest covered 887,558
parents with 1,840,446 passages of 384 dimensions.

### First page in a fresh process

Follow .20 above for Q1–Q5, four ordered passes per mode, no warmup,
20 hits, process wall time including sandbox startup and JSON. Each cell
is a median in ms except the last column, which uses nearest rank.

| CLI and mode | Q1 | Q2 | Q3 | Q4 | Q5 | All 20 | p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ctx lexical | 67.9315 | 81.6745 | 59.721 | 51.6425 | 63.085 | 65.11 | 135.87 |
| Recall keyword | 92.864 | 119.394 | 281.113 | 222.2145 | 92.147 | 147.55 | 282.69 |
| cass lexical | 520.6585 | 483.8345 | 459.556 | 446.047 | 430.3065 | 470.8215 | 524.905 |
| cass semantic | 1753.4835 | 1693.9145 | 1685.332 | 1708.5355 | 1716.9385 | 1701.9325 | 1829.131 |
| cass hybrid | 2277.683 | 2242.071 | 2219.4595 | 2226.1905 | 2178.1455 | 2225.324 | 2283.506 |

Raw cass samples in ms, Q1–Q5 in each row.

| Pass | Lexical | Semantic | Hybrid |
| --- | --- | --- | --- |
| 1 | 525.97, 477.797, 455.266, 444.801, 429.148 | 1990.521, 1708.746, 1673.603, 1692.737, 1733.969 | 2308.699, 2263.771, 2214.408, 2249.545, 2181.606 |
| 2 | 505.625, 489.404, 495.997, 486.258, 436.335 | 1800.749, 1688.738, 1678.893, 1725.243, 1829.131 | 2271.86, 2258.005, 2211.434, 2228.537, 2161.572 |
| 3 | 524.905, 481.991, 463.846, 426.084, 430.671 | 1703.957, 1699.091, 1691.771, 1713.061, 1697.614 | 2266.44, 2215.61, 2240.56, 2223.791, 2180.225 |
| 4 | 516.412, 485.678, 446.11, 447.293, 429.942 | 1706.218, 1687.793, 1692.068, 1704.01, 1699.908 | 2283.506, 2226.137, 2224.511, 2223.844, 2176.066 |

### Retrieval against the private judgments

| Mode | Keyword recall@10 | MRR@200 | Natural recall@10 | MRR@200 |
| --- | ---: | ---: | ---: | ---: |
| ctx lexical | 12/13 | 0.685814 | 0/12 | 0 |
| Recall keyword | 13/13 | 0.657051 | 0/12 | 0.003255 |
| cass lexical | 12/13 | 0.588874 | 0/12 | 0 |
| cass semantic | 4/13 | 0.175931 | 2/12 | 0.142639 |
| cass hybrid | 12/13 | 0.589234 | 2/12 | 0.078536 |

Use .20's 25 native IDs, including the four without proxy mirrors. Each
provider and ID suffix selected exactly one frozen file present in both
archives. Match the first hit with that provider and source path in returned
order, retaining repeated hits. Zero means absent through 200 or an error.
Natural case 3 exceeded Quill's glob expansion limit in lexical and hybrid
search (exit 9). Count both as misses with the original question unchanged.
A repeat with `--robot-meta` reproduced every rank and both errors. All
successful replies reported the requested mode and no timeout.

| Mode | Keyword ranks in file order | Natural ranks in file order |
| --- | --- | --- |
| lexical | 16, 4, 2, 1, 5, 6, 7, 1, 1, 1, 1, 3, 1 | 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 |
| semantic | 21, 95, 0, 19, 0, 175, 67, 4, 1, 3, 15, 2, 176 | 17, 2, 149, 37, 0, 1, 0, 27, 94, 0, 14, 0 |
| hybrid | 31, 9, 4, 3, 10, 1, 2, 1, 1, 1, 1, 3, 1 | 18, 4, 0, 37, 0, 2, 0, 27, 97, 0, 16, 0 |

### Reproduction and rejected runs

- Reference only, zero optimization passes. Use the same host as .20.
  Copy the frozen trees into a separate `scripts/with-scratch` root.
  Confirm the 2,429 and 70 files and the path, length and content SHA-256
  `e173026c493f15f3a346611f5ad5bfde64e7d6614679ab352492dc4e0c153306`.
- Shallow clone `https://github.com/Dicklesworthstone/coding_agent_session_search.git`
  at `a53c2b821342e160d1432a9a097cb019d3ecc54c`. Use Bubblewrap, private
  Cargo home, Rust nightly-2026-08-31 and default features. Run
  `cargo fetch --locked --target x86_64-unknown-linux-gnu`, then offline
  `CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 cargo build --offline --locked --release --bin cass -j 4`.
  Network access covered only clone, dependency fetch and downloading the
  five pinned MiniLM files from `sentence-transformers/all-MiniLM-L6-v2`
  revision `c9745ed1d9f207416be6d2e6f8de32d1f16199bf`. Check all five hashes.
- Run each CLI with Bubblewrap `--unshare-all --new-session --die-with-parent --clearenv`,
  private HOME and XDG directories under `/private`, read-only history mounts
  in their native locations and `--data-dir /private/data`. Disable refresh
  and updates with `CASS_AUTO_REFRESH=0 CASS_SKIP_UPDATE=1`. No daemon or watcher.
  Discard the default import (exit 9, one 175,493,002-byte Codex file over
  100 MiB). Set `CASS_CODEX_MAX_SOURCE_BYTES=209715200` and rerun
  `cass index --full --json --no-progress-events` from empty. Discard one
  successful attempt that measured only the wrapper's memory and repeat.
- Run `cass search --no-maintenance --mode MODE --fields minimal --json --limit N -- QUERY`
  with N=20 for timing and 200 for quality. Run lexical before model install.
  Use `cass models install --yes --model minilm --from-file /model` and
  `cass models verify --model minilm --json`. Discard the first embedding
  run after the process guard flagged three other PIDs during the second
  invocation. Their activity could not be verified after exit.
- Rebuild from empty and repeat `cass models backfill --tier quality --embedder minilm --max-batches 12 --json`
  to publication. Sum ten foreground calls including model reloads and
  checkpoint writes, excluding backup copies between calls. Nine calls
  completed 12 batches each and the last completed six. Raw ms in order
  2973216.435, 2820715.236, 2261834.996, 4137664.033, 4265930.068,
  4229022.191, 4268850.815, 4209073.034, 3785829.424, 1745641.106.
- Start only after .20 finished at 01:10 CET on December 24. The December 23
  18:05–20:52 CET suspension intersected **zero cass samples**. Check
  `ps` before, during (160 ms sleeps between scans) and after each sample.
  Reject competing Recall, ctx, cass or embedding work and changes above
  1 ms in boottime minus monotonic time. The retained import had 1,751
  checks and the ten embedding calls had 182,268, all clear. Use monotonic
  elapsed time and the highest observed single-process Linux VmHWM or
  wait4 RSS. Short peaks between polls may be missed. Other host activity
  and filesystem caches varied.

## 2026-12-25 · Natural-language questions and E5 weights (louiselm-recall-qtzlp.22)

**Recommendation for .21 — keep the operator index keyword-only.**
The default hybrid share of 0.15 found zero additional Sessions in the
top ten and lowered keyword-set MRR. No tested share beat 12/25 combined
hits. If hybrid is enabled separately, use **0.05** to preserve every
keyword-set rank. Its improvement on natural questions was only 0.000034
MRR, all below the cutoff. The strongest case for E5 here is an explicit
semantic search for a paraphrase. It placed natural cases 1, 3 and 6 at
ranks 8, 4 and 1. All four French cases remained outside the top ten.

### Session retrieval

Numeric rows give the semantic share of hybrid reciprocal rank fusion.
Each question has one judged Session. Recall@10 counts hits and MRR uses
the full ranking. The 13 issue-title queries and 12 new paraphrases cover
disjoint Sessions. The new set has eight English and four French questions.
Each target was checked against a Bead and an answering Agent event
in Recall before scoring. The judgments await operator review.
Other Sessions may also answer a question.

| Mode or share | Keyword recall@10 | Keyword MRR | Natural recall@10 | Natural MRR |
| --- | ---: | ---: | ---: | ---: |
| Keyword | 12/13 | 0.401282 | 0/12 | 0.003167 |
| 0.05 | 12/13 | 0.401282 | 0/12 | 0.003201 |
| 0.15 | 12/13 | 0.388462 | 0/12 | 0.003618 |
| 0.25 | 12/13 | 0.387546 | 0/12 | 0.004526 |
| 0.35 | 12/13 | 0.387546 | 0/12 | 0.007113 |
| 0.45 | 11/13 | 0.374241 | 0/12 | 0.019232 |
| 0.46 | 11/13 | 0.373155 | 0/12 | 0.021532 |
| 0.47 | 11/13 | 0.367473 | 1/12 | 0.024638 |
| 0.48 | 10/13 | 0.363148 | 1/12 | 0.027374 |
| 0.49 | 10/13 | 0.330259 | 2/12 | 0.035579 |
| 0.50 | 10/13 | 0.270166 | 2/12 | 0.049424 |
| 0.51 | 10/13 | 0.219429 | 2/12 | 0.056719 |
| 0.52 | 8/13 | 0.187261 | 2/12 | 0.061966 |
| 0.53 | 6/13 | 0.179411 | 2/12 | 0.063795 |
| 0.54 | 7/13 | 0.179395 | 2/12 | 0.065081 |
| 0.55 | 5/13 | 0.175018 | 3/12 | 0.080890 |
| 0.65 | 5/13 | 0.147102 | 3/12 | 0.085486 |
| 0.75 | 4/13 | 0.136218 | 3/12 | 0.127922 |
| 0.85 | 4/13 | 0.131840 | 3/12 | 0.128380 |
| 0.95 | 4/13 | 0.129054 | 3/12 | 0.128978 |
| Semantic | 4/13 | 0.128331 | 3/12 | 0.129025 |

The first natural hit in the sweep was case 6 at 0.47, costing keyword
case 1. At 0.49 natural case 3 entered and keyword case 2 dropped out.
At 0.55 the third natural hit cost another five keyword hits relative to
0.49. Treat the sweep as tuning on a small sample. No production weight
or operator setting changed.

### Reproduction

- Use the installed schema 2 CLI (SHA-256
  `4aadd7c47679c99ffc92159104cfda97b5eb58cb696b7f0757f8c7d6e8b9d77e`)
  on Linux x86_64, Ryzen AI 7 PRO 350, 16 CPUs, SQLite 3.46.1.
  The snapshot predates the short-event index in .18 and the optional
  engine in .19. Start from a byte-verified copy of operator generation 1
  inside `scripts/with-scratch`. Use the copy explicitly with `--db`
  and an absent scratch `--usage-db` throughout, as in .14.
- After .18–.20 closed, run `models install` on the copy. After the .23
  timing release, run `index --vectors` there. E5 fingerprint
  `16b0f2a71a4a6c1194d742dc05db349f07fe7b5c147703897343fe01ba3bb9d4`.
  In 12,695.72 seconds the CLI embedded 88,988 turns as 191,495 passages
  in 2,687 shards (294,136,320 bytes). Exit 4 reflects the same 30 source
  gaps. Both evaluations reported full vector coverage without fallback.
- Run `eval --queries FILE --k 10` separately on the private 0600 files
  `eval-queries.json` and `eval-queries.natural.json`. The filename tags
  the new set because the CLI accepts only the query and expected IDs.
  Both exited 0 with 1,609,751 events, 10,631 sources, 80,851 mirrors,
  no retained sources and corpus SHA-256
  `760529d542543b5a22cc8fdb3c438f396706eb3e873bb80a634b5db7b5548ddb`.
- For the sweep, archive `usage-cli` and `rust-toolchain.toml` at
  `3957caa0` in scratch. In `usage-cli/src/recall/measure.rs` pass each listed
  `--weight` to the evaluator's internal search arguments. Record per-case
  reciprocal ranks and skip repeated single-leg scoring outside 0.15.
  Build with `cargo build --offline --locked --release --bin louiselm-recall`
  and cached ONNX Runtime. At 0.15 all six mode/set scores matched the
  installed CLI exactly. Check identical corpus, model, generation and
  coverage at every weight. Recompute both metrics from first ranks.
  After the initial sweep, add 0.01 steps around the 0.45–0.55 transition.

## 2026-12-25 · Blinded keyword rewriting (louiselm-recall-qtzlp.25)

**Recommend both a skill change and the embedding follow-up (.26).**
Interactive search reached the 8/12 threshold on the original questions,
but only 6/12 on the single held-out pass. One-shot reached 5/12 and
7/12 respectively and cost much less. Teach one-shot rewriting for
natural questions first, keep precise keywords intact, and reserve
interactive investigation for cases needing context. Keep E5 optional
while investigating the remaining misses. No skill or engine changed.

Before scoring, we chose the higher original median (one-shot on a tie)
and capped its recommendation at its held-out band. At least eight
strict hits favors the skill alone, four through seven favors both,
and up to three favors embedding work alone. Neither sample is large
enough to establish which rewriting arm generalizes better. The maintainer
confirmed the original 12 judgments (.25 comment 9324). The held-out
judgments have Agent checks only.

### Strict Session retrieval

N denotes the 12 original natural questions, H the 12 held-out questions
and K the 13 original keyword controls. Each question has one expected
Session. Hits count its presence in the first ten. MRR@10 averages
reciprocal ranks with zero for misses. Full MRR uses all returned ranks,
whose depths differ by arm. Quality columns show trial medians and
[min–max] where variable. Costs pool individual question runs and use
the same convention. Seconds include startup, generation, CLI calls and
ranking under up to two concurrent workers. Tokens are Codex's reported
output tokens. Calls count CLI requests, including failed attempts.

| Set | Arm | Hits@10 | MRR@10 | Full MRR | Calls | Output tokens | Seconds |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| N | Raw | 0/12 | 0 | 0.0019 | 1 | 0 | 7.84 [3.42–14.37] |
| N | One-shot | 5/12 [4–6] | 0.1458 [0.1069–0.2091] | 0.1600 [0.1157–0.2165] | 5 [3–5] | 62 [42–83] | 13.43 [6.85–24.23] |
| N | Interactive | 8/12 [7–9] | 0.3708 [0.3591–0.5258] | 0.3708 [0.3591–0.5258] | 8 | 427.5 [333–481] | 36.30 [28.55–53.81] |
| H | Raw | 1/12 | 0.0417 | 0.0450 | 1 | 0 | 11.11 [6.89–19.65] |
| H | One-shot | 7/12 | 0.2897 | 0.2916 | 5 [4–5] | 63.5 [47–103] | 17.85 [10.98–30.27] |
| H | Interactive | 6/12 | 0.3521 | 0.3521 | 8 | 445 [359–487] | 41.74 [29.18–47.38] |
| K | Raw | 12/13 | 0.3949 | 0.4013 | 1 | 0 | 1.89 [0.36–3.90] |
| K | One-shot | 12/13 | 0.3949 | 0.4013 | 1 | 23 [9–32] | 5.73 [4.63–8.70] |

N hits in trial order were 6, 4, 5 for one-shot and 8, 9, 7 for
interactive. All 39 K rewrites preserved the raw target rank. K12
remained at rank 12. Raw N and K reproduce .22's top-ten counts.
The CLI depth here limits comparison of full MRR with .22.

### Where strict hits were lost

Counts below are question runs. A target outside a returned page may
still exist deeper in the index.

| Set and arm | Missing from all returned lists | Present only below rank 10 in individual lists | Top-ten hit lost in fusion | Seen but omitted by agent |
| --- | ---: | ---: | ---: | ---: |
| N raw | 10 | 2 | — | — |
| N one-shot | 4 | 10 | 7 | — |
| N interactive | 10 | — | — | 2 |
| H raw | 8 | 3 | — | — |
| H one-shot | 1 | 2 | 2 | — |
| H interactive | 4 | — | — | 2 |
| K raw / one-shot | 0 / 0 | 1 / 3 | 0 / 0 | — |

Neither agent arm hit N2, N5 or N12 in any trial. Both missed H6,
H7 and H11. For one-shot, 17 of 21 original misses already had the
target somewhere in a list. For interactive, most misses occurred
before selection. Redaction and the eight-call limit constrain what
the agent could see.

**Alternative answers.** For N6 the Session that did the work is also
a valid answer (.25 comment 9323). Interactive ranked it first and the
expected status report second in all three trials. One-shot ranked that
alternative 40th, 42nd and 38th. N7's cited commit summary needs its
surrounding context. Neither observation changes the expected IDs.

Separately, we screened other top-ten Sessions
for an Agent response containing case-specific answer details. Requiring
the same stronger set of details in the checked target event and the
alternative yielded four alternative Session matches across N3 and N10
and six across H1, H2, H10 and H12. These include two strict interactive
misses (H1 and H10). This conservative text check can miss paraphrases
and cannot establish equivalence on its own. None changed the scores.

### Protocol and isolation

- The retained .22 schema 2 copy predates the questions. Its database
  SHA-256 starts with `22ebc0cf5904dfa3`. All retrieval used the installed
  .22 CLI, explicit `--db`, absent `--usage-db`, generation 1, 30 gaps
  and keyword mode. Before/after SHA-256 matched for both databases,
  CLI, original inputs and installed and repository skills.
- H has eight English and four French questions. Before scoring we checked
  each against the assigned Session of a closed issue and an answering
  Agent event by ordinal. All 37 targets are distinct. Raw ran once,
  both N agent arms and K one-shot ran three times, and H ran once per
  arm after the freeze. No tuning or discarded scored runs.
- Each of 135 fresh Codex CLI 0.177.1 threads used `gpt-6.3-astra` at
  high effort in an empty working directory. Ephemeral read-only runs
  ignored user config and rules, skipped host skill discovery and disabled
  project docs, shell, apps, plugins, memory, web and delegation. Only
  the question and fixed instructions went to each thread. No previous
  rewrites, answer keys, checkout or tracker access. Event audit found
  only the permitted Recall calls.
- One-shot received general Recall guidance, literal terms and spelling
  variants, preservation of precise inputs and French/English options.
  It returned one to five distinct queries without results. Raw and each
  rewrite requested 200 rows with only `session_id`. Deduplicate in
  encounter order per list, sum `1 / (60 + rank)` per Session with one-based
  ranks and equal weights, then break ties by first encounter across lists.
  An independent integer calculation reproduced the fusion order.
- Interactive received the current skill through its prompt. A local
  tool restricted it to CLI search, event context, Session tail and
  sources. It returned at most ten observed Session handles in agent
  order. The tool replaced IDs with opaque handles, omitted paths and
  citations, and withheld tool content, thoughts and flagged excerpts.
  All 48 runs used eight calls including a sources check. N6 trial 2
  and N11 trial 3 each got one generic error while paging. Both attempts
  counted. A synthetic interface check failed with Code Mode disabled
  before the freeze and used no evaluation input.
- Frozen SHA-256 prefixes in the pre-score Bead comment identify the
  one-shot prompt `3ea34c6700b12aab`, interactive prompt `547646f346b6a751`,
  runner `cdd4e8a393676f03`, tool `3964dd6d108b5879` and H file
  `19a08609a222757b`. Private evidence stays outside the repository.

<details>
<summary>Per-question results and costs</summary>

B is raw, O one-shot and I interactive. Hits show successes over trials.
The other columns show the median and range across those trials.
For a single question MRR@10 here denotes the median of its per-trial
reciprocal ranks at ten. The set-level table averages within each trial
before taking medians.

#### Original questions

| Case | Arm | Hits | MRR@10 | Calls | Output tokens | Seconds |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| N1 | B | 0/1 | 0.000 | 1 | 0 | 6.9 |
| N1 | O | 2/3 | 0.167 [0.000–0.167] | 4 | 57 [55–63] | 13.0 [12.0–13.0] |
| N1 | I | 1/3 | 0.000 [0.000–0.500] | 8 | 419 [406–435] | 32.0 [29.2–34.2] |
| N2 | B | 0/1 | 0.000 | 1 | 0 | 5.9 |
| N2 | O | 0/3 | 0.000 | 5 | 60 [44–61] | 13.3 [12.0–17.3] |
| N2 | I | 0/3 | 0.000 | 8 | 401 [387–452] | 34.1 [31.8–35.7] |
| N3 | B | 0/1 | 0.000 | 1 | 0 | 7.7 |
| N3 | O | 0/3 | 0.000 | 5 [4–5] | 59 [44–68] | 21.7 [19.8–24.2] |
| N3 | I | 3/3 | 1.000 | 8 | 388 [382–397] | 42.4 [41.7–51.7] |
| N4 | B | 0/1 | 0.000 | 1 | 0 | 9.5 |
| N4 | O | 0/3 | 0.000 | 4 [4–5] | 68 [68–74] | 9.6 [9.5–15.7] |
| N4 | I | 3/3 | 0.200 [0.143–0.500] | 8 | 462 [438–481] | 37.4 [36.5–40.3] |
| N5 | B | 0/1 | 0.000 | 1 | 0 | 11.2 |
| N5 | O | 0/3 | 0.000 | 5 | 51 [42–65] | 20.1 [19.9–23.5] |
| N5 | I | 0/3 | 0.000 | 8 | 421 [411–452] | 50.3 [47.9–53.8] |
| N6 | B | 0/1 | 0.000 | 1 | 0 | 7.9 |
| N6 | O | 1/3 | 0.000 [0.000–0.500] | 4 [4–5] | 62 [58–66] | 14.3 [13.5–17.9] |
| N6 | I | 3/3 | 0.500 | 8 | 437 [435–445] | 31.1 [30.8–34.2] |
| N7 | B | 0/1 | 0.000 | 1 | 0 | 7.8 |
| N7 | O | 3/3 | 0.200 [0.200–0.250] | 5 [4–5] | 63 [46–67] | 8.1 [6.8–9.5] |
| N7 | I | 3/3 | 0.250 [0.167–1.000] | 8 | 410 [386–439] | 30.1 [29.8–35.5] |
| N8 | B | 0/1 | 0.000 | 1 | 0 | 6.5 |
| N8 | O | 0/3 | 0.000 | 5 | 81 [56–83] | 8.8 [8.1–15.7] |
| N8 | I | 2/3 | 0.143 [0.000–0.167] | 8 | 420 [399–458] | 31.5 [28.6–32.8] |
| N9 | B | 0/1 | 0.000 | 1 | 0 | 9.8 |
| N9 | O | 3/3 | 0.333 [0.143–0.333] | 5 | 60 [52–62] | 11.2 [10.5–12.2] |
| N9 | I | 3/3 | 1.000 [0.500–1.000] | 8 | 387 [333–442] | 38.9 [35.2–40.6] |
| N10 | B | 0/1 | 0.000 | 1 | 0 | 14.4 |
| N10 | O | 3/3 | 0.250 [0.167–0.500] | 5 | 68 [54–73] | 20.2 [18.4–23.1] |
| N10 | I | 3/3 | 1.000 | 8 | 415 [393–456] | 40.4 [39.9–40.9] |
| N11 | B | 0/1 | 0.000 | 1 | 0 | 10.8 |
| N11 | O | 3/3 | 1.000 [0.333–1.000] | 5 [4–5] | 50 [47–74] | 14.2 [14.0–14.3] |
| N11 | I | 3/3 | 0.500 [0.500–1.000] | 8 | 454 [424–469] | 36.1 [33.4–37.0] |
| N12 | B | 0/1 | 0.000 | 1 | 0 | 3.4 |
| N12 | O | 0/3 | 0.000 | 4 [3–4] | 72 [69–79] | 12.9 [10.9–13.3] |
| N12 | I | 0/3 | 0.000 | 8 | 462 [431–471] | 37.0 [36.7–48.0] |

#### Held-out questions

| Case | Arm | Hits | MRR@10 | Calls | Output tokens | Seconds |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| H1 | B | 1/1 | 0.500 | 1 | 0 | 10.6 |
| H1 | O | 1/1 | 1.000 | 5 | 67 | 21.7 |
| H1 | I | 0/1 | 0.000 | 8 | 359 | 46.7 |
| H2 | B | 0/1 | 0.000 | 1 | 0 | 17.3 |
| H2 | O | 1/1 | 0.143 | 4 | 72 | 12.8 |
| H2 | I | 1/1 | 1.000 | 8 | 472 | 46.0 |
| H3 | B | 0/1 | 0.000 | 1 | 0 | 8.9 |
| H3 | O | 0/1 | 0.000 | 5 | 67 | 14.3 |
| H3 | I | 1/1 | 0.100 | 8 | 475 | 42.0 |
| H4 | B | 0/1 | 0.000 | 1 | 0 | 7.2 |
| H4 | O | 1/1 | 0.500 | 5 | 72 | 17.5 |
| H4 | I | 1/1 | 1.000 | 8 | 467 | 34.3 |
| H5 | B | 0/1 | 0.000 | 1 | 0 | 10.3 |
| H5 | O | 1/1 | 0.333 | 4 | 60 | 13.9 |
| H5 | I | 1/1 | 1.000 | 8 | 441 | 41.5 |
| H6 | B | 0/1 | 0.000 | 1 | 0 | 19.7 |
| H6 | O | 0/1 | 0.000 | 4 | 57 | 28.3 |
| H6 | I | 0/1 | 0.000 | 8 | 459 | 44.8 |
| H7 | B | 0/1 | 0.000 | 1 | 0 | 7.2 |
| H7 | O | 0/1 | 0.000 | 5 | 59 | 18.2 |
| H7 | I | 0/1 | 0.000 | 8 | 373 | 44.2 |
| H8 | B | 0/1 | 0.000 | 1 | 0 | 13.3 |
| H8 | O | 1/1 | 0.167 | 4 | 60 | 23.1 |
| H8 | I | 0/1 | 0.000 | 8 | 444 | 40.8 |
| H9 | B | 0/1 | 0.000 | 1 | 0 | 12.1 |
| H9 | O | 0/1 | 0.000 | 5 | 62 | 30.3 |
| H9 | I | 1/1 | 0.125 | 8 | 446 | 47.4 |
| H10 | B | 0/1 | 0.000 | 1 | 0 | 12.2 |
| H10 | O | 1/1 | 0.333 | 4 | 47 | 11.5 |
| H10 | I | 0/1 | 0.000 | 8 | 487 | 31.6 |
| H11 | B | 0/1 | 0.000 | 1 | 0 | 11.6 |
| H11 | O | 0/1 | 0.000 | 5 | 103 | 24.2 |
| H11 | I | 0/1 | 0.000 | 8 | 399 | 35.7 |
| H12 | B | 0/1 | 0.000 | 1 | 0 | 6.9 |
| H12 | O | 1/1 | 1.000 | 5 | 65 | 11.0 |
| H12 | I | 1/1 | 1.000 | 8 | 440 | 29.2 |

#### Keyword controls

| Case | Arm | Hits | MRR@10 | Calls | Output tokens | Seconds |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| K1 | B | 1/1 | 0.100 | 1 | 0 | 2.0 |
| K1 | O | 3/3 | 0.100 | 1 | 24 [24–25] | 5.9 [5.6–6.5] |
| K2 | B | 1/1 | 0.200 | 1 | 0 | 1.3 |
| K2 | O | 3/3 | 0.200 | 1 | 10 [10–21] | 5.7 [5.7–5.7] |
| K3 | B | 1/1 | 0.500 | 1 | 0 | 1.4 |
| K3 | O | 3/3 | 0.500 | 1 | 21 [10–24] | 5.4 [4.8–5.7] |
| K4 | B | 1/1 | 1.000 | 1 | 0 | 2.1 |
| K4 | O | 3/3 | 1.000 | 1 | 22 [9–23] | 6.2 [5.4–6.4] |
| K5 | B | 1/1 | 0.500 | 1 | 0 | 3.1 |
| K5 | O | 3/3 | 0.500 | 1 | 24 [24–32] | 7.2 [6.9–7.3] |
| K6 | B | 1/1 | 0.333 | 1 | 0 | 3.3 |
| K6 | O | 3/3 | 0.333 | 1 | 21 [10–23] | 7.3 [7.0–7.4] |
| K7 | B | 1/1 | 0.167 | 1 | 0 | 1.4 |
| K7 | O | 3/3 | 0.167 | 1 | 24 [23–24] | 5.6 [5.4–5.7] |
| K8 | B | 1/1 | 0.333 | 1 | 0 | 1.9 |
| K8 | O | 3/3 | 0.333 | 1 | 9 | 5.3 [5.2–7.9] |
| K9 | B | 1/1 | 0.500 | 1 | 0 | 0.4 |
| K9 | O | 3/3 | 0.500 | 1 | 23 [20–24] | 5.7 [4.6–6.9] |
| K10 | B | 1/1 | 0.500 | 1 | 0 | 1.2 |
| K10 | O | 3/3 | 0.500 | 1 | 26 [24–26] | 5.4 [5.1–5.4] |
| K11 | B | 1/1 | 0.500 | 1 | 0 | 1.8 |
| K11 | O | 3/3 | 0.500 | 1 | 11 [11–22] | 5.6 [5.1–5.8] |
| K12 | B | 0/1 | 0.000 | 1 | 0 | 3.9 |
| K12 | O | 0/3 | 0.000 | 1 | 24 | 8.5 [7.9–8.7] |
| K13 | B | 1/1 | 0.500 | 1 | 0 | 3.2 |
| K13 | O | 3/3 | 0.500 | 1 | 24 [11–25] | 7.3 [7.1–7.6] |

</details>

## 2026-12-25 · Merging keyword searches (louiselm-recall-qtzlp.27)

**Use reciprocal rank fusion with a constant of 60.** On blind rewrites,
RRF 60 found the expected Session in the first ten more often than RRF 1.
It tied in the first trial and gained one and two hits in the next two.
RRF 1 had the higher pooled MRR@10. These are three runs on the same
12 questions, so the advantage in hits is tentative.

### Blind comparison

The .25 archive retained ranks and costs but omitted rewrites and lists.
We replaced the unavailable replay with fresh blind runs (.27 comment
9341). We used the frozen .25 one-shot prompt, wrapper and settings, with
two workers. Each of 48 isolated Codex threads received only the fixed
prompt and one question. We retained the rewrites and individual lists
privately. Changes from .25 can reflect different rewrites.

Each rule used the same 167 keyword lists across the three N trials.
Take up to 200 unique Sessions per query, starting at rank 1. Use the
best rank or sum `1 / (k + rank)` over distinct queries. Break ties by
first encounter across lists, then rotate roots before paging. Lost hits
count runs where an individual top ten contained the target and the
merged top ten dropped it. MRR@10 assigns zero to misses.

| Set | Rule | Hits@10 out of 12 | MRR@10 | Individual top-ten hits lost |
| --- | --- | --- | --- | --- |
| N | Best rank | 4 / 5 / 3 | 0.2222 / 0.1759 / 0.1806 | 3 / 3 / 5 |
| N | RRF 60 | 5 / 6 / 6 | 0.1522 / 0.2153 / 0.1498 | 2 / 2 / 3 |
| N | RRF 1 | 5 / 5 / 4 | 0.2326 / 0.2111 / 0.1875 | 2 / 3 / 4 |
| H, reused once | RRF 60 | 6 | 0.3194 | 1 |

We fixed the decision rule before scoring (.27 comment 9343). Rank by
median strict N hits, then pooled hits, then mean MRR@10, preferring
best rank on a tie. Replacing RRF 1 also required higher median and
pooled hits and wins in at least two trials. RRF 60 met all three
conditions (6 vs 5, 17/36 vs 14/36, two wins). Pooled MRR@10 fell from
0.2104 to 0.1724. In 23 runs at least one query found the target in its
top ten. RRF 60 kept 16 and promoted one more from below ten.

We froze the choice on N (.27 comment 9346) before scoring H once
on 53 lists. H reuses .25 questions with Agent-checked judgments.
Only H9 lost an individual top-ten hit. All 13 unchanged K inputs
reproduced the .25 raw and rewritten ranks, with 12/13 hits and K12
at rank 12.

The blind runs used a byte-identical copy of the installed schema 2
CLI against the read-only .22 database with no usage database.
Every search reported generation 1 and 30 gaps. The RRF 60 merge SQL
and an independent exact calculation agreed on all 48 top tens and
their matching query positions.

### Earlier comparison with project context

The initial choice of RRF 1 used the following sensitivity check.

One Session wrote five literal queries for each shuffled N and H question
before seeing retrieval results or target IDs. It had read the public
ledger and knew the project. No independent Agent runs. On N, take the
first three, four and five queries as nested sensitivity checks. These
share inputs. H is the **reused** .25 check, scored once with five queries
after choosing on N. The original judgments and caveats from .25 apply.

The same three rules were ranked by median hits across N prefixes,
then total hits, then mean MRR@10, preferring best rank on a tie
(.27 comments 9334, 9335 and 9337).

| Set | Rule | Hits@10 out of 12 | MRR@10 | Individual top-ten hits lost |
| --- | --- | --- | --- | --- |
| N, 3 / 4 / 5 queries | Best rank | 10 / 8 / 9 | 0.4968 / 0.4750 / 0.5000 | 1 / 3 / 2 |
| N, 3 / 4 / 5 queries | RRF 60 | 9 / 9 / 10 | 0.5750 / 0.6042 / 0.5405 | 2 / 2 / 1 |
| N, 3 / 4 / 5 queries | RRF 1 | 10 / 9 / 10 | 0.5786 / 0.5687 / 0.6083 | 1 / 2 / 1 |
| H, 5 queries | RRF 1 | 9 | 0.5952 | 3 |

With five queries RRF 1 missed N2 and N12. Only N12 had been in an
individual top ten. All three H misses (H1, H7, H9) lost an individual
top-ten hit. The production merge SQL matched the independent rational
calculation's top ten in all 36 N checks. Replaying all 13 unchanged
keyword controls preserved every target rank from .25, including K12 at
rank 12, for 12/13 hits.

### Cost of the first page with the initial RRF 1 build

Run one merged call and the same queries as serial calls, then reverse
the order. Each call requests ten rows with default fields and a 32,768
text budget. Seconds include process startup. Tokens use Recall's
conservative unit of one UTF-8 snippet byte. JSON bytes include the
envelope. No model generation or manual merging is timed.

| Case | Calls | Seconds, first / reverse | Text tokens | JSON bytes |
| --- | ---: | --- | ---: | ---: |
| N1 | 3 | 8.91 / 4.75 | 5,035 | 17,383 |
| N1 | 1 | 5.13 / 4.57 | 1,614 | 5,993 |
| N2 | 4 | 10.76 / 6.43 | 6,601 | 23,151 |
| N2 | 1 | 8.11 / 6.21 | 1,548 | 5,893 |
| N3 | 5 | 26.29 / 12.04 | 7,840 | 28,404 |
| N3 | 1 | 20.40 / 11.30 | 1,586 | 5,958 |

One page cut returned text by 68–80%. Each query still runs. Other checks
overlapped the first pass, and the reverse pass saw much smaller time
differences. These timings do not establish a general speedup.

Retrieval used a byte-verified disposable copy of the .22 schema 2
database and CLI, explicit `--db`, absent `--usage-db`, generation 1 and
30 gaps. For both timing arms a private debug build accepted schema 2
on that copy only. Its individual top tens matched the preserved CLI
and its merged top tens and query positions matched the independent
calculation. Shipping builds still require schema 3. No installation,
operator refresh or skill activation.

## 2026-12-25 · Adding E5 to rewritten searches (louiselm-recall-qtzlp.26)

**Keep merged keyword search and leave E5 off by default.** Adding E5
improved some ranks. Even the most keyword-heavy merge lost a keyword
hit, and its two extra original hits were already in the first ten of
individual keyword lists. No merge changed which six reused questions
succeeded. Activation remains a maintainer decision on .21.

### First compare merges on the retained vectors

The samples are small. N has 12 original questions, each with three
blind rewrite trials. H has 12 questions **reused** from .25 and .27,
one trial each. Each set has only four French questions. K has 13
precise keyword controls. Repeated trials share questions and judgments.
The maintainer confirmed N, with the .25 caveats on N6 and N7.
H has Agent checks only. Score only the expected Session.

| Method | N hits per trial /12 | N gained / lost vs keyword (36 runs) | N MRR@10 | H hits /12 | H MRR@10 | K hits /13 | K MRR@10 |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| Merged keywords | 5 / 6 / 6 | — | 0.1724 | 6 | 0.3194 | 12 | 0.3949 |
| Merged E5 alone | 3 / 1 / 2 | 3 / 14 | 0.0831 | 4 | 0.0702 | 4 | 0.1201 |
| Pool all lists | 6 / 7 / 5 | 4 / 3 | 0.1925 | 6 | 0.3333 | 9 | 0.4418 |
| Keyword to E5, 3 to 1 | 6 / 6 / 7 | 2 / 0 | 0.2204 | 6 | 0.3958 | 11 | 0.5284 |
| Keyword to E5, equal | 7 / 6 / 6 | 3 / 1 | 0.2438 | 6 | 0.2569 | 9 | 0.4418 |

| French only | N hits per trial /4 | H hits /4 |
| --- | --- | ---: |
| Merged keywords | 1 / 1 / 1 | 1 |
| Merged E5 alone | 1 / 0 / 1 | 0 |
| Pool all lists | 1 / 2 / 1 | 1 |
| Keyword to E5, 3 to 1 | 1 / 1 / 1 | 1 |
| Keyword to E5, equal | 2 / 1 / 2 | 1 |

Pooling recovered French case N4 in all three trials. Its best individual
keyword ranks were 58, 55 and 51. E5 reached 4, 4 and 3. Pooling also
lost N7 twice and N10 once. At 3 to 1 the gains were N9 trial 1 and
N5 trial 3, but K5 fell from 2 to 11. Both other merges also lost K2
and K13. A higher MRR can mask lost hits.

We froze two passes in .26 comment 9353. For each distinct .27 rewrite
(or unchanged control), take its saved keyword list and search **the
same string** with E5. No new rewrites. Use up to 200 unique Sessions
per list. Pool keyword lists followed by semantic lists, or merge each
modality first and combine its top 200 with the indicated weights.
Each merge sums `weight / (60 + rank)` using one-based ranks,
then breaks ties by first encounter and rotates roots.
Hits require rank 1–10. MRR@10 averages reciprocal ranks over
runs, counting misses as zero.

Require every K hit. Rank eligible merges by N median hits, pooled hits,
mean MRR@10, then table order. Require higher median, at least three
net gains, wins in two trials and no pooled French decline. A decline in
H hits overall or in French vetoes the choice. No merge cleared K or
improved the N median. We fixed the 3 to 1 fallback for the passage
test before inspecting H (.26 comment 9356).

### Then halve passage size on a matched subset

Keep the same E5 model, tokenizer, eligible turns, query embeddings,
maximum passage score per turn and 3 to 1 merge. Halve the window and
overlap together, from 1,200/200 to 600/100 characters. Only the 101
selected Sessions received new passage vectors. Include the 37 judged
Sessions and the 64 other vector-bearing Sessions with the lowest
SHA-256 of their Session strings. Restrict each saved keyword list to
these Sessions without backfilling. Rank semantic results within the
same subset. The smaller candidate pool makes these questions easier.

| Subset method | N hits per trial /12 | N MRR@10 | N French /4 | H hits /12 | H MRR@10 | H French /4 | K hits /13 | K MRR@10 |
| --- | --- | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| Merged keywords | 11 / 10 / 9 | 0.4868 | 3 / 3 / 3 | 8 | 0.4236 | 2 | 13 | 0.9615 |
| Coarse, 3 to 1 | 11 / 10 / 11 | 0.6380 | 3 / 3 / 4 | 9 | 0.5222 | 3 | 13 | 0.8269 |
| Fine, 3 to 1 | 11 / 10 / 10 | 0.5995 | 3 / 3 / 3 | 9 | 0.4563 | 3 | 13 | 0.6821 |

Fine lost French N12 in trial 3 and gained nothing over coarse. It
failed the same improvement rule against both coarse and keyword.
As a sensitivity check, restore the original keyword lists and all
outside coarse vectors. Replacing just the subset vectors gained N8
in trial 2 and lost N5 in trial 3. Hits stayed at 19/36, 6/12 and
11/13. All judged Sessions received the finer treatment in this mixed
index, so it cannot establish full-corpus quality.

**Stop after the subset.** We measured 299.37 seconds for 8,426 fine
passages replacing 4,536 coarse passages on 1,089 turns. A full pass
projects to **about 3 hours of chunking and embedding** and **329,000
vectors, 481 MiB** at 384 float32 values each, up from 281 MiB. This
excludes SQLite, the unchanged model, loading, scoring and publication.
The .22 end-to-end time includes other work. No speedup claim.

The sample averaged 4.17 coarse passages per turn versus 2.15 overall.
Group turns by coarse passage count (1, 2, 3, 4–7, 8–15, 16+).
For each group multiply full coarse passages by the sample seconds or
fine passages per coarse passage, then sum. Three 363-turn blocks in
ascending SHA-256 order of event ID projected 2.85, 3.10 and 3.13 hours
and 479, 480 and 483 MiB. These ranges describe variation within a
target-enriched sample. They omit systematic error. Timing began after
the operator build exited. Two separate evaluations overlapped part
of the run. The four-thread CPU model used a single warmup query and
batches of up to eight passages within each turn.

### Replay and checks

- Use the private .27 blind archive from comment 9350 (concatenated
  SHA-256 prefix `c7d5e826e801949d` in filename order). There are 61
  runs, 233 lists and 197 unique input strings. Use the .25 H judgments.
  Recover N from the .22 answering ordinals and issue assignees, using
  the coordinator for N6. Identify French N4, N7, N8 and N12 from
  bilingual rewrites. H3, H7, H9 and H12 are French. Recover K by
  looking up each exact .25 raw rank in its unchanged .27 list. This
  makes K a regression check conditional on .27's rank verification.
  All 37 judgments were distinct. Keyword hits and MRR reproduced .27
  and the K ranks matched .25. The original N question file was outside
  the permitted inputs. This tests semantic search on rewrites only.
- In disposable scratch, copy .22 generation 1 and the preserved schema
  2 CLI. Use explicit private `--db` and absent `--usage-db`. Run
  `models install` on scratch only. Verify the .22 fingerprint and
  100% vector coverage. All 2,688 copied database and shard files
  matched the originals byte for byte. No operator paths needed.
- Archive `3957caa0` as in .22. Use Rust 1.99.0 release tests, offline,
  locked, two build jobs, on the .22 host. A scratch test in
  `vectors.rs` applied the production query prefix, redaction, embedding
  and scan to the 191,495 retained passages first. Check best events
  per Session with production ties and root rotation. Four semantic
  CLI searches matched all 200 positions each. After the merge decision,
  reconstruct selected turns with `turns`, check every content digest,
  and change only the two chunk parameters in a private copy of
  `embedding::chunks`. Reuse the query vectors. Exact rational RRF and
  `77424be9`'s `merge.sql` agreed on all 305 first-pass and 549 subset
  and mixed top tens.
- `recall-qtzlp.26/ranks.csv` records ranks through ten by case and trial.
  Empty ranks are misses. `three` denotes 3 to 1, `e5` semantic alone.
  `recall-qtzlp.26/costs.csv` records each block by stratum. Count
  `full_coarse` once per stratum when pooling the three blocks.

## 2026-12-25 · Session families with usage attached (louiselm-recall-qtzlp.28)

**Take up to two Sessions per family per round.** This keeps a strong
second hit beside the first while leaving room for other families.
Apply the rule before the 200-Session limit on each query and again
after RRF 60. A third relative waits for other families. Repeat the
search with `--family` and the indicated root to see that family alone.
In a usage-only lineage fixture with 12 strong siblings and 12 weaker
roots, the first ten went from one sibling to two, followed by eight
other roots. Both keyword engines passed single and merged searches.

### The four keyword misses

We fixed the rule before scoring (.28 comment 9372). **The planned
improvement in strict keyword hits did not materialize.** With usage
attached, the installed and candidate builds both scored 9/13. Without
usage, both scored 13/13. The first nine ranks stayed identical. The
four misses have a different cause from the sibling fixture.

| Case | Native rank without usage | Proxy rank with and without usage | Native rank with usage |
| --- | ---: | ---: | --- |
| K10 | 2 | 1 | absent |
| K11 | 2 | 1 | absent |
| K12 | 8 | 1 | absent |
| K13 | 2 | 1 | absent |

For each case, usage explicitly links the winning proxy to the judged
native Session and records no parent. The two sources share one slot
before family grouping. The winning event stays first. The new page
also shows its `canonical_session_id`. Repeating each search with
`--session` and that ID found the native hit in all four cases. This
makes all 13 IDs visible in the first ten. It does not change the
strict score, which uses only the winning event's physical `session_id`.
Keeping that ID preserves the citation and the picker's `show` path.

### Replay

These sets are **small and already reused**. The three N trials share
12 questions and judgments. H reuses 12 Agent-checked questions once.
The .25 judgment caveats still apply. K has 13 precise controls. No
new Model calls. Use .27 comment 9350's blind rewrites in their original
order (archive digest prefix `c7d5e826e801949d`), the operator's K and N
judgments and .25's H judgments. Rerun the queries on schema 3 instead
of reusing schema 2 result lists.

Use FTS5 with the read-only operator index, generation 1, 1,623,102
events, 30 gaps, corpus SHA-256 prefix `a62e3b04a6dfc68b`. Use the default
usage index (generation 12308) or an absent scratch `--usage-db`. Compare
the installed release (`abc9a5be180b`) with the pair rule over
`b4af88bf`. Run `eval --queries FILE --k 10` on K. For N and H pass each
set of rewrites together to `search --mode keyword --include-self --limit 10`.
Report strict hits and pooled MRR@10, scoring misses as zero.

| Usage | Hits per root per round | K /13 | K MRR | N per trial /12 | N MRR@10 | H /12 | H MRR@10 |
| --- | ---: | ---: | ---: | --- | ---: | ---: | ---: |
| Attached | 1 | 9 | 0.3245 | 4 / 6 / 5 | 0.1209 | 5 | 0.2250 |
| Attached | 2 | 9 | 0.3245 | 4 / 6 / 5 | 0.1348 | 5 | 0.2250 |
| Absent | 1 | 13 | 0.4495 | 5 / 6 / 7 | 0.1386 | 6 | 0.2343 |
| Absent | 2 | 13 | 0.4495 | 5 / 6 / 7 | 0.1542 | 6 | 0.2343 |

Within each usage setting, the same targets made the top ten under both
rules. With usage attached, N6 moved from 4/2/8 to 5/1/5 and N1 from
9/8/6 to 10/9/6. All other strict top-ten ranks held. The small MRR
gain depends on one question. The reason to keep pairs is the guaranteed
place for the second family hit in the first round.

The ranking build (`83a080ba5722`) used `--fields session_id` for the
paired comparison. After adding alias and cutoff disclosures, we checked
all 61 attached searches again on the final release build
(`c464a3a4a29c`) with default fields and a ten-row limit. All 61 pages
held ten hits and reproduced the strict top-ten ranks or misses. Family
hints appeared on two K pages, 15 N pages and one H page.

Counting the linked ID as visible also accounts for the natural-question
gap between the paired runs with and without usage. On the final attached
pages, N7 trials 1 and 3 showed the linked ID at ranks 7 and 9, N9 trial
3 at rank 4, and H2 at rank 4. This brings visible IDs to 18/36 and
6/12. Those extra IDs do not establish that the proxy snippet answers
the question.
