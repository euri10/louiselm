# Testing and acceptance

Required by [AGENTS.md](../AGENTS.md) for executable changes, testing, QA,
acceptance, gates and CI monitoring. Read once before applicable work.
Language policies remain in force.

## Scratch ownership

The creating Session owns cleanup through failure, cancellation and handoff
(louiselm-agent-scratch-cache-growth-3q2fo). Prefer the existing gate's own
temporary directory. For ad hoc disk-backed builds and tests use
`scripts/with-scratch ISSUE SESSION COMMAND ...` with the claimed issue and
your verified Beads actor. Estimate peak output before starting. Wait if
that growth would eat into the 20 GiB floor.
Run related steps together so they share one target. This example starts at
the repository root with `id` and `actor` already set.

```sh
df -h "$HOME/.cache"
./scripts/with-scratch "$id" "$actor" bash -eu -c '
  cd capture-service
  cargo check --locked
  cargo test --locked
'
```

The command gets a private `LOUISELM_SCRATCH`, `TMPDIR`, `XDG_CACHE_HOME`
and Cargo target and build directories with incremental compilation disabled.
Use foreground commands that wait for their children. Keep worktrees, mounts
and evidence outside. Save only necessary, bounded logs or reports to a
private evidence path before exit and cite that path in Beads.

The wrapper waits for the command and its descendants before cleaning its
own fresh root. It turns the Gradle daemon off, since a daemon would hold the
slot for hours, and after 10 seconds names any child it still waits for. Do
not start other daemons in a slot. Four slots can occupy `~/.cache/louiselm-scratch`, including
leftovers after a hard kill. There is no byte quota or automatic eviction.
At capacity the refusal lists each slot, Bead, Session, age since `owner.json`
was written and allocated size. A size prefixed with `>=` is a lower bound.
The scan stops after 512 entries or 50 ms per slot.

- **in use** — wait. The wrapper and its Linux child supervisor hold the
  slot lock. A surviving command can keep it even after a hard kill.
- **unknown** — leave it in place and ask the maintainer to review. Older
  slots lack completion evidence. Missing or damaged records also prevent
  removal. Never infer safety from age, name, issue status or size.
- **idle** — the lock is free and the supervisor recorded that all children
  exited. Only the owner or maintainer may decide to delete it.

Preview one idle slot by copying its name from the refusal, for example
`./scripts/with-scratch --remove build-abcdefgh`. This prints the owner,
size, up to ten top-level names and a confirmation command, then stops
with a nonzero exit. Verify ownership and check for evidence. Only if the
whole slot is disposable, run the printed command with its `--confirm`
token. It rechecks the slot and refuses a busy or uncertain one.

Record uncertain ownership, ongoing use or failed cleanup on the issue with
the exact path, size, owner and next step. Preserve foreign evidence.
Run `python3 scripts/test-with-scratch.py` for the offline lifecycle gate.

## Site verification

[Demo promotion checklist](../demo/promotion.md)

Public site Markdown link changes require both `npm run site:test` and the full
`npm run site:build`. MyST exports relatively linked Markdown even outside the
public TOC. Link non-curated guides through repository URLs; adding a public
page requires deliberate TOC and byte-checked artifact allowlist updates.
The artifact fixtures alone do not exercise this link traversal
(louiselm-o7v6, louiselm-ejbu, louiselm-s29b).

## 4. Required Tooling

StyLua owns formatting, `lua-language-server` owns static analysis/LuaCATS, and
`mini.test` owns tests. Do not add overlapping tools.

The direct quality gates are:

```bash
stylua --check .
lua-language-server --check . --checklevel=Warning
python3 scripts/test-luals.py
python3 scripts/test-lua-runner.py
./scripts/test-lua
python3 skills/louiselm-usage-reflect/scripts/test_query.py "$PWD"
./scripts/generate-api-appendix --check
./scripts/generate-luacats --check
./scripts/generate-vimdoc --check
./scripts/generate-plugin-version --check
```

`.luarc.json` makes accidental globals and dead code blocking diagnostics.
`test-luals.py` opens a separate consumer workspace with the plugin on the
library path. It checks the diagnostic code and line for each type error and
requires the valid configuration to stay clean. The usage skill test runs its
real Neovim bridge against a disposable database.

Permission fixtures must set and verify their intended modes even under
`umask 077` (louiselm-recording-fixture-umask-69fu8). The Lua runner tests
also exercise a long checkout containing spaces and the word `new`, wrapped
folder paths, and an editor exit with a temporary path longer than a Linux
Unix socket address.

Usage benchmark harness changes also run `python3 scripts/test-usage-benchmark.py`.
It injects SQLite exits, signals and timeout into disposable synthetic captures
and measurements, plus malformed results and missing/damaged checkpoints. It
checks redacted failure artifacts, completed and partial timings, and the
successful small-data measurement path. CI runs it with the Lua gates. These
diagnostics do not diagnose the original large-history capture or measurement
failures (louiselm-tetp1, louiselm-95k9o).

Plugin release automation also runs `python3 scripts/check-release-commits.py`,
`python3 scripts/test-plugin-release.py`, and the pinned Release Please API
fixtures in `scripts/test-release-please.cjs` (temporary tool setup is in the
`plugin-release-contract` CI job). See [releases](releases.md) for activation
and hosted bot-PR acceptance; local fixtures cannot certify GitHub event delivery.
GitLab release synchronization also runs `python3 scripts/test-gitlab-release-sync.py`.
It exercises exact commit and tag objects, ancestry, retries, refusals and atomic
updates in disposable local repositories; it does not verify hosted credentials,
GitLab protections or pipelines.
Capture release changes also run `python3 scripts/capture_release.py --check`
and `python3 scripts/test-capture-release.py`; CI enforces both. A native download
is built only from an exact approved Git commit with the pinned Rust toolchain.

`capture-service/` and `usage-cli/` have independent Rust gates.
Run them from the crate directory you touched:

```bash
cargo fmt --check
cargo clippy --all-targets --all-features --locked -- -D warnings
cargo test --all-features --locked
RUSTDOCFLAGS='-D warnings' cargo doc --no-deps --all-features --locked
```

For Phone Send admission or cutoff changes, run both checks from the root
in CI order.

```sh
timeout 15s python3 scripts/test-phone-gate-order-diagnostics.py
python3 scripts/test-phone-gate-order.py
```

The second check exercises gate order. It uses
strace, disposable local processes and a mock ACP Agent to delay the real
native gate and clock syscalls. It checks cutoff after a gate win, original
receiver death with a duplicate socket still open, and a transition after the
final clock sample and five-second bound. It does not establish installed or
physical Android acceptance. CI runs it in the `capture-neovim` job.

They are separate crates with separate lockfiles, not a workspace, so a gate run
in one says nothing about the others. CI runs each as a separate job.
Cache Cargo downloads only. Give each checkout or displaced-source experiment
its own target directory. A reused target can run a different checkout's test
binary even with an unchanged lockfile (louiselm-9j3r6).
`usage-cli` links the system SQLite library (development headers and pkg-config
are required to build it); its offline tests never read the operator's histories.

After the Capture tests, run `python3 scripts/test-capture-isolated.py inventory`
from the repository root. It compares Cargo's compiled list of ignored tests
with the CI groups. Assign any new ignored test to a group that supplies its
fixtures. Only the disposable receiver child is launched by another test.
The HTTPS read test runs both with Android and with Neovim alone. Each group
checks the exact selection before running its tests one at a time. Follow the
namespace setup in CI. The clock group binds `/proc/uptime` over itself in a
private mount namespace so the data stays readable but the mount ID changes.
It then covers the clock with a non-procfs source. Both must fail at the
mount check.

The five phone jobs each build Capture and its Rust tests alongside Android.
Cargo shares one target directory. Each job runs its cases serially because
they reuse Gradle outputs. Keep `PHONE` in `scripts/test-capture-isolated.py`,
the workflow matrix and the release checks in sync. The Release Please
fixtures compare them and exercise preparation failures.

Phone namespace-exclusion changes also run the ignored
`real_receiver_and_offline_cutoff_share_exclusion` integration test in a
disposable network namespace. CI runs it as the unprivileged runner after
creating that namespace, enabling loopback, and assigning `10.254.0.1/32` to
loopback for the second receiver. Never run the
ignored test in the workstation's network namespace: its fixed abstract socket
names are shared with real receivers there. The gate proves only the cooperating
receiver and cutoff lifecycle, not trusted host scope or Send acceptance.

The ignored `pair_and_serve_consume_registration_without_granting_authority`
gate runs the real capture CLI against a disposable registration-service stub.
CI creates private mount and network namespaces, with a private `/run`, before
dropping privileges. It checks client framing, identity comparison,
capture-only fallback and preservation of a controller read attachment after a
mismatched reply. The stub cannot prove manager provenance or first enrollment.
Never run this gate against a workstation's `/run`.

Personal phone startup changes also run `cargo test --test
personal_phone_startup -- --ignored --test-threads=1` in private mount and network
namespaces with an isolated `/run` and loopback enabled. CI runs it as the
unprivileged owner. It exercises the real CLI, service, local approval and
evidence reopening with disposable identities; it is not Android Send acceptance.

Phone Send admission, owner fencing or offline Forget changes also run
`pending_commit_is_fenced_after_offline_forget_and_survives_restart` from
`personal_phone_pending_forget` in the same isolated namespaces, with stable
Neovim, `strace`, and `LOUISELM_TEST_NVIM` naming the Neovim executable. CI
requires the exact test. It holds a queued commit in a real disposable editor,
kills the real receiver, runs offline Forget, and checks native no-effect proof
and history after both processes exit. It uses synthetic phones and a local
echo Agent; it does not establish installed or physical Android acceptance.

The manual ecosystem-radar workflow uses the Python standard-library gate
`python3 scripts/test-ecosystem-radar.py`. It checks routing and receipt
validation against offline fixtures; it does not certify external project
claims or make Agent research immune to hostile source text. CI runs the same
gate without network access from the test command.

For Beads staging changes, run `br sync --check` after staging and
`br sync --check HEAD` after committing. Run
`LOUISELM_TEST_BR_ACTOR="$actor" python3 scripts/test-beads-sync.py` with
your verified Session actor. Set `LOUISELM_TEST_BR` to an absolute path to
test a candidate instead of the default `br`. CI checks the pinned revision
and runs both the committed check and the disposable fixture. It requires
atomic refusal of a missing ID, unchanged working exports and fresh-clone
replay of only the selected edits, audit, gates and closure.

Qualify a new pin by full commit and build profile. Several incompatible
builds report 0.7.6. Use disposable trackers for replay and rehearse rollback
with a verified backup of the binary and complete tracker together. A CI pin
change never authorizes a shared upgrade (louiselm-9pllj, louiselm-92hwj).

The curated qualification preview uses the Python standard-library gate
`python3 scripts/test-qualification-preview.py`. It checks manifest refusal,
pinned synthetic snapshots, disclosure selection and read-only preview behavior.
It does not certify containment or authorize a paid Model run. CI runs this gate.

The opt-in ACP backup command uses a Python standard-library suite:
`python3 scripts/test-acp-log-backup.py`. Its real encrypted backup/deletion/restore
and copy/retention/corruption tests require Restic 0.19.1; report a skip when that runtime is
missing, not a complete pass. The `acp-local-backup` CI job supplies the pinned,
checksum-verified runtime and verifies the disabled systemd unit templates.
The cloud tests replace only the transport with disposable local repositories;
passing them is not evidence of live GCS credentials, scheduling or recovery.
See [ACP log backups](acp-log-backups.md) for scope and live-acceptance limits.

Fix formatting with `rustfmt --edition 2024 <the files you changed>`, not bare
`cargo fmt`. The crate-wide command rewrites every unformatted file, and in this
tree that includes whatever another session is editing right now — the same
hazard as `git add -A`, one step earlier. For the same reason, a `cargo fmt
--check` or full-suite failure in a file you did not touch is someone else's
work in progress: report it, do not fix it.

All manifests enforce the strict [Rust policy](agent-rust.md). New Rust packages
must configure the same lints and CI gates from their first implementation.

Follow `android/AGENTS.md` for local checks. CI disables Firebase with
`-PlouiselmFirebase=false`. Android unit tests run `test` with two forks
in the CI init script. Local builds keep Gradle's single fork. Android lint
and build runs `lint lintQa assembleDebug assembleQa`, checks the QA
application ID and alone saves dependency and verified Robolectric downloads.
On a cache miss it also runs `ProtocolTest` to resolve the unit test runtime.
Android Gradle isolation checks two fresh `gradle-gate` runs and their reports.

`generate-luacats --check` fails whenever `config.lua`'s schema changed without
regenerating `lua/louiselm/types.lua`, the `louiselm.Config` class that gives
users completion inside `setup({...})`. Run `./scripts/generate-luacats` (no
`--check`) and commit the result alongside the schema change. Note the direction:
this generator reads the schema and writes annotations, the opposite of
`generate-api-appendix`, which reads annotations and writes `doc/api.md`.

A generator that shells out to an external exporter must validate that
export before trusting its exit status. An incomplete export can render as a
well-formed but shorter artifact: `--check` reports stale documentation, while
an unchecked write can discard valid entries. Check a property the export
cannot plausibly lose, fail with the exporter named, and leave the artifact
untouched.

An export can also be complete but rendered in the wrong mode. The captured
`louiselm-qbr.9.9.7.1` recurrence (CI run 35958957156) had every entry, but its
aliases were rendered by name. LuaLS 3.19.1 `--doc` sets `hover.expandAlias` to
false only on its fallback config scope. It loads the folder config, where the
default is true, asynchronously, so either value can apply at render time.
Replaying `hover.expandAlias=false` through `--configpath` reproduced the CI diff
line for line. The gate therefore rejects an alias whose view is its own name,
and the generator retries the export (three attempts). Do not pin the setting
to false instead: the export is then deterministic, but every alias body is
lost. When a tool races its own configuration, prove the mechanism by forcing
the setting before you choose a fix.

Check it at the granularity the exporter truncates at. This gate first asked
only that each curated *section* hold an entry, but LuaLS truncates per file:
an export missing whole files still populated every section, exited 0, and
deleted 133 lines from `doc/api.md` (louiselm-809u1). Where a unit legitimately
exports nothing, name it in data the check reads and reject that exemption once
it stops being true — an allowlist nobody rechecks is a hole in the gate.

`generate-api-appendix --check` fails whenever a public LuaCATS annotation
(`---@field`, `---@class`, exported function signature, etc.) changed without
regenerating `doc/api.md`. Run `./scripts/generate-api-appendix` (no `--check`)
and commit the result in the same commit as the annotation change — a doc
regen split into a follow-up commit is the failure mode this gate exists to
catch (commit 849fc67 added `session.Options.env` without one, breaking CI on
main until a follow-up commit regenerated it).

Use a repository wrapper if it becomes the documented entrypoint. CI must
enforce all gates once their configuration/harness exists. Report unavailable
gates; never claim they passed or add unrelated tooling merely to run them.

Manual test workflow from the repository root:

```bash
./scripts/install-test-deps
./scripts/test-lua
```

`install-test-deps` provisions pinned mini.nvim and Snacks checkouts. Real-Snacks
decision-picker tests are mandatory: they use `SNACKS_NVIM_PATH` when supplied,
otherwise the `snacks.nvim` sibling of `MINI_NVIM_PATH`, or `.deps/snacks.nvim`
when neither variable is set. Installer changes
also run `python3 scripts/test-install-test-deps.py`; CI enforces this offline
fixture, including cached pins and refusal of invalid checkouts/revisions.
The skills specs additionally need `lyaml`, which the script deliberately does
not install:

```bash
luarocks --lua-version 5.1 install lyaml
eval "$(luarocks path --lua-version 5.1 --no-bin)"   # in the shell that starts Neovim
```

Without it the suite fails 36 cases across four spec files rather than
reporting one missing dependency, because `skills/discovery.lua` degrades to a
`missing_dependency` diagnostic and the specs compare it against parsed skill
data. CI installs `lyaml` itself, so this gap is only ever hit locally
(louiselm-zpsj).

Run one file with `./scripts/test-lua tests/schema/dsl_spec.lua`. Each selected
file must contribute cases. The headless runner requires a completed MiniTest
report, a passing result for every case and no uncaught Lua errors from editor
callbacks. MiniTest records skips as notes. The ordinary suite allows notes
for timing and missing native fixtures. CI sets `LOUISELM_TEST_NO_NOTES=1`
when the native fixtures must run. Exercise both modes and early exits with
`python3 scripts/test-lua-runner.py`.

For interactive debugging, start `nvim -u ./tests/minimal_init.lua` and run
`:lua MiniTest.run()`; starting Neovim without `--headless` intentionally keeps
the editor open.

## 5. Test-Driven Development

Use red-green-refactor for meaningful behavior changes: write the smallest
failing test, confirm it fails for the intended reason, implement only enough
to pass, then simplify while green. Pure refactors start from passing
characterization coverage.

Documentation, formatting, generated output, and trivial mechanical changes do
not need an artificial red test. State why when test-first work is impractical.

Deleting or regenerating tests is justified only when a recorded behavior
contract intentionally changes and the old tests primarily describe obsolete
behavior; implementation churn alone is not enough. Before removing coverage:

- Record the obsolete behavior and its replacement contract.
- Preserve or port coverage for unchanged public APIs, protocol validation,
  security, lifecycle/disposal, async/fast-event scheduling, UI boundaries,
  and error paths.
- Where practical, show that replacement tests fail against the displaced or
  otherwise wrong behavior. Judge preserved behavior, not test count or a green
  check alone.

For all tests:

- Test observable behavior through public APIs, not implementation details.
- Cover non-trivial branches, parsers, state transitions, cancellation, and
  error paths without requiring a test per function or coverage percentage.
- Assert which refusal a test got, not only that it failed. An `is_err()` or
  `is_ok()` check on a policy lets an unrelated guard — an expired deadline, a
  revoked capability — satisfy the assertion and report the wrong defect. Where
  the case crosses a real deadline, size that deadline so load cannot close it,
  and keep expiry its own case. `grant_authority.rs` asserted only `is_ok()`
  while executing 65 durably audited operations against a 1000ms grant, so a
  loaded runner failed count policy with `Expired` and read as a budget bug
  (louiselm-6bnxq).
- A feature gated on optional configuration needs a test for the **unset**
  case, and you must check what the maintainer's real configuration actually
  does before reporting the feature as working. Testing both branches of a gate
  proves only that the gate works, never that it fires: `louiselm-5tuq` shipped
  green, with passing tests on either side of its condition, and was inert for
  months of wall-clock because every real agent entry omitted the optional field
  the default was keyed to. Green tests are not evidence that a conditional
  feature is reachable.
- A generator is not done when its output function is tested; it is done when
  its artifact is committed, consumed by something, and held current by a
  `--check` gate. `gen_luacats.lua` passed its unit tests from 2026-08-06 while
  writing no file and being referenced by nothing, so users got no `setup()`
  completion until the artifact was connected to its consumer
  (`louiselm-luacats-generator-inert-5y8i`). Prove the artifact reaches its
  consumer: for a type file that means running `lua-language-server --check`
  against a scratch workspace that requires the plugin the way a user does, not
  asserting on the generator's return value.
- Never pump input with `getchar()` in a test that observes `vim.on_key()`.
  Neovim 0.13 stopped invoking `on_key` callbacks for keys `getchar()` consumes,
  so the observer silently never runs and the feature looks broken on nightly
  while stable stays green (louiselm-dhqgv). Feed the key instead, and use
  `nvim_feedkeys(key, "nx!", false)`: plain `"x"` completes the pending command
  with a trailing `<Esc>`, which arrives after your key and supersedes whatever
  work it queued. `nvim_input_mouse` still sets the position `getmousepos()`
  reports, so it stays the way to place the cursor.
- Async tests must model the production callback context, not only invoke the
  callback synchronously. Directly calling a process or transport callback is
  insufficient coverage for fast-event behavior.
- Keep tests deterministic: no network, credentials, or real agent binaries.
  Use the mock ACP agent for process/protocol integration tests.
- When a test starts a program under a timeout, disconnect unused standard
  input (`stdin=subprocess.DEVNULL` in Python). A background program that
  reads from the terminal can stop and stay suspended until the timeout.
- Dispose every Session a test creates through `MiniTest.finally`, never as the
  last statements of the case body. Session registries are process-wide
  (`lua/louiselm/session/registry.lua`), so a case that fails before its own
  cleanup leaks a live Session into every later cross-API case — `exit_verdict`
  and `identity` then fail with counts nobody changed, and the real failure
  looks like three unrelated regressions. Cleanup belongs where a failed
  expectation cannot skip it.
- When a change depends on a real ACP peer, derive its fixture from a captured
  log frame rather than inventing the payload. Cite the log path and Session ID
  in the test or its comment so observed shapes are distinguishable from
  assumptions.
- Fixtures must encode observed event order as well as field shape. If the
  order was not observed, state that explicitly in the test.
- The mock ACP agent is a test double, not a protocol specification. If it
  accepts input that a real Agent rejects, treat that permissiveness as a
  defect and tighten the mock.
- Give UI code behavioral headless smoke tests, not pixel assertions.
- UI async tests must cover queued work arriving after disposal and prove that
  editor operations occur only after the required scheduling boundary.
- Run focused tests while developing and the complete suite before handoff.

### Live acceptance

Review new work and outstanding acceptance on open issues criterion by criterion.
Keep earlier confirmations, exact reproductions and explicit requests. Record
what each observation proves and what remains open in Beads (louiselm-v7dtu).

- Offer the maintainer an early, safe working example of each new interaction,
  even for an agreed design. Ask whether to keep it. Development can continue
  while they are unavailable. Reuse an acceptance across builds or encounters
  only after verifying and recording that the experience, meaning and
  consequences are equivalent. Keep distinct decisions and requested trials.
- Before fixing a live defect, state observable acceptance. Inspect the live
  instance within authorization, trace the value end to end and capture the
  real event order in a regression without sensitive payloads. Independent
  verification can suffice, even in a separate instance. Reproduce the original
  failure, then show the complete observable fix under equivalent conditions.
  Record both builds, state, actions, outcomes and evidence for each path,
  including required absence of side effects. Ordinary tests alone cannot
  establish this. Keep missing proof and human judgments open.
- Automate reusable checks. Leave machine-only verification with agents even
  when evidence arrives after a Session ends. Check the exact revision, job,
  step, named tests and any separate installed-path requirements. A later
  unrelated failure leaves a passing step valid. Track that failure separately
  and distinguish skipped checks. Reserve a quick one-off for the next round
  when independent verification would cost disproportionate effort.

Mark diagnostic or tracking commits explicitly and never sync them as builds
to retest.

### Manual rounds

Follow QA transfers in `docs/agent-workflow.md`. Use the repository's
`skills/louiselm-qa-review` and template. Save preparation in Beads from the
start, then each result, evidence and remaining checks as they arrive. Resume
from the last valid result. Rehearse the build, setup and evidence collection,
disclose gaps and offer 10–60 minutes with natural stops.

Give precise directions up to the decision. Withhold a control's location
when testing discovery. Record the first answer verbatim before helping.
Needing an explanation fails clarity. After revision try a fresh example
and preserve the original reproduction. On setup or product failure, move
to the next independent case and handle investigation, fixes and retests
separately. If the agreed design disappoints, ask the maintainer to choose
between acceptance with a separate improvement and keeping the issue open
for design review.

### Dependency upgrades

Commit CI checks only what a commit controls: a newer upstream release is not a
defect in that commit (louiselm-9gjnk). `.github/dependabot.yml` proposes
upgrades as pull requests that run the full CI. An Agent may squash-merge a
green `minor-and-patch` group pull request (`gh pr merge --squash`); a major
update waits for the maintainer. Never use a merge commit: the release commit
policy can reject its message. Pins Dependabot cannot read are listed in that
file and are bumped by hand, deliberately. The Rust toolchain has one pin,
`rust-toolchain.toml`, read by local Cargo, CI and Capture releases.

### Background CI monitoring

A `Monitor` loop that greps a CLI's human-readable status words to decide when
to stop is exposed to a silent-hang failure: guess the wrong token (e.g.
`passed` when the CLI actually emits `success`) and the loop never exits, the
promised report never fires, and neither the agent nor the user gets any
signal until someone gets impatient and interrupts (louiselm-w726).

- Before starting a Monitor loop that greps a CLI's status output, run the
  command once first and read the actual token vocabulary rather than
  guessing.
- Prefer a machine-readable check (exit code, `--json` field) over grepping
  human-facing status words, where the CLI supports it.
- Always emit a heartbeat line inside the loop body on every poll (e.g.
  `echo "poll: $(date +%s) status=..."`), regardless of match, so Monitor's
  stdout-driven notifications fire periodically even before the exit
  condition is met — a loop that only prints after exiting produces zero
  notifications the entire time it runs.
- Treat "I'll report back once it finishes" as a promise that needs a
  periodic self-check-in (re-poll via `TaskOutput`) rather than pure trust
  that the notification will fire.
