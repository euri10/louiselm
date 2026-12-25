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
that growth would eat into the 20 GiB floor or reserved VM space below.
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
Use foreground commands that wait for their children. Keep worktrees, mounts,
VMs and evidence outside. Save only necessary, bounded logs or reports to a
private evidence path before exit and cite that path in Beads.

The wrapper removes only its fresh root when the command ends. At most four
roots can occupy `~/.cache/louiselm-scratch` together, including leftovers
after a hard kill. Disk usage within a command has no quota. At capacity wait
or inspect `owner.json` for your own interrupted work. Never evict by age,
name, issue status or size. Record uncertain ownership, ongoing use or failed
cleanup on the issue with the exact path, size, owner and next step. Leave
legacy roots and foreign evidence untouched pending maintainer review.
Run `python3 scripts/test-with-scratch.py` for the offline lifecycle gate.

## Launcher VM scratch

Credential-free launcher VM gates may run in parallel: inspect
`systemctl --user list-units 'louiselm-launcher-vm*'`, choose a private disk-backed
`XDG_CACHE_HOME` for your Session and use `scripts/launcher-vm --slot` for every
command. See [parallel throwaway slots](https://github.com/euri10/louiselm/blob/main/docs/launcher-vm.md#parallel-throwaway-slots).
All slots share one read-only prepared base per input digest; never copy a base
into a Session cache. First use may reference an existing credential-free base
with `--slot prepare --base /absolute/prepared-<digest>.qcow2`; later Sessions
use `--slot prepare`. Ownership must resolve through `session.identity()`.
Defaults are two registered slots and a 20 GiB free-space floor after reserving
each overlay's remaining 32 GiB possible growth. A floor/cap refusal means wait
or clean your own slot, not lower the guard. Run `--slot cleanup` after your
gates, including failures, to stop your guest and remove its overlay/keys while
keeping logs and the base. `--slot status` reports owners/ages/disk;
`--slot cleanup --gone` reclaims only provably gone owners, protecting live or
unknown Sessions. Never stop or connect to a VM you did not start during tests.
The default `louiselm-launcher-vm.service`/22554 path remains singular. Retained
failed guests (including dackn.8) and the persistent first-Run VM are excluded
from slot enrollment and cleanup; keep their existing one-at-a-time rules.

The disposable signed gate removes its signing copy, keys and trust store
on exit. Review the remaining slot logs and `review.json` before handoff.
Changes to that gate run `bash -n scripts/test-launcher-guest-vm` and
`python3 scripts/test-launcher-guest.py`.

Wrapper changes run `bash -n scripts/launcher-vm` and the complete
`scripts/test-launcher-vm.sh` suite (including the offline Python slot contracts),
then verify concurrent boots, independent SSH identities and cleanup using only
owned slots and an existing prepared base. No signing, provisioning installs,
recovery or Provider requests are needed for this wrapper acceptance.

## Site verification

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
python3 scripts/test-lua-runner.py
./scripts/test-lua
./scripts/generate-api-appendix --check
./scripts/generate-luacats --check
./scripts/generate-vimdoc --check
./scripts/generate-plugin-version --check
```

The verifier Lua toolchain is provisioned from a trusted release under
`/usr/lib/louiselm/verifier`; its binaries and pinned `mini.nvim`/`snacks.nvim`
are read-only inside the tool namespace. On Debian 13 x86-64, run
`scripts/verifier-toolchain install` as root during trusted provisioning, after
refreshing package metadata. It pins Debian `sqlite3` and `lua-yaml` versions,
checksums the upstream Neovim, StyLua and LuaLS archives before extraction, and
checks both plugin revisions. Extraction ignores upstream numeric owners and
applies umask `022` instead of preserving group/world write permissions;
publication and checks require root ownership throughout and no group/world
write permission (symlink mode bits are ignored). `scripts/verifier-toolchain check` is
offline and rejects unsafe metadata before executing tools, as well as missing
or changed files and versions; every verification
run checks the installed copy before executing candidate commands. The verifier
sets Lua 5.1's system package paths explicitly so the release Neovim can load
Debian's `lyaml`. Provisioning generates LuaLS's built-in definitions before
`/usr` becomes read-only. Never run the install script from candidate source
or mount a developer's home or `.deps` into the verifier.

The **Sender guard** workflow runs independently of first-attempt main push
CI. Each push waits for the active Sender run, replacing any pending push.
The workflow compares the full Git diff against the most recent real Sender
pass on main among 20 recent runs. A skipped VM cannot advance that baseline.
Run the suite again after a failure, missing history, an unavailable
comparison or a baseline outside the current ancestry.
The nightly run at 02:17 UTC, manual dispatches and retries have independent
concurrency groups and always run. Inspect failures in **Sender guard**.
PR CI, manual CI and full CI retries also run the suite. Only CI supplies
[release evidence](releases.md#sender-guard-and-trusted-releases).

Keep the complete tracked source in the guest. The decision in
`scripts/sender_ci.py` counts all paths by default, including the Beads export
imported by the native tracker, Capture, fixtures and provisioning tools.
Only passive snapshot files in Android, blog, usage-cli and Markdown guides
can skip the VM. Tree-wide Lua checks, measured instructions, Android test
resources and the recovery ceremony still count. When changing the composite
action or its helpers, check new inputs against those exceptions. Run
`python3 scripts/test-sender-ci.py` for offline selection and input coverage,
and the pinned Release Please fixtures below for workflow wiring.

The `sender-guard-vm` CI job prepares those trusted tools before candidate code
arrives. It then archives the tracked checkout and runs every Lua command above
through the verifier's actual `ToolExecutor` confinement, with denied network
and a private home. It uses umask `077`, matching the installed launcher;
permission fixtures must establish and assert their actual intended mode rather
than relying on `mkdir` to bypass umask (louiselm-recording-fixture-umask-69fu8).
That offline VM gate is required; a host-side Lua pass does not substitute for it.

Run the confined Lua gate with `--exact --nocapture` and keep its failure
tail. The eight checks share 780 seconds inside the 900-second SSH watchdog.
Only the full `scripts/test-lua` suite can use up to 420 seconds. The other
checks retain their 180-second ceiling. Keep the parallel slot resources
unchanged when diagnosing a slow run (louiselm-jt18k).

The verifier reports elapsed time and the effective limit. Its own deadline
produces status `-9` with `timed_out` set. A signal, an explicit exit 137 and
a rise in the guest verifier cgroup's `memory.events` counter `oom_kill` are
separate observations. Confirm the victim with `sudo -n journalctl -k -b`
inside your disposable guest. If the host kills QEMU, SSH disconnects before
the guest can report a result. Check the host user journal for your slot's
exact unit and boot interval before cleanup. Never infer OOM from status alone.

The job also runs `sudo python3 scripts/test-verifier-toolchain.py` in the guest.
Its offline, resource-limited private filesystem exercises the real extraction
commands with UID/GID 1001 archives and rejects owner/group/write-mode drift
without touching installed tools. Run it only in the prepared launcher VM,
with `verifier-toolchain` beside the test script (louiselm-l72qk).
Run it again with `--installed` to exercise the real pinned tools twice each as
root and UID 1000, with private writable copies and read-only installed inputs.
Self-checks must preserve measured bytes/metadata and remove their private
scratch logs; a successful version probe alone does not prove this (louiselm-6u2hz).
Bump the pinned versions and hashes deliberately when updating the verifier toolchain.

The stock Codex configuration also runs
`stock_tools_keep_neovim_logs_outside_source` with `LOUISELM_STOCK_CODEX_DIR`
in that offline VM. It exercises the actual runtime's native workspace sandbox
with private `/tmp` and denied network, proving that a read-only home does not
make Neovim fall back to a candidate-root log. Diagnostics stay in private
`/tmp`; no Provider call or widened filesystem permission is needed
(`louiselm-mmrh3`). The normal host suite without the stock runtime is not this
acceptance gate.

Contained Bead-executor or launcher-prefix changes also require the installed
`privileged_installed_lua_bead_executor` gate described in
[bead-executor](bead-executor.md), inside the disposable launcher VM. CI runs it
with real operator authorization, launcher, Lua Sessions and terminal cleanup;
cases 1–4 retain explicit ACP/capture doubles, and case 5 uses real capture.
Required cases 11 and 10 combine the hash-pinned stock Codex/ACP/Code Mode
chain, qualified native Beads with the full tracker export, full source, real
operator/capture and Enforced certification. Case 11 proves production-daemon
startup and disposal before a prompt; case 10 uses the actual dispatcher with
a test-only TLS root for six local requests, three reviewed promotions and six
cryptographically verified terminal chains. No real credential or paid request
is permitted. Case 11 additionally runs the production rehearsal CLI for all
three selected stock workers, requiring real capture attachment, verified
terminal chains and zero exact-Session Provider reservations; it checks a fresh
same-input pass and refuses changed selection. Cases 12 and 13 characterize
replica-import and pre-ACP workspace failures: both refuse paid dispatch, and
the consumed pre-ACP failure requires the signed failed-launch terminal chain.
Case 16 stalls worker 3's private import after consumption and workspace
retention. Require two attached terminal chains, no third startup, attachment
or receipt, `tracker_import/timeout`, zero reservations, `recovery_required`
and refusal of the same-input check. Only cases 12, 13 and 16 wrap the
native tracker to inject faults. Production has no fault or TLS trust
override. The shipped first-Run script refuses a valid selection without a
current exact rehearsal before dispatch and rechecks on Start. A refusal
is not a pass for any boot or release.
Keep unset/empty fixture coverage; do not replace it with the
stock variant. Provisioning and exact bounds are in the linked gate recipe.
A skipped unprivileged Rust fixture is not installed acceptance.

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

`capture-service/`, `skills-core/`, and `usage-cli/` are Rust crates, not Lua, and each carries
its own gates. Run them from the crate directory you touched:

```bash
cargo fmt --check
cargo clippy --all-targets --all-features --locked -- -D warnings
cargo test --all-features --locked
RUSTDOCFLAGS='-D warnings' cargo doc --no-deps --all-features --locked
```

Phone Send admission or cutoff changes also run
`python3 scripts/test-phone-gate-order.py` from the repository root. It uses
strace, disposable local processes and a mock ACP Agent to delay the real
native gate and clock syscalls. It checks cutoff after a gate win, original
receiver death with a duplicate socket still open, and a transition after the
final clock sample and five-second bound. It does not establish installed or
physical Android acceptance. CI runs it in the capture-service job.

They are separate crates with separate lockfiles, not a workspace, so a gate run
in one says nothing about the others. CI runs each as a separate job.
`usage-cli` links the system SQLite library (development headers and pkg-config
are required to build it); its offline tests never read the operator's histories.

The `skills-core` browser client also has a Node.js built-in test gate (no npm
dependencies), run from the repository root:
`node --test --test-timeout=5000 skills-core/tests/recovery_browser.test.cjs`.
CI runs it alongside the Rust gates; Cargo alone does not execute the client.

Contained Operator profile changes also run the ignored library test
`sandbox::operator_profile::tests::privileged_profile_source_is_readable_only_by_its_assigned_identity`
as root only in the disposable launcher VM, with `--exact --ignored --nocapture`.
CI requires it. It proves real HostIdentity reads, immutable profile/global masks,
writable Agent state, foreign-identity denial and zero-survivor cleanup. Namespace-only
tests cannot establish the assigned UID's access to supervisor-owned staging.

Sender guard build changes also run `python3 scripts/test-sender-guard-build.py`
and `python3 scripts/test-sender-guard.py <built-louiselm-launch>`. They check
Cargo source/header invalidation, compiler failure and the embedded object's
program/map inventory. The additional `--disposable-vm` mode runs all four
existing ownership/loss proofs on those exact bytes, including the actual
upstream-write race; it requires the disposable launcher KVM, never desktop
sudo. The `sender-guard-vm` CI job provisions that guest and requires the gate.
Missing KVM/BPF-LSM/BTF is failure, not a skipped pass. These checks do not
certify installed-host acceptance. Production guard loading additionally runs
`python3 scripts/test-sender-guard-loader.py <library-test-executable>` as root
only inside that disposable guest. It uses the real Rust loader, authenticated
enrollment channel and kernel sockets; nine scenarios cover loss and expiry at
actual upstream writes, cross-Session isolation, frozen enrollment and complete cleanup.
A tenth enrolls a running descendant only while its cgroup is frozen: the
descendant alone may send, its parent and sibling are denied, and exec revokes it.
The same CI job requires both gates. A skipped ignored Rust fixture is not a
loader pass, and neither gate enables Brokered or certifies a desktop Session.

Sender guard handoff changes additionally run
`python3 scripts/test-sender-guard-handoff.py <library-test-executable> <broker-test-executable>`
as root only in that disposable guest. This required CI gate uses the production
authenticated descriptor channel, Rust broker receiver, request admission and
relay with offline runtime/upstream and receipt/status doubles. It checks distinct
UIDs and network namespaces, helper and cross-Session descriptor denial, invalid
handoff, refused upstream acknowledgements, uncertain cleanup, stale sockets,
broker crash and zero-survivor cleanup. Both arguments may
name a clean Cargo `debug/deps` directory with exactly one matching test executable.
The job also runs the existing installed-certification fixture inside the guest.
It requires the production Sender guard observation, measured libbpf/BTF/LSM
bytes, actual loader refusal after removing the probe thread's capabilities,
non-waivable guard admission, cancellation and uncertain-cleanup refusals.
Its installed Brokered composition cases also require guarded Start, Park,
disposal, loss/uncertain-close containment and two pipelined HTTPS Provider
requests over supervisor-created sockets; a fixture-only component pass is not
evidence that the production launcher constructor enables Brokered.
Guarded Resume also requires
`privileged_installed_brokered_guard_warm_resume_provider` in that guest. It uses
the installed broker, retained runtime and real signer with a held Resume
signature: writes after thaw but before receipt acknowledgment must be kernel
denials, an old accepted connection stays invalid, and a fresh post-Resume HTTPS
request succeeds without resetting Run spending. Together with the loader's
cross-Session, stale-revoker and upstream-revision cases, this is offline
composition evidence, not desktop or real-Provider acceptance.

Broker Skill Admission request changes also run
`python3 scripts/test-skill-requests` from the repository root. It builds both
crates' existing integration-test targets and connects separate broker and
capture-service processes over disposable authenticated sockets and starts fresh
headless Neovim observers of the resulting durable Attention. Stable Neovim must
be on PATH; this gate needs no mini.test dependency. The fixture
tests are ignored by standalone Cargo runs; this explicit cross-crate gate,
also enforced in CI, runs them with their required peer.

Linked Admission additionally runs `scripts/test-broker-admission.py` inside a
disposable VM/private mount namespace with `LOUISELM_REQUIRE_BROKER_ADMISSION=1`,
`LOUISELM_TEST_SKILLS` naming the built skills CLI and
`LOUISELM_TEST_ADMISSION_BROKER` naming the broker integration-test executable.
The skills CI job requires this distinct-UID gate. It tests the actual CLI,
read-only provisioning, durable broker handler and restart after delivery failure;
it does not certify physical signing or an installed desktop Session.
Its unprivileged companion, `python3 scripts/test-broker-admission-diagnostics.py`,
checks the consumed private-`/etc` boundary and payload-free phase/stack diagnostics.
Use the shared OverlayFS helper instead of copying the runner's unrelated `/etc`
tree; retain the 120s watchdog and one 90s diagnostic stack dump
(louiselm-xp2y2). CI requires both checks.

The installed Attention gate runs `scripts/test-broker-attention.py` only inside
a disposable VM/private mount namespace with `LOUISELM_REQUIRE_BROKER_ATTENTION=1`
and `LOUISELM_TEST_CAPTURE` naming the built capture CLI. It requires OverlayFS
to isolate account/provisioning writes without eagerly copying the runner's
unrelated `/etc` files (louiselm-2ar2u). Keep the CI watchdog at 120s. Static phase
markers and one 90s stack dump identify stalls without recording payloads;
`python3 scripts/test-broker-attention-diagnostics.py` tests these diagnostics
without privileges. A skipped installed gate is not privileged acceptance.

Running a local candidate in the launcher VM: installed gates execute the real
`louiselm-launch`, `louiselm-control` and test-Agent binaries from the target
directory, so rebuild them (`cargo build --bins`, `CARGO_BUILD_JOBS=1` in the
4 GiB guest) as well as the library test. `cargo test --lib --no-run` alone
leaves the base image's binaries, and gates pass against old daemon/launcher
code. `CARGO_INCREMENTAL=0` avoids the guest compiler panic (louiselm-tjfq8).
Count the passed tests per gate: `--exact` with a wrong name runs nothing and
exits 0 (louiselm-d6fv.12.5.5.2). CI is unaffected; it prepares from the tested commit.

Configured capture/broker deployment also requires `scripts/test-capture-systemd.py`
with `LOUISELM_REQUIRE_CAPTURE_SYSTEMD=1` and `LOUISELM_TEST_CAPTURE` in a disposable
VM with systemd PID 1. Run as root outside a private mount namespace: the real
system manager must see the provisioned unit and policy. The gate refuses existing
deployment files and exercises the shipped hardening with distinct kernel UIDs;
the setpriv/private-mount gate alone cannot verify this identity view
(louiselm-y2j3o). Neither gate certifies the maintainer's installed deployment.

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

Qualification execution additionally runs `python3 scripts/test-qualification-run.py`
and the complete Lua suite. CI requires both installed
`privileged_activated_brokered_guard_start` and `privileged_installed_lua_qualification`
gates in the disposable launcher VM, with private mount/network namespaces and
four real contained Lua Sessions. Both fixed verifiers initialize under denied
network before guarded workers. The narrower gate advertises no Model options and
sends no prompts; the paired gate explicitly selects synthetic ACP options, checks
six turn identities, frozen-job execution, selected-source/ambient isolation,
distinct live identities and authenticated terminal cleanup. Human judgment and
unavailable usage remain pending. These gates certify neither vendor offline
initialization nor a paid comparison or desktop deployment. The installed exact-
job and Run-budget gates separately prove one-use verification and shared counting.

The no-Provider conformance QA coordinator additionally runs
`python3 scripts/test-conformance-qa.py`, `python3 scripts/test-install-qa-runtime.py`
and the mandatory installed VM gate named in [conformance QA](https://github.com/euri10/louiselm/blob/main/docs/conformance-qa.md#gates).
Use its private mount/network namespace and explicit required flag; an unprivileged
skip is not installed acceptance. Its five-Session, four-slot composition also
exercises the reviewed retired-pin fault/restore operation across two
software-signed fixture installations, without implicit thaw, and identity reuse
only after disposal. Toy source metadata and software keys prove no desktop
reproduction, fresh clean-build provenance or hardware ceremony.

Failed-launch cleanup or saved-evidence delivery changes require the installed gate
`launch_supervisor::system::installed_tests::failed_launch_delivery::privileged_installed_failed_launch_delivery`
with `LOUISELM_REQUIRE_BROKER_LAUNCH=1`, root only in a disposable launcher VM.
It exercises failures before the first receipt and after restricted initialization,
exact protected evidence after the original supervisor process exits, broker
restart, signing-lifetime completion and replay while a real successor holds
the reused identity. Run it in private mount/network namespaces with a 180s
watchdog, alongside the existing installed launch-fault and Lua Bead-executor
case-9 gates. No Provider call or retained guest is involved. A normal-suite
skip is not installed acceptance.

Consumed-launch recovery changes additionally require
`python3 scripts/test-consumed-recovery-vm.py` for the host coordinator's
portable log guards; CI runs it without ripgrep in the fixture PATH.
It does not replace the real-reboot gate:
`bash scripts/test-consumed-recovery-vm <guest-library-test-executable>` in the
fresh disposable launcher VM with no system installation or retained Sessions.
Build the candidate binaries and library test first. The fixture uses fixed
production paths inside that disposable VM, never the retained live guest.
This gate preserves exact state across a real guest shutdown/start, checking
pre-admission GuardUnavailable, killed identity owners with receiptless and
nonterminal receipted histories, same-boot refusal,
authenticated recovery, lost ACK and broker restart, history/Run ceilings and
retry while successors hold the reused identities. Both phases must report one
passed test and their evidence markers, including
`RECOVERY_RECEIPTED_HEAD_PRESERVED` and `RECOVERY_INSTALLED_INSPECTION_VERIFIED`
after reboot. The installed `recover-inspect` executable must distinguish
unrecovered, normal Disposal and separate reboot recovery, preserve the original
head/state across broker restart without a supervisor, refuse malformed proof,
unknown subjects and foreign operators, and create no arm from inspection.
The first phase privately masks the guard measurement; its disk fixture must
remain on persistent storage across
the kernel reboot, not an ephemeral mount. A required storage subgate checks
absence, privacy sealing, byte preservation and untrusted-path refusals.
It uses distinct fixture identities and software signing; it does not certify
desktop recovery. CI requires it.

The opt-in ACP backup command uses a Python standard-library suite:
`python3 scripts/test-acp-log-backup.py`. Its real encrypted backup/deletion/restore
and copy/retention/corruption tests require Restic 0.19.1; report a skip when that runtime is
missing, not a complete pass. The `acp-local-backup` CI job supplies the pinned,
checksum-verified runtime and verifies the disabled systemd unit templates.
The cloud tests replace only the transport with disposable local repositories;
passing them is not evidence of live GCS credentials, scheduling or recovery.
See [ACP log backups](acp-log-backups.md) for scope and live-acceptance limits.

For Linux `skills-core` tests, use `./scripts/test-skills-core` from the
repository root (optional Cargo test arguments follow). It closes inherited
runner descriptors and isolates Git configuration before starting Cargo;
intentional sandbox descriptor injections happen inside the tests. CI injects
an extra descriptor and synthetic Git signing configuration to gate these
boundaries. Direct Cargo under a polluted runner can trigger the bootstrap's
ambient-authority refusal (louiselm-u4c3) or personal signing in witness tests
(louiselm-8zdb).

The `skills-core` CI job sets `CARGO_PROFILE_DEV_DEBUG=line-tables-only`;
Cargo's test profile inherits it. Use the same environment when reproducing
its measured-binary gates. Full debug metadata bloats the repeatedly hashed
executables and can exhaust fixture deadlines on slow runners
(louiselm-cjpep). Line tables retain backtrace locations. The crate's dev profile
optimizes only the existing `sha2` dependency, inherited by tests, because these
fixtures repeatedly hash executables (louiselm-klm35). Project code remains
unoptimized; debug assertions, overflow checks, and security verification stay
enabled. Release settings are unchanged.

Run that suite from outside your own ACP Session. Linux `acp-proxy` builds
predating daa-proxy-live-reap-unhx reap adopted orphans only at shutdown.
A killed descendant can linger as a zombie, keeping its process group probeable
and failing three `bounded_system_runner` tests on a clean tree (louiselm-2fb5).
Updating the binary leaves existing Sessions on the old build.
Wrap the script in a transient service, which
double-forks under the user manager and out of the proxy's reach:
`systemd-run --user --pipe --wait --collect --working-directory="$PWD" --setenv PATH="$PATH" ./scripts/test-skills-core`.
`--scope` does not work: it leaves the process in the same parent chain.

Fix formatting with `rustfmt --edition 2024 <the files you changed>`, not bare
`cargo fmt`. The crate-wide command rewrites every unformatted file, and in this
tree that includes whatever another session is editing right now — the same
hazard as `git add -A`, one step earlier. For the same reason, a `cargo fmt
--check` or full-suite failure in a file you did not touch is someone else's
work in progress: report it, do not fix it.

All manifests enforce the strict [Rust policy](agent-rust.md). New Rust packages
must configure the same lints and CI gates from their first implementation.

These went unenforced for `capture-service`'s whole life until
`louiselm-ci-missing-rust-gates-5o5h`: the 56 tests included the three
regressions guarding `louiselm-capture-receiver-reachability-rnjc`, a defect that
cost a multi-hour physical Android QA round to verify, and CI would have stayed
green through a reintroduction. `android/` runs its separate
`./gradlew test lint assembleDebug` gate in CI; Kotlin/Android policy and
Robolectric requirements live in `android/AGENTS.md`.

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
when neither variable is set. The trusted verifier provisions that sibling
read-only, so the tests need no network or developer checkout. Installer changes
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

Run one file with `./scripts/test-lua tests/schema/dsl_spec.lua`. The runner
returns nonzero if collection fails or finds no cases, and lets MiniTest's
reporter finish the asynchronous run and report test failures. Its offline
regression is `python3 scripts/test-lua-runner.py`; CI and the confined verifier
run it alongside the suite. For
interactive debugging, start `nvim -u ./tests/minimal_init.lua` and run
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
`rust-toolchain.toml`, read by local Cargo, CI, the launcher VM and capture
releases.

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
