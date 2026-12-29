# Usage page time on 29 December 2026

The G7 fixture for louiselm-fxuli has 1,000 invented Codex rollouts with
25 calls each. We measured the first page on the same private index.
The goal was to cut elapsed time by more than half and by more than
the 3.66 s spread between baseline runs, keeping identical JSON.

We used Linux x86-64 on a Ryzen AI 7 PRO 350, Rust 1.101.0, SQLite 3.46.1
and `cargo build --locked --release --bin louiselm-usage` with three jobs.
At nice 10 we warmed up once with 25, then timed two pairs of 25 and 1,000
using `busybox time -f '%e %M' louiselm-usage calls --limit N`.
The machine was shared. Two runs at 0.01 s precision show the scale of
the change. They cannot distinguish small differences.

The baseline was e90ef29c with a clean usage-cli tree. The one planned
pass sized projected rows as they arrived so coverage was read once.
The stable patch ID for Cargo.toml and src/query/page.rs was
`ba52de7cbd2be0dd3c6ec54d45169240a44ce43c`.

| Build | Limit | Elapsed seconds | Peak KiB | Rows | Bytes with newline |
| --- | ---: | --- | --- | ---: | ---: |
| Baseline | 25 | 0.03, 0.03 | 9236, 9224 | 25 | 32310 |
| Baseline | 1000 | 40.31, 43.97 | 26984, 26800 | 25 | 32312 |
| Pass 1 | 25 | 0.04, 0.04 | 9400, 9632 | 25 | 32310 |
| Pass 1 | 1000 | 0.04, 0.04 | 9532, 9608 | 25 | 32312 |

Keep pass 1 and stop. Median time for 1,000 fell from 42.14 s to 0.04 s,
a 42.10 s gain. Both new limits had zero spread at this precision.
`cmp` matched all rows across limits and full output per limit against
the baseline. The next offset stayed 25.

The 64-call regression test traced 70 SQLite count statements before and
2 after. It checks continuation and the 32 KiB cap. A second test covers
the exact limit and one extra byte. The full locked suite passed before
(120) and after (122), as did fmt, strict Clippy and rustdoc.
