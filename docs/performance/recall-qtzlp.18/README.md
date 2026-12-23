# Short-event substring search · louiselm-recall-qtzlp.18

Budget 1 candidate, 1 consumed. Start at `edd4245efbd276be30f7294714668e265b02bab9`
with a clean usage-cli. Minimize index bytes and full import time on
frozen operator histories. Preserve all word search and measure substring losses.

## Selection

An initial length-only SQLite read of generation 1 (read-only, immutable)
found 1,494,217 of 1,609,751 events at or below 4,096 UTF-8 bytes.
That covers 587,025 of 602,354 calls and 243,131 of 339,170 outputs,
but only 696,841,071 of 3,079,660,634 bytes overall. A 2 KiB cap would
miss over 7% of tool calls. 4 KiB is the first power of two covering
at least 95% of each observed non-output kind. Use a single inclusive
cap on redacted events. No slicing or parsing embedded paths in longer text.

## Protocol

Linux x86_64, Ryzen AI 7 PRO 350, 16 CPUs, SQLite 3.46.1, Rust and
Cargo 1.99.0. In usage-cli, `cargo build --release --locked --bin louiselm-recall`.
One scripts/with-scratch root, private HOME containing a frozen copy of
discovered histories including a read-only SQLite backup of OpenCode.
Use the same paths and a fresh private DB per run, no model, missing usage DB.
No cache flushes or warmups. Check `ps -eo pid,comm,args` before launch,
every second and at completion. Wait while another Recall, ctx or embedding
job runs. Discard overlapping samples. Other system load uncontrolled.

- Smoke check with `bench --source acp=transcript/tests/proxy --repeat 1`
  and fixture eval. Six expected events, matching fixture hash, 0.375 recall,
  0.5 MRR, equal corpus and coverage after probe removal.
- Three `bench --repeat 1` runs with 24 `--source codex=FILE` arguments.
  Take zero-based positions floor((2i+1)N/48) for i=0..23 from N session
  files sorted by size then path (93,707,275 bytes). Before changing code,
  require median full_index_ms reduction above both 10% and the baseline
  range of 165.81 ms. Require smaller files, full confirmation, consistent
  event digests and coverage, and check full peak RSS and private quality.
- Initially one `bench --all --repeat 1` per build. Delete the synthetic probe event,
  checkpoint and source by exact probe path in scratch. Check generation 3
  against generation 1 by indexed corpus SHA-256 and coverage. Run
  `eval --queries ~/.local/state/louiselm/recall/eval-queries.json --k 10`
  with the frozen copy, then each question alone in original order.
  Remove each DB before the next run.

## Pass 1

At `3957caa0` usage-cli remains identical to `edd4245e`. The hypothesis was that
removing 77% of the bytes from the larger FTS index at its external
content view would cut both publish cost and disk use while retaining whole
words. Reuse the view for insert, update, delete and rebuild.
Rollback only the schema, version check, documentation and dedicated tests
in this patch if rejected. No tokenizer or rank weight change.

Frozen distribution from `length(CAST(body AS BLOB))` on all redacted
events, nearest ranks. No plan rows in this snapshot.

| Kind | Events | p50 | p90 | p95 | p99 | Max | ≤4096 events | ≤4096 bytes summed | All bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| agent | 128951 | 255 | 631 | 1126 | 2442 | 34043 | 128617 | 45330269 | 47746926 |
| thought | 444362 | 53 | 158 | 344 | 1016 | 58035 | 444035 | 43564507 | 46033284 |
| tool_call | 603593 | 384 | 1603 | 2638 | 6751 | 2894539 | 588226 | 349460556 | 474040354 |
| tool_output | 339883 | 1051 | 16712 | 27840 | 40153 | 15930765 | 243600 | 216886937 | 2421738312 |
| user | 95281 | 95 | 2303 | 4025 | 12087 | 504093 | 91767 | 43121626 | 96159515 |
| total | 1612070 | 235 | 2601 | 6886 | 29489 | 15930765 | 1496245 | 698363895 | 3085718391 |

## Verification

Run from usage-cli on each build.

```sh
cargo fmt --check
cargo clippy --all-targets --all-features --locked -- -D warnings
cargo test --all-features --locked
RUSTDOCFLAGS='-D warnings' cargo doc --no-deps --all-features --locked
```

All passed on base (86 tests) and candidate (88). Both new tests failed
on base via `cargo test --locked --test recall trigram_scope`. A 4,097-byte
output still matched a command fragment and a schema 2 read exited 0.
Candidate passed `cargo test --locked --test recall --test recall_measure`
(32 tests). On a schema 2 fixture made by the base binary, candidate
search and index --rebuild both exited 3 with new --db guidance and kept
the file byte-identical.

Synthetic CLI checks in
`trigram_scope_follows_body_bytes_through_replacement_and_forget` use a
multibyte character to distinguish UTF-8 bytes from characters. Counts are
queries that return the expected event. The four fragments cover a command,
a path crossing a slash, an identifier crossing an underscore and an error
code. The two whole terms are the identifier and error code.

| Tool output | Base fragments | Candidate fragments | Whole terms on both |
| --- | ---: | ---: | ---: |
| 4,096 bytes | 4/4 | 4/4 | 2/2 |
| Replaced with 4,097 bytes | 4/4 | 0/4 | 2/2 |
| After forget of another Session | 4/4 | 0/4 | 2/2 |
| Replaced with 4,096 bytes | 4/4 | 4/4 | 2/2 |

The first full pair showed 7,045,120 bytes higher peak RSS (+1.76%)
despite a decrease in the subset. To check for a reproducible resource
regression, extend to three full runs per build on the same frozen inputs.
Use candidate then base, then base then candidate. Compare medians including
the original pair. Repeat bench only, checking the same digest and coverage,
without repeating question scoring on the same data. The extra measurements
use identical binaries and no additional candidate. Require no increase
in median full RSS.

## Keyword quality

Both private eval runs exited 0 with matching generation 1 corpus and
coverage after probe removal. Recall@10 rose from 12/13 to 13/13 and MRR
from 0.401282 to 0.449542. First relevant ranks improved on question
5 (2 → 1), 8 (3 → 2) and 12 (12 → 8). They worsened on 2 (5 → 7)
and 7 (6 → 7). The other eight scores were unchanged. Only question 12
crossed the cutoff. See [per-question scores](questions.csv). This small
judged set does not establish general quality or measure the fragment
losses above. Semantic and hybrid reported `model_unavailable`.

## Discarded attempts

- The process guard interrupted two base full imports, one for a concurrent
  vector index and one for another full benchmark. Removed both partial DBs
  and restarted on the same inputs. A short schema compatibility check ran
  during candidate subset trial 3. Exclude that trial and use replacement 4.
- The operator reported suspension around 18:05–20:52 CET on 2026-12-23.
  Discard **base full 2, base full 3 and candidate full 3** from the first
  repeat sequence. Base 2 was active at 18:23, base 3 followed, and
  candidate 3 started at 19:13 and was still running after resume. Stopped
  it and removed its partial DB. Candidate 2 ended around 17:53, before the
  window. The first pair, subset and eval also preceded the window.
  Reran the three affected samples from scratch after 20:52, in order.
  Checked for additional suspensions using the change in Linux
  CLOCK_BOOTTIME minus CLOCK_MONOTONIC alongside the process guard.
- Two further process overlaps interrupted the replacement base 2.
  Discarded both attempts. The three valid replacements finished at
  22:16:56, 22:55:09 and 23:23:41 CET respectively. Only valid measurements
  enter [samples.csv](samples.csv). A one-second poll can miss brief jobs.

## Decision

**Keep pass 1 and stop at the one-pass budget.** Production blobs
`23f59cf17e973ee591f98854840c79d04099ee1d` (schema.sql) and
`5a8795bf3765ae0aa213de7f3de3e29678fb8fbd` (mod.rs) over the base above.
All four gates passed. Medians and min–max over three valid samples each
show a subset gain of 2,503 ms, above both thresholds. The full import
saved 595.69 seconds and 5,939,302,400 bytes. It still exceeds five minutes.

| Metric | Base median (range) | Candidate median (range) | Change |
| --- | ---: | ---: | ---: |
| Subset import ms | 5,558 (5,446–5,611) | 3,055 (2,864–3,062) | −45.0% |
| Full import s | 2,352 (2,278–2,467) | 1,757 (1,649–1,771) | −25.3% |
| Full file bytes | 14,455,889,920 (constant) | 8,516,587,520 (constant) | −41.1% |
| Full peak RSS MB | 400.15 (399.46–400.37) | 394.55 (385.88–407.42) | −1.4% |

The RSS ranges overlap. The initial increase did not recur. Every full
bench exited 4 with the same 30 gaps in 10,665 sources, 81,054 mirrors,
zero retained sources and 1,612,070 events. The SHA-256 in the samples
matches across all six runs. This measures the indexed portion only.

Search and freshness have just five built-in queries and one append per
run. Full search p95 (the slowest of five) ranged from 465–813 ms on base
and 789–4,005 ms on candidate. Append-to-hit medians were 79 and 197 ms
respectively. These noisy secondary observations do not support a latency
improvement claim. Broad search remains above target (louiselm-recall-qtzlp.15).
