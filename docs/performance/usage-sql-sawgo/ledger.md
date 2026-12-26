# Why ungrouped summaries reuse totals

Run the comparison from this directory. It checks the accepted change against
the original on the same host and synthetic datasets.

```sh
python3 compare.py baseline.json pass-2.json summary
```

The ungrouped summary and its only row use the same cohort. Compute the
metrics once. An empty cohort still has zero rows. Otherwise there is one,
subject to limit and offset. Totals remain independent of pagination.
Grouped views, dimensions, turn pages and the picker remain controls.
Keep full validation, sparse telemetry, typed filters, mixed turns, costs
per currency and the asynchronous reader deadline.

## Decision

All three passes used the budget. The Lua suite, StyLua, LuaLS and four
generators passed for each candidate. Dataset shape, database size, output
bytes and result fingerprints matched. The comparison checks those facts
and the host metadata before judging latency. Comparing the baseline to
itself must fail the gain test with exit 1.

| Pass | Change | Result on 251,800 synthetic turns |
| --- | --- | --- |
| 1 | Skip baseline-only cost chains after validation | Reject. All four broad views gained less than 4%. |
| 2 | Reuse totals for the sole summary row | Keep. Median fell from 3,820.55 to 2,044.04 ms. Spread fell from 165.75 to 43.44 ms. Controls stayed within tolerance. |
| 3 | Drop SQL NULL baselines from cost windows | Reject. Summary gained only 9.97% over pass 2. Grouped, turn and dimension gains missed 10% against the original. |

Each targeted broad query had to beat both the original and the last
accepted baseline by more than the largest of 10% of its median, its full
sample range and 25 ms. Controls could regress by at most the largest of
10%, their range and 5 ms. Only the summary was targeted in pass 2.
These thresholds apply to this experiment. They predict neither live
latency nor peak memory.

The [first capture](pass-2-failure.log) returned a generic storage error
at the largest size. There were no final timings. Eight isolated queries
then passed. The one allowed full retry passed with the same patch,
thresholds and deadline. The cause remains unknown.

## Reproduction and gates

Use a private checkout of `c6e49ff60153a685c083c0417f512c63055d5e4a`
with [the harness patch](harness.patch). Measure the clean production
baseline, then apply [only pass 2](pass-2.patch). Use the same executables
and fixtures. Run sequentially after the gates, with no competing tests.
Set `comparison_dir` to this directory's absolute path in the current
checkout. Use `scripts/with-scratch` from the current checkout to run
the commands in the historical checkout. On another host, measure a
new baseline there before applying pass 2. Compare with that file.

Measure 2,518, 25,180 and 251,800 turns. Take five API and CLI samples
after warmup and four reused-connection samples. Judge the Neovim API.
Separate statement timings and `EXPLAIN QUERY PLAN` help explain results.
The embedded profiler uses a different SQLite build.

```sh
python3 docs/performance/usage-20260924/benchmark.py --sizes 63 --profile
python3 docs/performance/usage-20260924/benchmark.py --profile > "${LOUISELM_SCRATCH:?}/usage-sql-run.json"
python3 "${comparison_dir:?}/compare.py" \
  "$comparison_dir/baseline.json" "${LOUISELM_SCRATCH:?}/usage-sql-run.json" \
  summary

stylua --check .
lua-language-server --check . --checklevel=Warning
nvim --headless --noplugin -u ./tests/minimal_init.lua \
  -c 'lua MiniTest.run()' -c 'qa!'
./scripts/generate-api-appendix --check
./scripts/generate-luacats --check
./scripts/generate-vimdoc --check
./scripts/generate-plugin-version --check
```
