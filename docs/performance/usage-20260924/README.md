# Measure usage queries

From the repository root, start with a small synthetic dataset. Use an
owned scratch directory. Keep stdout even on failure.

```sh
bench=docs/performance/usage-20260924/benchmark.py
python3 "$bench" --sizes 63 > "${LOUISELM_SCRATCH:?}/smoke.json"
python3 "$bench" > "$LOUISELM_SCRATCH/full.json"
```

The default sizes are 2,518, 25,180 and 251,800 turns. Add `--profile`
for separate statement timings and plans. Only with permission, add
`--current "$database"` to include a private snapshot. The harness opens
the source read-only. Temporary SQL, results and snapshots are removed on
exit. Review the report before sharing. It includes aggregate shape, sizes,
timings, fingerprints and selected host metadata, including executable paths.

## Why keep the SQL reader?

The [host comparison](results.json) at `6ef32dba` found seconds of SQL
work on large synthetic summaries even with a reused connection. Launch,
transfer, decoding and headless rendering took milliseconds or less.
The CLI and embedded SQLite versions differ. The comparison cannot predict
a Rust speedup, cold-disk latency or concurrent writers. Keep the history
and query semantics. The [SQL comparison](../usage-sql-sawgo/ledger.md)
shows which duplicate work was removed.

## Failure artifacts

Redirect stdout to a JSON file when running `benchmark.py`. A failed Neovim
capture or measurement exits nonzero but emits JSON containing completed datasets
plus a `failure` record. Capture failures retain the dataset, phase and
Neovim exit status. Missing or damaged checkpoints may leave the case,
completed timings and SQLite wrapper status unknown.
SQL, result payloads, option values, process arguments and stderr are not copied
into this record; scratch data is removed.
Do not compare an artifact containing `failure` as a completed benchmark.

Measurement failures retain the active `case`, `step`, sample `iteration` when
applicable, `completed` case timings and `partial` samples for the current case.
Checkpoints are atomically replaced outside the API, decode and render timer
intervals. They identify the last observed step, not necessarily the root cause.
The bounded artifact contains at most eight cases per dataset and five samples per timing.

Measurement `category` is `query_error` (with a fixed reader `error_code`, never
its message), `callback_timeout`, `result_mismatch`, or `lua_error`. If Neovim
exits without recording a category, the process evidence determines
`process_timeout`, `process_signal` or `process_exit`. Missing or unreadable
checkpoints retain that process evidence with `progress: missing` or
`progress: unreadable`; an earlier attempt's checkpoint is never reused.
Measurement does not reuse SQLite status from capture, and a process exit or
generic reader error does not establish a SQLite timeout. The 15-second callback
and 300-second Neovim deadlines are unchanged.

`returncode` and `signal` describe the wrapped SQLite process; `wrapper_signal`
describes an interruption of the capture wrapper. A wrapper signal alone does
not prove a production timeout: its `timeout` stays null. `timeout: true` means
the existing ten-second wrapper deadline fired. `started` or `not_observed`
means completion was not captured, not success. The production five-second
deadline and successful measurement timers are unchanged. Capture timings are
diagnostic, not the unwrapped `api_ms` measurements.

Run `python3 scripts/test-usage-benchmark.py` for injected exit/signal/timeout,
malformed-result, missing/damaged-checkpoint and artifact-retention checks.
These diagnostics do not establish or fix the cause of the original
`louiselm-sawgo` capture failure or the large-history measurement failure
recorded in `louiselm-95k9o`.

## Workloads and measurement boundaries

The harness calls the shipped `RecordingStore:usage_summaries` (picker) and
`RecordingStore:usage_query` (explorer), including their validation and snapshot
guards. It captures their exact SQL once through a temporary executable on PATH;
timed calls use the real executable. No production API or Neovim function is
replaced, and no copied SQL implementation supplies the measurement.

Picker candidates vary the Model while holding the other options and Provider
fixed, using up to twelve recorded Models plus the most frequent starting tuple
if missing. This measures the store query used by the picker, excluding pending
recording flushes, Provider resolution, user input and the configured
`vim.ui.select` provider. Explorer cases cover default totals, Agent/Model/option
daily groups, joint typed filters with a UTC lower bound, the first 25 turns,
dimension discovery, a Session event timeline and one turn's events.

- `api_ms`: real asynchronous reader invocation to callback, including SQL
  construction, permissions, process launch, SQL, transport and Lua decoding.
- `sqlite_cli_ms`: captured SQL through the real CLI, stdout drained into Python;
  includes process launch, database work, serialization and transport.
- `sqlite_fresh_connection_ms`: the same SQL through Python's existing SQLite
  binding, with a new connection per sample; timer starts after opening it.
  This is **cold SQLite page cache with warm OS filesystem cache**, not cold disk.
- `sqlite_reused_connection_ms`: the same SQL on a retained connection, after
  dropping temporary tables outside the timer; the first iteration is excluded.
  Both embedded measurements include statement dispatch/fetch and SQL-generated
  JSON, but exclude process startup and CLI stdout serialization. They are an
  execution-host comparison, **not a benchmark of an unimplemented Rust host**.
- `cat_process_and_transfer_ms`: replay the captured result through `cat` and a
  pipe. Compare with `cat_empty_process_ms`; this includes process/file overhead
  and does not pretend subtraction of noisy medians precisely isolates transfer.
- `decode_ms`: actual Neovim JSON decoding (both explorer JSON layers), averaged
  over 100 decodes per sample. Picker metric-to-summary mapping remains in API time.
- `render_ms`: actual explorer `set_query` through its scheduled rendering,
  injecting an already obtained page at its public reader boundary. Includes the
  loading render, copying query state, scheduling and buffer updates. Headless
  rendering excludes terminal painting, third-party highlighting and picker UI.

There are five measured repetitions after an API warmup; warm-connection SQL has
four samples after its first execution. Raw runs, median and min/max are retained.
Runs are sequential on a working workstation, without CPU pinning, global cache
flushing or a claim of isolated-host precision. SQL versions are recorded separately.

## Fixture contract and correctness

The recorder itself creates the schema. Deterministic normalized facts then fill
it without invoking an Agent: 9 Agents, 10 Providers, 23 Models and 63 complete
typed option tuples. Options include absent fields, booleans and the string
`"false"`. Sessions grow at one per eight turns; timestamps advance ten minutes
per turn (144/day), so time-group cardinality grows with history. These are
synthetic normalized facts, not claimed ACP observations or a forecast of usage.

Every turn dispatches; every 503rd has no outcome, every 40th has no token report,
and output/thought token coverage differs from total/input coverage. Thought
tokens include measured zero. Every fifth turn has a cost baseline and increment,
split between EUR/USD. Every 997th turn changes options during the turn; every
third has a between-turn transition. This approximates the current sparse
telemetry while preserving distinctions that a fast but incorrect query could lose.

Checks assert known synthetic counts, totals, coverage, unobserved outcomes and
mixed turns. All CLI and embedded results must compare equal, including nested
JSON, cohorts and metric coverage. Every repeated API result compares exactly in
memory. The separate capture/API comparison round-trips both sides through
Neovim's same JSON encoder because it rounds floating-point values. The existing
SQL tests retain the broader currency-reset, typed-filter and malformed-input
contracts; no alternate aggregation math is proposed for production.
