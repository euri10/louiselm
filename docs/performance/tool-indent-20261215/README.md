# Literal tool rows in a Session buffer

For louiselm-zv2t4, use the normal renderer on 5f5eae47720dc36ec4f19f2359b344546b593f88.
A clean local checkout isolates the existing work on Session lifecycle and
help. The only extra baseline inputs were the previous chat-markdown-20261215
harness with its count and digest checks extended to recognize indentation
from the actual renderer. No additional syntax or parsing dependency.

## Protocol and decision rule

Run the previous study's `measure natural` command with one warmup of
one cycle and three turns, then three fresh processes of three cycles and
30 turns each. All runs use the same headless Neovim, workload and memory
limits as chat-markdown-20261215. This approximates three hours at one turn
per two minutes by skipping idle time. There is no forced collection or
experimental input rewriting. Verify the normalized transcript digest,
the parser's code blocks and table decorations.

The primary metric is median editor Pss_Anon after the third disposal,
lower is better. Require at least 20% savings exceeding the observed
baseline range of 564,288 KiB. Check the first disposal and median of
the three per-cycle p95 turn times for each trial, rejecting a regression
beyond the corresponding baseline range. Require the complete Lua gates
and the focused renderer checks. Maximum three candidate passes.

## Pass one

Hypothesis from the stock Neovim probe in louiselm-it8hj.2: formatting
tool commands as literal code from their first write should reduce native
allocations through normal Markdown parsing. Keep all other inputs,
the highlighter and the table renderer active. Roll back only the tool
indentation, tests and corresponding help hunks if rejected. The new
syntax regression initially found zero of the two expected blocks.

## Results

Keep pass one. The primary metric fell by 1,335,976 KiB, or 94.6%.
The gain cleared both thresholds. Stop after one of three allowed passes.
All measured cycles matched the same transcript digest after removing only
the indentation from the 860 generated tool rows. Markdown recognized all
70 groups as literal blocks. The 42 table decorations remained intact.

| Measure | Baseline median (min–max) | New median (min–max) |
| --- | ---: | ---: |
| First disposal, MiB | 1,020.7 (844.7–1,034.3) | 60.7 (58.2–62.2) |
| Third disposal, MiB | 1,379.0 (894.4–1,445.4) | 74.3 (66.8–78.4) |
| Turn p95, ms | 228 (211–260) | 175 (168–176) |
| Total streaming time, seconds | 18.225 (18.139–18.362) | 13.313 (13.291–13.881) |

Raw trials in `baseline.jsonl` and `candidate.jsonl` include warmup as trial
zero. Read the third cycle's disposed.anon_kib value once per measured
trial and divide by 1024. Take the median cycle p95 per process before
comparing trials. These are renderer bursts on a shared machine, so the
timings do not measure typing latency, model speed or long-term aging.

`baseline-checks.txt` and `candidate-checks.txt` record the gates. The 279
focused cases across chat, chat_buffer, chat_tables, reasoning_reload and
shared_delegation passed. The full suite reported 2,180 cases, zero
failures, 12 unrelated phone skips and one timing note.

The renderer, help and test diff has SHA-256
`88fc9de1f2c4d6349be0d5c5fbc4a3d9b37746e6bdd889719c0b6166bd7a4c58`.
Reproduce from the implementation checkout with the following command.

```bash
git diff --no-ext-diff --no-color --no-prefix --full-index 5f5eae47 HEAD -- \
  lua/louiselm/ui/chat/buffer.lua lua/louiselm/docs/vimdoc.lua \
  doc/louiselm.txt tests/ui/chat_spec.lua tests/ui/chat_tables_spec.lua | sha256sum
```

For the baseline copy the chat-markdown-20261215 harness from the
implementation checkout into a checkout of 5f5eae47. For both builds use
Neovim v0.14.0-dev-5+ga130e44f5a, RelWithDebInfo with LuaJIT 2.1.1795877850,
on Linux and the `run_markdown_sample` function in that harness's README.

```bash
run_markdown_sample measure natural 1 3
for trial in 1 2 3; do
  run_markdown_sample measure natural 3 30
done
```
