# Literal tool rows in a Session buffer

Compare **5f5eae47720dc36ec4f19f2359b344546b593f88** with **5f081fdd**.
The latter adds four spaces to Markdown tool rows on first write. The
parser treats them as code. Copying a row includes the spaces. Live
review of copying and appearance remains open on `louiselm-zv2t4`.

## Protocol and decision rule

Use separate historical checkouts. Copy the
[renderer harness](../chat-markdown-20261215/README.md#reproduce) from
`5f081fdd` into the baseline. Use its Linux build, limits and
`run_markdown_sample` function from each root. The current tree lacks the
old table renderer. Use normal scheduling, highlighting and tables.
No forced collection or extra indentation edit.

```bash
run_markdown_sample measure natural 1 3
for trial in 1 2 3; do
  run_markdown_sample measure natural 3 30
done
```

Discard trial zero. Take each process's third `disposed.anon_kib` value
and divide by 1024 for MiB. Require median savings of at least 20% and
more than the baseline range of 564,288 KiB. Reject regressions beyond
baseline variation in first disposal or median cycle p95 per process.
Require the complete Lua and focused renderer checks.

## Results

| Pass | Hypothesis | Revisions and samples | Third disposal MiB (range) | Delta | Checks | Decision |
| --- | --- | --- | --- | --- | --- | --- |
| 1 of 3 | Literal rows reduce parser allocations | [5f5eae47](baseline.jsonl) to [5f081fdd](candidate.jsonl) | 1,379.0 (894.4–1,445.4) to 74.3 (66.8–78.4) | −1,335,976 KiB (−94.6%) | [Baseline](baseline-checks.txt) and [candidate](candidate-checks.txt) passed | Keep and stop. Cleared both thresholds. |

First disposal fell from 1,020.7 to 60.7 MiB and turn p95 from 228 to
175 ms. All measured cycles matched after stripping only the four spaces
on 860 tool rows. All 70 literal blocks and 42 table decorations survived.
The syntax regression originally found zero of two required blocks.
The historical focused specs covered `chat`, `chat_buffer`, `chat_tables`,
`reasoning_reload` and `shared_delegation`. The suite skipped 12 unrelated
phone cases and reported one timing note. For the current
literal-row check see `tests/ui/chat_buffer_spec.lua`.

These bursts omit idle time. They cannot establish typing latency, Model
speed or long-term aging. Do not add these savings to the
[caption comparison](../editor-memory-20261215/README.md). It measured a
different workload and baseline.

The renderer, help and test diff has SHA-256
`88fc9de1f2c4d6349be0d5c5fbc4a3d9b37746e6bdd889719c0b6166bd7a4c58`.
For rollback, isolate only those changes.

```bash
git diff --no-ext-diff --no-color --no-prefix --full-index 5f5eae47 5f081fdd -- \
  lua/louiselm/ui/chat/buffer.lua lua/louiselm/docs/vimdoc.lua \
  doc/louiselm.txt tests/ui/chat_spec.lua tests/ui/chat_tables_spec.lua | sha256sum
```
