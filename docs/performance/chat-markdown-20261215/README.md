# Why Markdown tool rows are literal

Use [probe.lua](probe.lua) to isolate stock Neovim. To replay the old
LouiseLM renderer, use **5268898f6bf6b1b7fcb29a040b31fb33e6dc8018**
with the harness below. [measure.lua](measure.lua) imports
`louiselm.ui.chat.tables`, which no longer exists on the current branch.

The root Markdown parser alone reproduced the memory growth after a
one-line edit. Indenting punctuation-heavy tool rows worked with the
existing parser. [The implementation](../tool-indent-20261215/README.md)
landed in `5f081fdd`. This study (`louiselm-it8hj.2`) only diagnosed the
cost. It used zero of three production passes.

## Reproduce

On Linux, use the absolute path to Neovim. The recorded build was
v0.14.0-dev-5+ga130e44f5a, RelWithDebInfo with LuaJIT 2.1.1795877850,
on a shared 16-thread machine with 27 GiB RAM. Run from the repository
root in Bash. Each sample has its own home, 140 seconds and 2.5 GiB
of address space. The probe needs no checkout of the old renderer.

```bash
d=docs/performance/chat-markdown-20261215
nv=$(asdf which nvim)
run_markdown_sample() (
  set -eu
  trial_home=$(mktemp -d)
  trap 'rm -rf -- "$trial_home"' EXIT
  env -i HOME="$trial_home" TMPDIR="$trial_home" PATH=/usr/bin:/bin LC_ALL=C.UTF-8 \
    timeout --kill-after=3 140 prlimit --as=2684354560 -- "$nv" \
    --headless --noplugin -u NONE -i NONE -l "$d/$1.lua" "${@:2}" 2>&1
)

run_markdown_sample probe head
run_markdown_sample probe indent
```

For the renderer, copy the harness directory from `5f081fdd` into an
isolated checkout of `5268898f`. Change to that root and use the same
function. Arguments after the mode give cycles per process and turns per
cycle. Warm up each mode with one cycle of three turns. Run three fresh
processes per mode, each with three cycles of 30 turns.

```bash
run_markdown_sample measure natural 1 3
run_markdown_sample measure literal 1 3
run_markdown_sample measure natural 3 30
run_markdown_sample measure literal 3 30
```

Expect one JSON object per complete cycle. Discard trial zero. Compare
`digest` with `normalized_digest` for indented output. Normalization strips
only the four spaces on tool captions. Linux `smaps_rollup` reports
`Pss_Anon` in KiB including Lua. The replay records file-backed PSS
separately. Missing counters, swap or anonymous PSS at or above 2,100,000
KiB stop the replay.

## Stock Neovim control

The [probe samples](probe.jsonl) cover 800 generated rows in 40 groups.
Parse the root once, then alternate one status line 40 times. Require the
original text at the end. No redraw, highlights or table renderer run.
Use one warmup and three fresh processes per mode.

- Compare `head` and `tail` against `plain` (no parser) and `idle` (no edits).
  Editing either end retained about 230 MiB.
- `label` changes the label. `words` and `letters` replace the body or
  entire row while preserving byte count. Syntax mattered more than labels.
- `indent` and `fence` each retained about 17 MiB. `collect` forced Lua
  collection after every root parse and cost more time.

This identifies neither a specific allocation nor an unbounded leak.

## Renderer replay

Each cycle uses synthetic events without an Agent, network or disk log.
Do not use installed files or user histories.

1. Replay 40 prompts of 20 completed tools with late titleless updates.
   The 100-character captions represent about 5.5 MB of commands. Include
   prose, Lua fences and a table every fifth turn. Redraw every ten prompts.
2. Alternate running and ready 16 times. Require the original digest.
3. Add 30 prompts with two tools, three streamed chunks and five redraws
   each. Verify 860 tool rows, 70 literal blocks for indentation and 42
   decorations in table modes. Verify disposal of both buffers and wait
   50 ms before sampling. Reuse the process for the next cycle.

[Controls](controls.jsonl) compare text and folds (`plain`), root parsing
(`root`), collection every two turns (`root_gc`), injected languages
(`parse`), highlighting (`highlight`) and tables alone (`tables`).
Up to two processes ran together. Two of three tables-only trials hit the
guard in cycle three. A 90-turn uninterrupted root [pilot](pilot.txt) also
hit it. Keep the shorter cycles. Costs overlap and cannot be added.

## Repeat comparison

The [sequential repeats](paired.jsonl) check order and load. Run each row
in order, one process per mode.

1. natural, literal, replies, full
2. replies, full, literal, natural
3. literal, natural, full, replies

Compare only within a pair. With normal scheduling, `literal` adds a
four-space edit to `natural`. With explicit parsing before redraw to avoid
a scheduled table refresh race, `full` renders the whole chat and `replies`
parses only chunks in a second visible buffer. Other modes leave it blank.
The reply projection cannot establish highlighting, table inspection or
navigation in the original buffer.

Take the median and range of third-disposal memory and of each process's
median cycle p95. Turn times include the one-millisecond redraw waits.
These bursts skip idle time and cannot measure aging, typing or network
latency.

| Pair | Mode | Retained MiB | Turn p95 (ms) |
| --- | --- | ---: | ---: |
| Normal | natural | 1,320.8 (1,056.8–1,409.9) | 350 (333–390) |
| Normal | literal | 69.4 (69.1–80.9) | 197 (186–242) |
| Explicit | full | 869.2 (773.3–1,002.9) | 418 (372–672) |
| Explicit | replies | 42.0 (39.6–42.2) | 24 (22–27) |

## Decision and provenance

Both comparisons cleared their baseline ranges for lower memory and time.
Indentation keeps one buffer but changes copied rows. Live review must
cover adjacent reasoning, lists and fences. [Checks](checks.txt) passed
on the clean baseline and isolated harness. The improvements need separate
correctness and live checks on real histories.

The historical `measure.lua` SHA-256 values identify different harnesses.

- Initial controls before the literal mode and normalization used
  `e69d38592b331acc214623cd227c78ca20f9aee3a7be100b04be6b43c0a58c74`.
- Literal and repeat comparisons used
  `046f26e11aacaeb2ca04015095842e7ca5675de1bd8b94861fecbf503366a17c`.
- The retained version from `5f081fdd` also recognizes rows already
  indented by the renderer and skips the extra edit. Its SHA-256 is
  `7c32ea89ea48bb9532eb01d177b59db0db499a8a85051df069d858362c064160`.
