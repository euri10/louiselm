# Full Recall and time to first picker result

Base `72e0986618cbcd44012a027ff286837c467c4c13` on main. Clean relevant
paths. Archive usage-cli and rust-toolchain.toml from that revision for the
CLI to isolate simultaneous edits. Linux x86_64, Ryzen AI 7 PRO 350, 16 CPUs,
Rust and Cargo 1.99.0, SQLite 3.46.1. Use the cached ONNX archive with
`ORT_LIB_PATH`, offline Cargo, `cargo build --release --locked --bin louiselm-recall`.
Use scripts/with-scratch, private paths, no usage attachment for the sample
or bench, normal filesystem caches and variable desktop load. E5 fingerprint
`16b0f2a71a4a6c1194d742dc05db349f07fe7b5c147703897343fe01ba3bb9d4`.

## Work selection

Read the operator's generation 1 with SQLite mode=ro. Group the eligible
users from vectors.rs by native ID and sort by count then ID. Take offset
125 then every 250th group. Copy user and agent rows for those 11 groups
into a new scratch schema retaining ordinals, Sessions, projects and bodies.
Mark ineligible user events hidden so they still terminate preceding turns.
Run `index --vectors` three times, each on a fresh copy with the same model,
no warmup. Python monotonic wall time includes process and model startup.
Check the returned count and sum of manifest spans divided by 1,536.
The unavailable /usr/bin/time invocation ran no CLI. See samples.csv.

Median 44.163 s (44.106–49.480), 8.33 turns/s or 14.54 passages/s.
A single vector for each of 1,609,751 events costs 2.47 GB and about
30.8 hours at this passage rate, before any extra chunks. Tool output
alone accounts for 2.41 billion characters. Keep the existing 88,988
eligible user turns with paired replies, header and all token-checked
chunks. Projection by turn count gives 10,679 s and 238 MB. Variation in
turn size and the small group sample limit this extrapolation.

## Picker experiment

Budget 3 passes. Measure lower time from query edit to first visible hit
including debounce. Require a median reduction above both 300 ms and
the observed baseline range of 650.82 ms. Require working previews,
hybrid delivery, cancellation and fallback. Keep no resident model.
Test the release CLI with the six-event synthetic proxy fixture and E5
in an isolated HOME. Use Neovim 0.14.0-dev+ga130e44f5a headless with
-u NONE -i NONE and the repo on runtimepath. Open the picker, replace
the search line with the fixture keyword, time with vim.uv.hrtime and
observe the result, preview and hybrid status in that order every 2 ms.
Dispose after each attempt. Two processes, one warmup then three samples
each. See picker.csv. The hybrid time is an upper bound when already
visible by the preview check. Baseline median 1,551.28 ms (1,428.67–2,079.49).

Pass 1 hypothesis: a keyword request before hybrid avoids model startup on
the first page. Roll back only the picker edits if the improvement misses
either threshold or compromises correctness.

| Pass | Production blobs | First result median (range), ms | Change | Gates | Decision |
| --- | --- | ---: | ---: | --- | --- |
| 1 | recall.lua 26761f50, recall_cli.lua 99372aa1 over base | 159.70 (155.55–163.21) | −1,391.58 ms (−89.7%) | Passed | Keep |

Preview median 164.03 ms. Hybrid status followed at median 1,645.36 ms.
The additional keyword process repeats the keyword leg and can delay
the final ordering. No model is kept alive across searches. No second
preview is needed when the top event stays the same. Navigation cancels
refinement. The candidate ran during the single-threaded scratch import.
This fixture isolates model startup and does not predict full-history
keyword time. Stop after 1 of 3 passes. First results are already within
14 ms of the 150 ms debounce. No evidence for a resident process.

Base and candidate passed StyLua, LuaLS at Warning, test-lua-runner.py,
scripts/test-lua (2,415 then 2,417 cases, 13 notes) and the four generator
checks in docs/agent-testing.md. The optional real CLI variant on base
reproduced louiselm-cxk8f. It expects three hits for a single Session.
The independent E5 timing harness observes one hit. After correcting
newline handling in the mock shell script, the two new cases failed on
base with no preview while hybrid was held. All nine scripted cases now
pass. Cargo fmt, locked all-target Clippy and rustdoc with warnings denied,
and locked all-feature tests passed on the unchanged CLI (84 tests).

## Full scratch checks

Install the model against a new private path with `models install`, then
run `bench --all --repeat 4` on that path with an absent `--usage-db`.
See bench.json and the 60 s samples in progress.csv (monotonic elapsed
seconds, SQLite and flat shard sizes). Warm timings exclude model and map
setup. Only aggregates were retained. No warmup or explicit cache flush.
Sources were live, so this is not the earlier operator snapshot.

Remove only the synthetic append probe in scratch (its vector row, event,
checkpoint and source). Run `eval --queries "$HOME/.local/state/louiselm/recall/eval-queries.json" --k 10`
with the same database and usage options. Check the corpus SHA-256,
coverage and model against bench.json. Generation 3 matches generation 1
on all three. See eval.json. Clear just the scratch vector table and
shards, time `index --vectors` twice on that same generation with Python
monotonic time, and verify SQLite manifest counts and byte spans after
each. See catchup.csv. Both runs returned 4 for the same 30 source gaps.
The standalone first pass averaged 7.67 turns/s and 16.51 passages/s.
The four Cargo checks also passed on main at edd4245e (86 tests).
