# Recall performance ledger

Use release builds on Linux. Watch full indexing under 5 minutes, search
under 300 ms and a new line searchable in under 2 seconds. CI checks the
commands and scores on fixtures only. Timing targets guide investigation.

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
