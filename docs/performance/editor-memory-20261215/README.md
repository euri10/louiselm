# Editor memory during history replay

Compare **98eacc34c95f80f4f26d938ff25bf33615b9efa7** with **8ae47ad0**.
Limiting tool captions to 100 characters on first write cut retained
memory. The transcript, inspector and expanded standalone completed fold
keep the full title. This synthetic replay cannot explain all live memory
use. The concurrent Session check remains open on `louiselm-it8hj`.

## Protocol

Allow up to three candidates, one change each. Stop on two consecutive
rejections, a failed hypothesis needing investigation or insufficient
evidence for another change.

The primary measure is the median anonymous PSS of the editor after the second
disposal. Require at least 20% savings exceeding the entire baseline range
of 6,200 KiB. Check first replay and first active editor PSS, combined second
active Agent PSS and the worst timer gap per trial. Reject median increases
larger than baseline variation (allow at least 1 MiB for memory counters).
Require all correctness checks to pass. Keep Markdown enabled, retain full
tool data, isolated Agent lifetimes and independent Session replies.

On Linux with Neovim v0.14.0-dev-5+ga130e44f5a (RelWithDebInfo, LuaJIT
2.1.1795877850), run from the project root. Copy this directory from
`8ae47ad0` into the isolated baseline checkout. Give each trial its own
home, a 55-second timeout and an address space limit of 1,153,433,600
bytes per process. Use `mode=markdown` on both revisions. Repeat with
`mode=plain` on the baseline. Discard trial zero as warmup.

```bash
set -eo pipefail
d=docs/performance/editor-memory-20261215
mode=markdown
run_editor_trial() (
  set -eu
  trial_home=$(mktemp -d)
  trap 'rm -rf -- "$trial_home"' EXIT
  env -i HOME="$trial_home" TMPDIR="$trial_home" PATH=/usr/bin:/bin LC_ALL=C.UTF-8 \
    timeout --kill-after=3 55 prlimit --as=1153433600 -- "$(asdf which nvim)" \
    --headless --noplugin -u NONE -i NONE -l "$d/measure.lua" "$mode" 2>&1 |
    jq -ces --argjson trial "$1" 'if length == 2 then map(. + {trial:$trial})[] else error("incomplete sample") end'
)
for trial in 0 1 2 3 4 5; do
  run_editor_trial "$trial"
done
```

Each process performs two cycles. Each loads a Session with six groups of
20 completed calls, late updates and 1,201–1,203 byte punctuation-heavy titles.
It verifies 120 full titles, attaches a delegated background Session and runs
five pairs of concurrent prompts. Each reply must complete. Both mock Agent
processes must exit and the Session registry must empty before the final
sample. There are no task subprocesses. No forced garbage collection is used.

The JSON lines report Linux smaps_rollup Pss_Anon and Pss_File separately
for the editor and each Agent in KiB. The Lua count is part of editor memory.
Timestamps are cumulative milliseconds. Replay, each prompt pair and disposal
get 50 ms to settle. A 10 ms timer measures event loop gaps through active work.
The machine was shared with other workloads, so timings are indicative.

## Candidate 1

With the same buffer bytes, disabling Markdown cut second-disposal
memory from 239,068 to 9,376 KiB. Shortening a caption only when the fold
closes still exposes the full title to the parser. Keep Markdown enabled
and bound the caption immediately. Preserve export and compaction boundaries.

Check the started row, repeated completion and statusless updates.
They exposed oversized captions, stale inspector data and a stale expanded
title. Combine fields in event order and use the same row writer.
For rollback, reverse only these six changes and regenerate the help.

The candidate diff identifier is SHA-256
`1e476c40100b8a1fef92462709e87313aaa2798fe1e858bb93ee12ef251eea32`.
Reproduce it with the following command against the candidate checkout.

```bash
git diff --no-ext-diff --no-color --no-prefix --full-index 98eacc34 8ae47ad0 -- \
  lua/louiselm/ui/chat/{buffer,init}.lua lua/louiselm/docs/vimdoc.lua \
  tests/ui/{chat,chat_buffer}_spec.lua doc/louiselm.txt | sha256sum
```

The historical focused specs were `chat`, `chat_buffer`, `chat_tables`,
`reasoning_reload` and `shared_delegation`. Run each on those revisions with
`./scripts/test-lua tests/ui/<name>_spec.lua`. The current tree no longer
has `chat_tables`.

## Results

Compare the five measured processes. Use the larger timer gap from the
two cycles in each. The suite skipped 12 phone cases
requiring separate fixtures. It cannot establish physical acceptance.

| Pass | Hypothesis and change | Base and candidate | Raw data | Median and range in KiB | Delta | Checks | Decision |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | Long tool titles drive Markdown memory use. Bound captions on entry. | 98eacc34 to diff 1e476c40 above | [Baseline](baseline.jsonl), [control](plain.jsonl), [candidate](candidate-1.jsonl) | 239,068 (233,656–239,856) to 37,560 (36,492–38,480) | −201,508 KiB (−84.3%) | [Baseline](baseline-checks.txt) and [candidate](candidate-1-checks.txt) passed | Keep. Both thresholds cleared and all guard metrics improved or remained within noise. |

## Additional checks and limits

Two single-process checks used copies of the fixture with Markdown enabled
on the candidate. They test scale and duration separately and are excluded
from the comparison above.

- [Larger history](scaled.jsonl) used 794 calls with 230 repetitions per title
  (5,480,874 bytes of titles). Close the last partial group with a reply and
  change both count assertions in measure.lua from 120 to 794. The chat
  contained 104,767 rendered bytes. After disposal the editor held 339,196
  then 343,264 KiB. The maximum timer gap was 208 ms.
- [Longer interaction](long.jsonl) changed five prompt pairs to 25 in
  measure.lua with the original 120 tools. After disposal the editor held
  55,076 then 63,852 KiB. The maximum timer gap was 58 ms.

Stop after one of three passes. Another change needs a profile.
These results cannot distinguish retained native allocations from
allocator reuse. Check a fresh editor with the maintainer's plugins and
resumed Sessions. Include inspection, expanded standalone titles, drafts
and handback under concurrent work. The separate
[indentation trial](../tool-indent-20261215/README.md) used a different
workload.
