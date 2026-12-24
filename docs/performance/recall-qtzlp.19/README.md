# Recall keyword engines · louiselm-recall-qtzlp.19

**Keep FTS5 as the default.** On the same frozen histories, Tantivy saved
16 minutes 35 seconds per full build and 902 MB on disk. Its median search
was 18 ms faster. The slower searches, append latency, memory cost and
slightly lower MRR weigh against switching. Use the experimental
`--engine tantivy` with a separate private `--db` to try it. A switch
remains the operator's decision.

## Full results, 23–24 December 2026

| Build | Index time | Index GB | Search p50 / p95 ms | Append to first hit ms | Peak RSS MB | Recall@10 | MRR |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Original FTS5 | 34m 41s | 14.494 | 321 / 737 | 521 | 369 | 12/13 | .401282 |
| Current FTS5 | 20m 57s | 8.537 | 96 / 457 | 319 | 338 | 13/13 | .449542 |
| Tantivy | 4m 23s | 7.635 | 77 / 1,161 | 1,117 | 1,054 | 13/13 | .435897 |

Decimal units. [Raw measurements](samples.csv) include append phases.
Tantivy's refresh took 1,030 ms and its first search 87 ms, versus
306 and 12 ms for current FTS5. Its peak RSS was 3.12× as high. Index
bytes include SQLite and all Tantivy files before the append.
One full run each and 20 in-process searches per run give limited evidence
on timing variance, especially p95. No inference about model latency.

All three runs returned partial coverage (exit 4), 30 gaps in 10,665
sources, 1,613,900 events, 81,236 mirrors and no retained sources.
All three evaluations exited 0 and matched the pre-append SHA-256
`9423cc940dffbf53ee8cfe2744ad347980e9d83c6ec59d974008ef1fa4bae1be`.
The original FTS5 build indexes substrings everywhere. The current build
and Tantivy use the [.18 cutoff](../recall-qtzlp.18/README.md) of 4,096
UTF-8 bytes per redacted event and keep word search on longer events.

For context, louiselm-recall-qtzlp.20 comment 9299 measured ctx at
215.04 s and Recall at 1,488.91 s for the same 2,499 native Codex and
Claude sources (10,439,034,170 bytes). That pair excludes proxy logs and
uses a different snapshot. Compare those two numbers only to each other.

## Private judgments

[Per-question diagnostics](questions.csv) contain ranks and numeric
measurements only. Each question has one relevant Session. All 13 current
FTS5 and Tantivy winners covered the same number of query words. BM25 and
the winning word or trigram match differed. FTS5 weights frequencies inside
BM25. Tantivy multiplies its field score by the event weight. The scores
are engine-specific. The table traces the observed ranking changes without
attributing each change to a single scoring parameter.

| Question | Current FTS5 → Tantivy | What changed |
| --- | --- | --- |
| 1 | 10 → 9 | Four word matches on a long body. Event rank 26 → 24 before collapsing Sessions. |
| 2 | 7 → 6 | Two of three terms won on grams. Event rank 13 → 12. |
| 3 | 2 → 2 | The winning event changed from 4,151 to 509 bytes. All three terms won on grams. |
| 4 | 1 → 1 | Two gram winners, still first. |
| 5 | 1 → 9 | A 580-byte event with three gram winners displaced the 7,078-byte word hit. Event rank 11 became Session rank 9. Largest MRR loss. |
| 6 | 3 → 3 | Four gram winners, still third. |
| 7 | 7 → 3 | All four terms won on grams. Event rank 12 → 3. |
| 8 | 2 → 2 | Three gram winners, still second. |
| 9 | 2 → 2 | Two gram winners, still second. |
| 10 | 2 → 2 | Winning body 363 → 502 bytes, event rank 3 in both engines. |
| 11 | 2 → 2 | Winning body 1,960 → 1,776 bytes. Event rank 3 → 2, same rank after collapsing Sessions. |
| 12 | 8 → 9 | A 2,935-byte event with two gram winners replaced the 12,859-byte word hit. Event rank 12 → 22, mostly offset by duplicate Sessions. |
| 13 | 2 → 1 | Three gram winners on a short event moved it to first. |

Root rotation left the judged Session ranks unchanged. Summing reciprocal
ranks and dividing by 13 reproduces each MRR. This set is too small to
establish general quality.

## Protocol and decision

Start at `edd4245efbd276be30f7294714668e265b02bab9`, clean usage-cli
(`fts5` in the CSVs). During the campaign .18 landed as
`bebf764fbf19c4ffc81b5a98068733908e023fa7` (`short`). Repeat the
baseline there to isolate engine choice. Budget 1 pass, 1 consumed.
The earlier [profile](../recall-ledger.md) attributed 82% of sample import
time to event publication. Hypothesis for pass 1 was that moving keyword
writes from SQLite triggers to two Tantivy workers would shorten imports.
Keep all redacted bodies, filters, citations and Session ranking in SQLite.
No pruning pass. Dropping events would change the comparison.

- Linux x86_64, Ryzen AI 7 PRO 350, 16 logical CPUs, SQLite 3.46.1,
  Rust and Cargo 1.99.0. In usage-cli run
  `cargo build --release --locked --bin louiselm-recall`.
  Inside `scripts/with-scratch` freeze discovered native and proxy
  histories once under a private HOME, including a read-only OpenCode
  SQLite backup. Input size 16,432,309,866 bytes. One fresh private
  `--db` at a time, absent `--usage-db`, no model. No cache flushes or
  discarded warmups. Background host load uncontrolled.
- Run `bench --repeat 1` three times with 24 `--source codex=FILE`
  arguments, zero-based indices floor((2i+1)N/48) for i=0..23 sorted by
  size then path under .codex/sessions. 93,943,614 bytes, 9,935 events.
  Then `bench --all --repeat 4` with the five built-in queries.
  Add `--engine tantivy` for the candidate.
- Recreate the removed synthetic probe file empty and reimport just that
  path with `index --source acp=PATH`. Verify the original corpus digest
  through `eval --queries PRIVATE_FILE --k 10`. Only the scratch eval
  binary collected the extra numeric columns at the expected hit in
  `measure::score`. Benchmark binaries were uninstrumented. Each build
  first reproduced the six-event fixture with recall .375 and MRR .5.
- Check `ps -eo pid,stat,comm,args` before launch, every 0.5 s and at
  exit. Discarded the first full FTS5 attempt on 23 December after
  detecting another Recall process (3,883 polls). Removed its DB.
  **No .19 sample crossed the 18:05–20:52 CET suspension** on 23 December.
  The short runs finished by 15:32 and the discarded full attempt ended
  by 16:09. The successful retry and both later builds ran after resume,
  checking Linux CLOCK_BOOTTIME minus CLOCK_MONOTONIC for suspension
  as well as competing Recall, ctx, cass and embedding processes. The
  three accepted full runs had 4,131, 2,512 and 570 clear polls. Wrapper
  exit 0 and absence of the private root verified cleanup.

| Build | Subset median ms | Range ms | Full index delta vs original | Decision |
| --- | ---: | ---: | ---: | --- |
| Original FTS5 | 5,530.48 | 5,494.14–5,605.49 | — | Initial reference |
| Current FTS5 | 3,121.87 | 2,891.79–3,753.06 | −39.6% | Retain default |
| Pass 1 Tantivy | 1,344.55 | 1,281.83–1,372.88 | −87.4% | Reject default switch |

Require a reduction above both 10% and the observed baseline range
(111.35 ms originally, 861.27 ms on current FTS5), full confirmation and
no quality or resource regression. The candidate cleared both timing
thresholds and reduced full index time by 79.1% versus current FTS5,
with 10.6% fewer bytes. It failed the memory and MRR criteria. Stop at
1/1. Keep the requested selectable experimental engine only. No change
to the chosen engine or its substring scope from .19. Rollback scope
is the .19 diff alone. Candidate Git blobs over bebf764f include
`inverted.rs` c6211bb6, `tantivy.sql` b1f3ab19 and Cargo.lock cc92387f.

Tantivy 0.27.0 is MIT licensed. Only the mmap feature is enabled.
Unique normal packages from `cargo tree --locked -e normal --prefix none`
rose from 153 to 213 after removing duplicate markers and paths. The
lockfile grew from 247 to 307 packages. The release executable grew
from 42,454,352 to 47,796,640 bytes, including for FTS5 users.

## Checks

All builds passed `cargo fmt --check`,
`cargo clippy --all-targets --all-features --locked -- -D warnings`,
`cargo test --all-features --locked` and
`RUSTDOCFLAGS='-D warnings' cargo doc --no-deps --all-features --locked`.
86 tests at the original baseline, 88 after .18 and 91 with both engines.
The first CLI test failed on the original build with unknown `--engine`.
The candidate needed a SQLite-compatible integer position, extraction of
engine-specific opening and test formatting. All three focused tests passed
with `cargo test --locked --test recall --test recall_measure -- keyword_engines_share tantivy_`.
