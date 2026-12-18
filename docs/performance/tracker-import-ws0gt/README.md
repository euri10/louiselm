# Private tracker import, louiselm-ws0gt

One of three passes used. The starting revision was
`d553ad95822eed20e3b27c93ae6dc6858f304b7a` with clean measured paths.
Measure elapsed seconds for native private import, lower is better. Use the
same private 2,368-record export with portable history and policy. Warm up once,
then measure three fresh directories per binary. Require a host median reduction
of at least 25% and above the entire baseline range (2.329 s), with no measured
guest import above 15 s. Preserve native reads, history, isolation, refresh,
installed cases 10–13 and 16, and the 10 s export and 20 s import deadlines.

## Pass 1

The incumbent used 15.761 CPU seconds in a 19.427 s guest disk import.
Moving to tmpfs still took 18.925 s. These were single observations on an
earlier boot. The signed rehearsal timed out before the first worker.
The upstream release profile optimizes for size. Change only Cargo's release
opt-level from `z` to `3` for the broker's native tracker to reduce CPU time.
Keep br 0.7.6 at `1dce41f71a1605140cab31d8e34190d7e02911e4` with
nightly-2026-08-31, locked dependencies, LTO and one codegen unit. The local
offline build used six build jobs. CI retains one. See the build command in
`docs/bead-executor.md`.

| Run and raw samples | Median (s) | Min–max (s) | Range (s) |
| --- | ---: | ---: | ---: |
| Host incumbent, baseline.log | 11.738 | 11.273–13.602 | 2.329 |
| Host candidate, candidate.log | 7.699 | 7.643–8.588 | 0.945 |
| Host incumbent recheck immediately afterward, control.log | 10.121 | 9.912–10.403 | 0.491 |
| Guest candidate, guest.log | 12.973 | 12.782–13.042 | 0.260 |

**Keep the build change.** The original-to-final reduction was 4.039 s
(34.4%). The later control was faster in lighter host load, yielding a smaller
2.422 s (23.9%) gain, below 25% against that control. Three samples per run
cannot establish a stable percentage across loads. The slowest guest sample
left 6.958 s before the deadline. The binary grew from 30,304,088 to
49,346,648 bytes. Stop after one pass because the original thresholds and
fixture gates passed. Remove the profile override to restore the previous
build recipe. Any provisioned digest needs separate live acceptance.

The patch SHA-256 for the build, test and guide, from
`git -c diff.mnemonicPrefix=false diff --no-color d553ad95 HEAD -- .github/workflows/ci.yml docs/bead-executor.md`
at the campaign commit, is
`fa366612ab6bd30f444f43963b02493f9d9b1b30f696dbf878b12dde1b0e0429`.

## Reproduction and checks

Use the original private snapshot recorded on the issue. The first two log
lines identify the executable and archive by SHA-256. Run from the repository
on a Linux host with Bash, jq and sqlite3.

```sh
./scripts/with-scratch louiselm-ws0gt "$AGENT_NAME" bash \
  docs/performance/tracker-import-ws0gt/measure.sh /path/to/br /private/tracker.tar "$AGENT_NAME"
```

The host was a Ryzen AI 7 PRO 350 with 16 logical CPUs running Linux
7.3.4+deb13-amd64. The Debian KVM guest used two vCPUs and 4 GiB.
In the disposable guest the same timed command used guest-local temporary
directories. Check input hashes before testing. Compare issue and history
bytes after each import, then verify the three selected issue projections
and 18,874 events against the canonical copy. The harness measures the
import directly. The real broker tests enforce deadlines.

`stage.sha256` records the tested fixture inputs. `gates.log` contains selected
results from the following checks on the clean starting revision.

- `scripts/test-skills-core --lib broker::beads_replica::tests` passed three
  tests. Run both ignored native tests explicitly with `LOUISELM_TEST_BR`.
  For representative history, import in a disposable copy, checkpoint its
  WAL and set `LOUISELM_TEST_TRACKER_SNAPSHOT` to the copy and
  `LOUISELM_TEST_TRACKER_ISSUE=louiselm-z2jip`. The incumbent timed out once,
  then passed. The candidate passed on host and in the guest as UID 4019000.
  Native reads after refresh passed on both. CI now runs that test explicitly.
- Run the workflow's privileged installed bead executor with the stock chain,
  full source snapshot and loopback-only network. Cases 12, 13 and 16 proved
  distinct replica refusal, pre-ACP failure with cleanup and third-worker
  timeout requiring recovery. Case 11 verified all three workers and zero
  Provider attempts. Case 10 verified three promotions, six terminal chains
  and six local TLS requests with no retry. Four rendezvous warnings appeared
  in case 10. All five exited successfully and verified guard cleanup.
- A separate history probe on the committed tracker at d553ad95 failed on
  **both** builds (`ci-baseline-pair` and `ci-paired-after`). Native reads
  reported `SYNC_CONFLICT` for louiselm-256gs.3 after import, flush and WAL
  checkpoint. See louiselm-cq3hu. No forced reconciliation was attempted.
