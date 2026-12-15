# Which part of chat rendering costs memory?

The root Markdown parser alone reproduced the growth in Neovim with no
LouiseLM loaded. Ordinary paragraphs containing punctuation-heavy commands
were expensive to parse again after even a one-line edit. Keeping tool rows
literal cut this cost dramatically. A custom grammar looks premature.

This is the follow-up to louiselm-it8hj, tracked in louiselm-it8hj.2.
Only the experiments run different renderers. No editor settings, installed
files or user histories were used or changed.

For the later implementation, see tool-indent-20261215. On that build
the renderer already indents tool rows. The harness detects those rows,
normalizes only their prefix when comparing digests and skips the extra
edit in the literal control. Use the original revision below for the
historical comparison and copy the harness directory into that checkout.

## Reproduce

Run the following from the repository root on Linux. Use an absolute Neovim
executable. The tests used `$(asdf which nvim)` for Neovim
v0.14.0-dev-5+ga130e44f5a, RelWithDebInfo with LuaJIT 2.1.1795877850,
on a shared 16-thread machine with 27 GiB RAM. Each invocation gets a
temporary HOME, a 140-second timeout and a 2.5 GiB address space limit.

```bash
d=docs/performance/chat-markdown-20261215
nv=$(asdf which nvim)
run_markdown_sample() (
  set -eu
  trial_home=$(mktemp -d)
  trap 'rm -rf -- "$trial_home"' EXIT
  env -i HOME="$trial_home" PATH=/usr/bin:/bin LC_ALL=C.UTF-8 \
    timeout --kill-after=3 140 prlimit --as=2684354560 -- "$nv" \
    --headless --noplugin -u NONE -i NONE -l "$d/$1.lua" "${@:2}" 2>&1
)

# A quick check, then a long run with three open/close cycles.
run_markdown_sample probe head
run_markdown_sample probe indent
run_markdown_sample measure natural 3 30
run_markdown_sample measure literal 3 30
```

The last two arguments to `measure` are cycles per process and turns per
cycle. Every completed cycle prints one JSON object. Compare the digest of
the original chat across modes. In `literal`, compare `normalized_digest`,
which removes only the four added spaces from tool captions. One warmup
per mode used one cycle of three turns. Three fresh processes per mode
followed, each doing three cycles of 30 turns. Trial zero is warmup.
Memory is anonymous proportional set size (Pss_Anon) from smaps_rollup in
KiB, shown here in MiB. The Lua count is part of that number. The harness
also records file-backed PSS and rejects swap in the measured process.

## Stock Neovim control

`probe.lua` loads no plugins. It creates 800 generated tool lines in 40
groups, parses once, then alternates a single status line 40 times and
checks the entire text returns to its starting value. There is no redraw,
highlighting or table code. Only the Markdown root is parsed. The original
buffer is 95,791 bytes. The two letter controls preserve its exact byte
count. The time column includes all 40 edits and parses. Medians of three
fresh processes follow one warmup, with raw samples in `probe.jsonl`.

| Mode | Change | Start MiB | End MiB | Time in ms |
| --- | --- | ---: | ---: | ---: |
| plain | Edit without a parser | 1.7 | 1.7 | <1 |
| idle | Parse without edits | 7.7 | 7.8 | <1 |
| head | Edit the first line | 7.7 | 229.8 | 1,046 |
| tail | Edit the last line | 7.7 | 229.8 | 883 |
| label | Replace the bracketed label | 7.7 | 226.1 | 993 |
| words | Keep the label, replace the rest with letters | 3.0 | 33.6 | 168 |
| letters | Replace the entire tool row with letters | 2.6 | 13.7 | 43 |
| indent | Indent tool rows by four spaces | 7.8 | 16.9 | 35 |
| fence | Fence each group as code | 7.7 | 17.1 | 54 |
| collect | Force Lua collection after every root parse | 7.7 | 13.4 | 1,949 |

The location of a small edit made little difference to retained memory.
Simply renaming the tool label did little. Syntax and the timing of
collection mattered. These measurements do not identify a particular
native allocation or establish an unbounded leak. Forcing collection on
every edit was slower. No production code requests it.

## Renderer replay

`measure.lua` drives the real ChatBuffer renderer from deterministic event
data without any Agent process, network or disk log. Every cycle replays
40 prompts containing 20 completed calls each, followed by titleless updates.
The tool titles contain about 5.5 MB of synthetic command text before
LouiseLM takes the 100-character previews. Replies include prose, Lua
fences and a pipe table every fifth turn. The first four redraws each
cover ten groups.

Next, 16 header updates alternate running and ready. Their final text must
match the original digest. Then 30 turns each add a prompt, two tools,
three streamed reply chunks and five redraws. At an assumed one turn per
two minutes this covers three hours of activity across three independent
histories. It skips idle time. It cannot test wall-clock aging. After each
cycle both buffers are deleted, checked for invalidation and given 50 ms
to settle. A new cycle reuses the process. Each measured chat ends with
860 tool rows, 14 tables and 120,910 bytes before optional indentation.
All completed cycles matched the same normalized digest. Each table mode
verified 42 decorations.

`controls.jsonl` contains the first comparison. These are medians after the
initial replay, after the fixed-size header edits and after each indicated
disposal. Up to two separate processes ran concurrently. The mix of
native allocations, Lua collection and scheduling makes the modes
non-additive. Subtracting two columns cannot price a single feature.

| Mode | Work performed | Replay MiB | Header MiB | Close 1 MiB | Close 3 MiB |
| --- | --- | ---: | ---: | ---: | ---: |
| plain | Text and folds only | 9.5 | 9.9 | 10.4 | 16.3 |
| root | Root Markdown parse | 21.5 | 118.3 | 1,068.0 | 1,643.7 |
| root_gc | Root plus collection every two streamed turns | 21.5 | 118.3 | 178.9 | 196.9 |
| parse | Root plus visible inline and code languages | 22.9 | 110.2 | 191.1 | 229.5 |
| highlight | Parse plus native highlighting | 25.0 | 94.1 | 193.6 | 235.9 |
| tables | Root plus table renderer only | 24.7 | 121.8 | 1,074.6 | Guard reached |
| full | Highlighting and tables, explicit parse | 28.1 | 127.0 | 703.7 | 1,100.7 |
| replies | Highlighting and tables on just the replies | 11.8 | 12.0 | 33.9 | 42.1 |
| natural | Normal LouiseLM scheduling | 27.9 | 126.5 | 882.8 | 942.0 |
| literal | Normal scheduling plus indented tool rows | 22.2 | 29.0 | 62.5 | 76.3 |

Two of three tables-only processes exceeded the 2,100,000 KiB guard
during cycle three. Their records stop there. The one completion retained
2,040.7 MiB. A separate root-only pilot with 90 uninterrupted turns also
reached the guard. Keeping the same three shorter cycles for all modes
lets us compare reuse after disposal.

An asynchronous pilot sometimes raced the scheduled table refresh while
waiting for a valid root. The controlled modes explicitly parse before
redraw. The natural and literal modes instead leave Neovim and LouiseLM
in charge of scheduling. The reply projection keeps the original unparsed
chat and renders the assistant chunks in a second visible scratch buffer.
The corresponding viewport stays blank in other modes. That experiment
does not transfer highlights back into the editable chat. The literal
experiment pays for an additional insertion on each tool row and verifies
that Markdown recognized all 70 groups as indented code blocks.

## Repeat comparison

One literal run had a cycle with a p95 of 860 ms. To check for load and
order effects, `paired.jsonl` repeats the four relevant controls sequentially
using the final experimental harness. Each row in this order represents four fresh
processes, with three cycles per process.

1. natural, literal, replies, full
2. replies, full, literal, natural
3. literal, natural, full, replies

The table gives medians and the minimum and maximum across the three
processes per mode. Retained memory is measured after cycle three. Per
turn time covers both tool events for each of two tools, the prompt, three
chunks, header changes, five redraws and the one-millisecond waits. Each
process contributes its median of the three cycle p95s. This is a burst
of work, not a measure of keystroke or network latency. Compare the first
pair to each other and the second pair to each other.

| Pair | Mode | Retained MiB | Per-turn p95 in ms |
| --- | --- | ---: | ---: |
| Normal scheduling | natural | 1,320.8 (1,056.8–1,409.9) | 350 (333–390) |
| Normal scheduling | literal | 69.4 (69.1–80.9) | 197 (186–242) |
| Explicit parse | full | 869.2 (773.3–1,002.9) | 418 (372–672) |
| Explicit parse | replies | 42.0 (39.6–42.2) | 24 (22–27) |

The indentation experiment reduced median retained memory by 94.7%
and turn p95 by 43.7%. The reply projection reduced them by 95.2% and
94.3% against its own control. Both comparisons cleared the entire
observed range of the corresponding baseline.

## Decision and provenance

The simplest next trial is literal formatting with the existing parser,
tracked in louiselm-zv2t4. It has a visible cost. Indentation changes
copied rows and may interact with nearby reasoning, lists or fences.
The separate reply viewport is promising for speed but by itself cannot
validate navigation, table inspection or highlighting in the original
buffer. A custom grammar for the wire protocol would also need a way to
map events to edited buffer locations. The experiment supplies no evidence
that the extra dependency is needed.

This was a diagnostic study at 5268898f6bf6b1b7fcb29a040b31fb33e6dc8018.
There was no initial Lua or test diff. The replay used an archive of the
revision's Lua tree to isolate concurrent work. The initial controls used
measure.lua at SHA-256 `e69d38592b331acc214623cd227c78ca20f9aee3a7be100b04be6b43c0a58c74`
before adding the literal arm and normalized digest check. The literal
arm and repeat comparison used the experimental version with SHA-256
`046f26e11aacaeb2ca04015095842e7ca5675de1bd8b94861fecbf503366a17c`.
The raw data includes the earlier 90-turn sizing pilot in `pilot.txt`.

The baseline and the isolated checkout with both harnesses passed the
gates in `checks.txt`. The Lua suite reported 2,178 cases with zero failures
and 13 notes. The diagnostic work consumed zero of three production
optimization passes. No runtime patch was evaluated for release. We
stopped after isolating the cost and testing two alternatives. Lower
memory and shorter turns are preferred. A future shipping decision
requires gains above the observed variation, correctness checks and live
confirmation on real histories. Timing on this shared host varies enough
that these samples cannot predict a particular user's latency.
