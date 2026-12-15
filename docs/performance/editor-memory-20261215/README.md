# Editor memory during history replay

This experiment covers louiselm-it8hj. The original host reached 10.6 GiB PSS.
One chat held 5,473,003 of 5,547,183 text bytes in 794 tool rows. Only totals
and counts were collected. The experiment uses generated data throughout.

## Protocol

The campaign started at 98eacc34c95f80f4f26d938ff25bf33615b9efa7 with clean
Lua and test paths. Other work in the shared checkout continued independently.
Use at most three candidates, one change at a time. Stop on two consecutive
rejections, a failed hypothesis requiring new investigation or no remaining
evidence for a further change.

The primary measure is the median anonymous PSS of the editor after the second
disposal. Require at least 20% savings exceeding the entire baseline range
of 6,200 KiB. Check first replay and first active editor PSS, combined second
active Agent PSS and the worst timer gap per trial. Reject median increases
larger than baseline variation (allow at least 1 MiB for memory counters).
Require all correctness checks to pass. Keep Markdown enabled, retain full
tool data, isolated Agent lifetimes and independent Session replies.

On Linux with Neovim v0.14.0-dev-5+ga130e44f5a (RelWithDebInfo, LuaJIT
2.1.1795877850), run from the project root. Copy this directory into the
baseline checkout for comparison. Each sample uses a fresh temporary HOME,
a 55 second timeout and a 1,153,433,600 byte address space limit per process.
Run once with markdown on each revision and with plain on the baseline as a
diagnostic control. Record six trials, discarding trial zero as warmup.

```bash
set -eo pipefail
d=docs/performance/editor-memory-20261215
mode=markdown
for trial in 0 1 2 3 4 5; do
  home=$(mktemp -d)
  env -i HOME="$home" PATH=/usr/bin:/bin LC_ALL=C.UTF-8 \
    timeout --kill-after=3 55 prlimit --as=1153433600 -- "$(asdf which nvim)" \
    --headless --noplugin -u NONE -i NONE -l "$d/measure.lua" "$mode" 2>&1 |
    jq -ces --argjson trial "$trial" 'if length == 2 then map(. + {trial:$trial})[] else error("incomplete sample") end'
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

The Markdown control suggested a cause for louiselm-it8hj. With
identical buffer bytes, turning Markdown off brought retained anonymous PSS
from 239,068 to 9,376 KiB. Shortening a title only once a standalone fold
closes still lets the parser see the full string on the initial write. The
single lever is limiting one-line tool captions to the existing 100-character
preview from the first write. Keep full titles in the transcript, inspector
and standalone completed fold. To roll back, reverse only the six named
file changes below and regenerate the help from its source.

The regression failed first on an oversized started row. Review prompted
one correctness repair before timing. A second completed event for the same
ID showed a new caption but the inspector still showed the old payload.
A statusless update also left the expanded standalone title stale. The new
assertions failed on both cases. The inspector now combines fields in event
order and both updates use the same row writer. The exported transcript and
compaction boundaries are unchanged.

The candidate diff identifier is SHA-256
`1e476c40100b8a1fef92462709e87313aaa2798fe1e858bb93ee12ef251eea32`.
Reproduce it with the following command against the candidate checkout.

```bash
git diff --no-ext-diff --no-color --no-prefix --full-index 98eacc34 -- \
  lua/louiselm/ui/chat/{buffer,init}.lua lua/louiselm/docs/vimdoc.lua \
  tests/ui/{chat,chat_buffer}_spec.lua doc/louiselm.txt | sha256sum
```

All 277 focused cases passed after repair across the chat, chat_buffer,
chat_tables, reasoning_reload and shared_delegation specs. Run each with
`./scripts/test-lua tests/ui/<name>_spec.lua`.

## Results

The table gives medians and full observed ranges across five measured
processes. PSS is anonymous memory in KiB. Each timer value is the larger
gap across that process's two cycles.

| Measure | Baseline | Markdown off control | Candidate 1 |
| --- | ---: | ---: | ---: |
| Chat bytes at replay | 147,753 | 147,753 | 15,861 |
| Editor after first replay | 41,548 (41,532–41,624) | 6,820 (6,784–7,012) | 11,316 (11,156–11,340) |
| Editor during first active cycle | 235,648 (231,748–235,656) | 8,132 (8,096–8,264) | 34,592 (34,436–36,504) |
| Editor after first disposal | 235,652 (231,752–235,660) | 7,984 (7,948–8,112) | 34,600 (34,444–36,512) |
| Editor after second disposal | 239,068 (233,656–239,856) | 9,376 (9,184–9,644) | 37,560 (36,492–38,480) |
| Both Agents during second active cycle | 3,620 (3,616–3,628) | 3,620 (3,616–3,628) | 3,612 (3,608–3,624) |
| Worst timer gap in ms | 157 (153–178) | 20 (17–23) | 37 (25–43) |

| Pass | Hypothesis and change | Base and candidate | Raw data | Median and range in KiB | Delta | Checks | Decision |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | Long tool titles drive Markdown memory use. Bound captions on entry. | 98eacc34 to diff 1e476c40 above | [Baseline](baseline.jsonl), [control](plain.jsonl), [candidate](candidate-1.jsonl) | 239,068 (233,656–239,856) to 37,560 (36,492–38,480) | −201,508 KiB (−84.3%) | [Baseline](baseline-checks.txt) and [candidate](candidate-1-checks.txt) passed | Keep. Both thresholds cleared and all guard metrics improved or remained within noise. |

The full suite reported 2,177 cases before and 2,178 after with zero failures
and the same 13 notes. Twelve phone checks require separate native or
isolated fixtures and one Session-control check reports timing.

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

Stopped after one of three allowed passes. This isolates a repeatable cost
of oversized tool captions. Residual memory can reflect retained native
allocations and allocator reuse. These samples cannot distinguish them or
attribute the entire original host footprint. A further change needs a profile
of the remaining cost. The next check is a comparable fresh editor with the
maintainer's plugins and resumed Sessions, including inspection, expanded
standalone titles, drafts and handback under concurrent work.
