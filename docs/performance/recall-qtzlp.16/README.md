# Recall write costs

**Word indexing took 847.87 s (43.1%).** Almost all of it came from
SQLite flushing pending word data between event writes. The one
isolated full profile took **1,966,759 ms**, which puts it **1,666,759 ms
over** the five-minute target. Two interrupted attempts supplied no
full timings. Only the small imports have independent repeats.

| First import, in descending order | Seconds | Share |
| --- | ---: | ---: |
| Words (35.98 in trigger + 811.89 flushing) | 847.873 | 43.11% |
| Event insert after removing measured FTS work | 599.165 | 30.46% |
| Trigrams (45.10 in trigger + 274.14 flushing) | 319.231 | 16.23% |
| Redaction | 95.893 | 4.88% |
| Reading and decoding | 63.883 | 3.25% |
| Mirrors and generation | 34.183 | 1.74% |
| Sources and checkpoints | 2.968 | 0.15% |
| Prepare statements, ordinals and identities | 2.441 | 0.12% |
| Other import work | 1.037 | 0.05% |
| Setup | 0.073 | <0.01% |
| Commit | 0.011 | <0.01% |

## Why the small sample picked the wrong step

Trigrams led in all six small profiles and early in the full import.
Through 200,000 events, words took 28.83 s and trigrams 31.26 s. Words then led in
all 15 complete blocks of 100,000 events. The word median was 53.43 s
(47.78–57.34), versus 37.11 s (33.91–40.18) for the remaining insert
and 17.37 s (15.06–35.01) for trigrams. These are consecutive blocks
of one growing database.

Compare events 100,001–200,000 with 300,001–400,000 in
[windows.csv](windows.csv). These blocks contained 178 and 183 MB of
body text. Word flush counts were nearly equal (100,000 and 99,996)
but flush time rose from 15.93 to 48.99 s. The portion without any
old data row deletion rose from 10.14 to 39.99 s.

The importer executes one insert per event in one transaction. Of
1,755,428 measured word flushes, 1,750,994 ran inside a later insert
before its event row reached the update hook. Flushes without deletes
took 637.09 s in total. This points to repeated statement-level FTS5
work. The timers cannot separate storage waits, cache churn and CPU
within that work.

## Recommendation

Test inserting a small batch of events from one source per statement
on first import. Keep the existing triggers and check how often SQLite
flushes pending terms. Test beyond 300,000 events before judging it.
Batching changes how the importer detects overlapping ordinals and
holds event data in memory. It needs its own correctness and resource
comparison. Even subtracting both measured FTS costs would leave 800 s.

Keep all citations, including mirrors, and both tokenizers. Leave the
[two .9 trials](../recall-ledger.md#publication) rejected. Bulk rebuild
slowed the sample by 36.6%. Trigram automerge 8 missed the sample
threshold and increased disk and peak memory. The [Tantivy comparison](../recall-ledger.md#keyword-engines)
also lost on tail latency and MRR. This investigation used **0 of 1**
optimization passes. The next experiment needs more than a small,
safe edit. The runtime stayed unchanged.

## What the timers cover

Use the FTS5 path at `39a8b10d4976a2c19e34f7251262e3498a0dc1cd`.
The crate and performance docs were clean. Lower first-generation
`bench.full_index_ms` is better. The clock starts before creating a
new database and stops after commit. Search, hashing and the synthetic
append come later. See [bench](../../../usage-cli/src/recall/measure.rs#L368),
[publish](../../../usage-cli/src/recall/index.rs#L447) and the
[insert trigger](../../../usage-cli/src/recall/schema.sql#L38).

**Timing only the trigger misses most of the work.** In the
[pilot](pilot.csv), all 112,125 changes to `words_data` and 133,307 to
`grams_data` happened outside the two trigger statements on every run.
This left a median 3,213 ms of the insert unexplained. The corrected
probe below kept the statements, trigger order, constraints, transaction
and both tokenizers intact.

To reproduce the [timing split](stages.csv), use a disposable build
with `--features rusqlite/functions,rusqlite/hooks`. Collect aggregate
nanoseconds on the synchronous import thread. Take the snapshot at
`full_index_ms`, before running the rest of `bench`.

1. Time creation through model lookup, `Refresh::read`, source and
   checkpoint writes through the old-row delete, the redaction loop,
   `publish`, its nested `insert.execute`, `changed` and `COMMIT` with
   `Instant`. Preparation is publish minus execute.
2. In the bench schema only, insert three zero-argument scalar calls
   inside `add_text`, before, between and after its two statements.
   Time the adjacent intervals. The second includes testing the 4,096-byte
   cutoff even for a skipped body.
3. Use the SQLite update hook on each FTS5 `_data` table. On SQLite
   3.46.1, row 1 records totals and row 10 records the segment structure.
   Time each same-table interval from the totals write to the structure
   write. Count totals without a segment separately. Require no intervening
   write to the other index, no crossing a phase boundary and no unpaired
   segment writes. Check totals against `_docsize` counts and inserted
   or eligible events. Count the `events` hook to locate the flush relative
   to the next physical row.
4. Subtract each flush once from the phase that paid for it. Subtract
   the trigger times from execute too. The event remainder includes row
   and secondary index work, bindings, statement overhead and any FTS
   work outside the markers. In particular the first totals write precedes
   its callback. The measured FTS intervals are conservative. Other time
   includes discovery, bookkeeping and teardown inside the import clock.

[Flush activity](activity.csv) separates intervals with only writes
(`write`) from those that also delete old data rows (`retire`).
The latter include writing the new segment, so they give an upper bound
on the merge time within those intervals. Hook counts measure logical
changes. They cannot establish physical disk traffic.

## Sample results

In each block the fastest trigram total exceeded the slowest word total.
Each cell gives the median and range of three fresh imports in ms.

| Clock | Battery, pairs 1–3 | AC, pairs 4–6 |
| --- | ---: | ---: |
| Release | 4,848 (4,818–4,861) | 5,598 (5,233–5,858) |
| Profile | 4,937 (4,847–5,654) | 5,890 (5,442–6,461) |
| Trigrams including flushes | 1,803 (1,789–1,831) | 2,215 (1,988–2,402) |
| Words including flushes | 1,254 (1,244–1,281) | 1,513 (1,367–1,676) |
| Remaining insert | 596 (595–608) | 733 (647–791) |

The figures include the 890 ms setup outlier in pair 2. The probe median exceeded
release by 1.84% on battery and 5.21% on AC. Load varied too, so neither
difference measures pure instrumentation overhead. Compare steps within a
run. Do not pool power conditions or correct the full clock by either ratio.
For an optimization require a release gain above both 5% and the matched
baseline range (43.28 ms on battery, 625.19 ms on AC), full confirmation,
equal citations, corpus, coverage and search results, and no resource loss.

## Inputs and checks

Use Linux x86-64 on a Ryzen AI 7 PRO 350, 16 logical CPUs, Rust and
Cargo 1.101.0, system SQLite 3.46.1, three build jobs and `nice -n 19`.
Build each binary in its own scratch target with
`cargo build --release --locked --bin louiselm-recall` from `usage-cli`.
Use an empty environment for Recall except for private HOME and temp
paths. Attach the same read-only usage backup at generation 17,543.
Use no model, no forced cache flush and no discarded warmups.

Freeze the history roots in [discovery order](../../../usage-cli/src/sources.rs#L36)
in a private HOME. Copy recognized regular files and use SQLite backup
from read-only connections for OpenCode, usage and the reference Recall
index. Skip the two formats Recall ignores. Hash each home-relative path,
NUL, big-endian u64 length and file bytes in root then path order,
OpenCode last. The 11,686 inputs totaled 25,089,700,122 bytes.
The SHA-256 was
`b074f749a44e9fb74a4a3933047c51abd3760f754fb72fe6d654fe19ef121a38`.

Select before timing. Use the reference backup to group available logs
by native ID, keeping proxy and native sources together. Match connection
files by the checkpoint project keys. Exclude the indivisible OpenCode
database from sampling. Sort 2,675 groups by body bytes then source IDs.
Using Python 3.13 `Random(16)`, draw one group from each of 27 equal-count
bins with integer floor boundaries. Of 1,024 draws take the first with
the smallest maximum relative error against 1% of each total for events,
body bytes, short bytes, mirrors, proxy events and Codex body bytes.
Use 58 distinct files, including 17 connections, totaling 142,699,510
bytes. The same hash recipe in format then relative path order gave
`75048ba7c78990b5d2b1a6197fc6deaaeafdd92f762e46c65ddbaa5bfa2b6647`.

The sample covered ACP, Codex and Copilot. It contained 0.89% of the
new full import's events and 0.91% of its body bytes. The reference
backup used for selection had 1,623,102 events. Proxy events made up
38.20% of the sample and 38.09% of that backup.

| Mix | Sample | Reference backup | New full import |
| --- | ---: | ---: | ---: |
| Body bytes per event | 2,174 | 1,917 | 2,109 |
| Bytes eligible for trigrams | 22.26% | 22.70% | 21.55% |
| Events eligible for trigrams | 90.41% | 92.79% | 92.34% |
| Mirror pairs per 100 events | 5.25 | 5.01 | 5.81 |

The first release sample median was 0.311 ms per event. Full imports
with the same cutoff took 0.779 ms in [.19](../recall-qtzlp.19/samples.csv)
and a median 1.090 ms in [.18](../recall-qtzlp.18/samples.csv). That
difference required a direct full measurement. Here the AC profiles
took 0.378 ms per event on the sample and 1.120 ms on the full import.

Use a fresh private `--db` and fixed `--usage-db` per
[sample](samples.csv). Run `bench --repeat 1` with one `--source FORMAT=FILE`
per selected path. Alternate release and probe, reversing order for
pair two of three. Repeat the protocol after correcting the pilot.
On AC start with the probe and reverse pair five.
Use `bench --all --repeat 1` for the full input. Check process names
before, during and after each run for competing index, search, embedding
and build jobs. Reject overlap or suspension over 1 ms by boot versus
monotonic clocks. Polling every 250 ms on small runs and 800 ms on
full runs can miss brief jobs. See [conditions](conditions.csv).
The wall clock there covers the whole bench process. Only
`full_index_ms` in [samples.csv](samples.csv) times the import.

Two full attempts were excluded. The first detected one overlap at
1,910.642 s and recorded only the count. Power also changed from
battery to AC. On AC the second detected another `louiselm-recall`
at 1,724.206 s. Each stopped before a complete report. Both partial
databases and journals were removed. The intervening commits through
`e4c6418f` left `usage-cli` unchanged.

For the third attempt the scratch probe also recorded aggregate
checkpoints. The fixture and three pairs ran again on AC. Record totals
after 10,000 inserts and every 100,000 thereafter. Subtract consecutive
snapshots for [successive intervals](windows.csv). A flush for the
last event of an interval can land in the next interval. Include the
final flush in the last interval. The `retire` columns are subsets of
the corresponding flush columns.

For [control comparisons](checks.csv), remove only the synthetic probe's
one event, checkpoint and source in the disposable database. Require
generation 3 to recover generation 1's corpus and coverage. Hash
`(id,source,line,ordinal)` by rowid followed by mirror pairs by proxy.
Run `eval --queries PRIVATE_FILE --k 10` and hash the ordered first-page
rows for the five built-ins using `search --mode keyword --include-self`.
Use the release CLI and compact sorted-key JSON with one newline per
tuple or page. Paths affect the hashes. The small sample contains few
judged Sessions and serves only as an equivalence check.

### Outcomes

- All 12 small imports matched on 15,565 events, corpus SHA-256,
  817 mirrors, one gap in 58 sources, 15,565 word rows and 14,072
  trigram rows. Both FTS5 integrity checks with rank 1 passed each
  time. Pairs 1 and 4 also matched on physical citation hashes, 38
  returned rows across five pages and private scores.
- Full attempt 3 returned exit 4 with **139 gaps in 11,686 sources**,
  101,947 mirrors and no retained sources. It covered all 1,755,470
  indexed events in words and all 1,620,933 eligible events in grams.
  Generation 3 matched generation 1's SHA-256 and coverage after probe
  removal. The private control scored 4/13 at ten and MRR 0.207822.
  The five first pages contained 100 hits. These are measurements on
  this snapshot only. The older reference index has different coverage.
- The full index occupied 10,074,980,352 bytes before the append.
  Bench peak RSS was 727,822,336 bytes. The two aborted attempts and
  the successful run including verification used 5,646 s combined.
  The entire interval from first start to final verification was 5,853 s.
  All attempts stayed above 18 GB available memory and 273 GB free disk.
- The [ledger checks](../recall-ledger.md#reproduce-the-smoke-run)
  passed on the clean crate. Formatting, locked all-target Clippy and
  Rustdoc with warnings denied, 39 focused tests and all 113 tests passed.
  Offline linking initially skipped the cached ONNX Runtime. Setting
  `ORT_LIB_PATH` to its private copy fixed the build. Both probes matched
  the six-event fixture at recall@10 0.375 and MRR 0.5.
