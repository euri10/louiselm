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

All three times fell below target on this tiny fixture. Real histories
require a separate run. Meaning and hybrid report `model_unavailable`.
Record their first comparison with the model fingerprint when
`louiselm-recall-qtzlp.4` adds those retrieval modes.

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
