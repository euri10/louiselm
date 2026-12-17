# Disposable launcher acceptance VM

Use `scripts/launcher-vm` for privileged launcher checks, never host `sudo`.
These are headless QEMU/KVM guests, not an installed desktop launcher or a
replacement for the real Control broker acceptance in `skills-core/README.md`.

See the [launcher acceptance audit](launcher-acceptance.md) for the AC-by-AC
evidence map, confirmed gaps, and remaining privileged acceptance work.
The [hostile conformance recipe](launcher-conformance.md) runs the required
positive-control/denial matrix, existing runtime-mutation regressions and
production relay/loss composition. It is a component gate, not installed authority.

## Host boundary

- Run as the operator, with existing access to `/dev/kvm`. There is no sudo
  fallback, package installation, bridge, firewall change, or system daemon.
- Existing tools: QEMU, OVMF (`/usr/share/OVMF/*_4M.fd`), xorriso, OpenSSH,
  curl, jq, rustup, GNU coreutils, flock, and the systemd user manager.
- VM files live in `${XDG_CACHE_HOME:-$HOME/.cache}/louiselm-launcher-vm`,
  owned by the operator with mode `0700`. Do not place them in a RAM-backed
  `/tmp`. This machine's `/tmp` was already 99% full during preparation.
- Guest: 2 vCPUs, 4 GiB RAM, 32 GiB sparse disk. The transient user unit caps
  total memory at 5 GiB, swap at zero, CPU at two cores, and lifetime at one
  hour. It runs at nice 10 with no new privileges and QEMU seccomp filtering.
  The root disk uses `cache=none`: direct host I/O avoids charging a second
  disk-data cache alongside guest RAM. Guest flush requests remain honored.
- No host directory, agent socket, existing SSH credential, USB device, or
  physical disk is exposed to the guest. The VM gets its own SSH client and
  host keys; host checking is pinned, not disabled. SSH ignores user config
  and agents. Only `127.0.0.1:22554` is forwarded to guest SSH.
  The explicit recovery-only YubiKey exception is described below; ordinary
  `start` and `prepare` do not enable it.
- `prepare` temporarily allows guest egress to install distro packages and
  the Rust toolchain pinned in `rust-toolchain.toml`. Normal `start` uses QEMU `restrict=on`: guest-originated traffic
  cannot reach the host or outside networks. Explicit host-to-guest SSH remains.
- `start --provider-egress` is an explicit opt-in for the live Provider
  acceptance in `louiselm-qbr.5.1.3.13`. It allows outbound networking from
  the whole guest, not just the broker. The confined Session must still prove
  that its own network namespace has no ambient route. Use it only with a fresh
  disposable overlay and a dedicated capped API project; stop the VM and remove
  the credential-bearing overlay after the run. `plan --provider-egress` shows
  the exact QEMU mode before startup. This option cannot be combined with
  YubiKey passthrough or added to an already running guest.
- A VM is not a zero-risk guarantee: the host kernel, KVM, QEMU, and firmware
  remain trusted. No host security setting is weakened by this procedure.

The base is pinned to Debian 13 genericcloud amd64 `20260831-2587`; URL and
SHA-512 are visible in `plan`. The image hash is checked before use.
[Debian publishes cloud-image checksums over HTTPS](https://cloud.debian.org/images/cloud/),
not signed checksum manifests for these current images. Do not describe this
as signature verification. Guest packages are authenticated by Debian APT;
the existing host rustup executable provisions the pinned guest toolchain.

## Commands

```sh
./scripts/launcher-vm plan                  # JSON argv, limits, image pin; no effects
./scripts/launcher-vm plan --provider-egress # inspect explicit live-API network mode
./scripts/launcher-vm prepare               # build the base for the current inputs
./scripts/launcher-vm start                 # restricted network; bounded SSH readiness
./scripts/launcher-vm start --provider-egress # live-API guest only, fresh overlay
./scripts/launcher-vm status                # JSON systemd state and limits
./scripts/launcher-vm exec uname -a          # stdout/stderr + original exit status
./scripts/launcher-vm put ./file /home/vm/file
./scripts/launcher-vm get /home/vm/result ./result
./scripts/launcher-vm logs                  # bounded journal and serial tail
./scripts/launcher-vm stop                  # guest shutdown, then bounded unit cleanup
./scripts/launcher-vm reset --discard       # stopped only; fresh disk AND UEFI variables
```

## Parallel throwaway slots

For credential-free gates, each Session chooses a private disk-backed cache
and uses `--slot` on **every** command. The cache's canonical absolute path
determines a stable unit `louiselm-launcher-vm-<hash>.service` and a loopback SSH
port in 23000–52999. After a stop, `--slot start` waits up to 65 seconds for
loopback SSH connections in `TIME_WAIT` to expire, then rechecks admission and
requires an exclusive bind on the same port. Other slots remain usable during
the wait. If another listener occupies the port, startup fails. Choose another
cache in that case. The default
commands above still use `louiselm-launcher-vm.service` and port 22554.
Always inspect existing units first; never connect to or stop another Session's
guest. Slot mode verifies your Session through `session.identity()` and records
its exact owner and editor socket. Codex uses its exposed `CODEX_SESSION_ID`;
other Agents supply their own verified `LOUISELM_VM_OWNER=agent/ACP-id`, with
`NVIM` pointing to their owning editor. A supplied owner string alone is not
authorization.

```sh
systemctl --user list-units 'louiselm-launcher-vm*'
slot_cache=$(mktemp -d "$HOME/.cache/louiselm-vm-slot.XXXXXXXX")
export XDG_CACHE_HOME="$slot_cache"  # keep this value for this Session's commands
./scripts/launcher-vm --slot plan
# First slot only: adopt an existing credential-free prepared base into the pool.
# Use the current prepared-<digest>.qcow2 filename shown by plan.
./scripts/launcher-vm --slot prepare --base /absolute/existing/prepared-DIGEST.qcow2
# Later Sessions with the same inputs: --slot prepare (no --base needed).
./scripts/launcher-vm --slot start
./scripts/launcher-vm --slot exec uname -a
./scripts/launcher-vm --slot status
./scripts/launcher-vm --slot cleanup  # stop your guest and DELETE its thin overlay
```

The per-user pool is always `$HOME/.cache/louiselm-launcher-vm-pool`, independent
of `XDG_CACHE_HOME`. Under `bases/`, one read-only image per provisioning digest
owns its bytes and UEFI template. Adoption flattens the complete backing chain
once into the pool, without modifying the original files. The source chain must
already be owned and read-only. Later prepares reuse the pool copy. If the
current digest has no shared base, slot preparation refuses and requests `--base`. Prepare
missing inputs once using the existing default workflow when its unit is free,
then register that prepared base. Slot preparation never downloads, installs,
builds another base, or starts a provisioning guest. Pool commands never remove
bases, including when the final slot is cleaned. Existing duplicate legacy bases
are outside this cleanup's scope.
`--slot prepare` also replaces an intact legacy pool symlink with owned bytes.
Missing or dangling bases appear explicitly in `--slot status`; `start` refuses
until an intact prepared source is adopted.

After `--slot cleanup`, that Session's slot cache is safe to delete (keep any
logs you need). Deleting a source cache after adoption cannot break the pool.
Keep `$HOME/.cache/louiselm-launcher-vm-pool/bases`: registered slots depend on
it. Legacy/default, retained and persistent guests may still depend on their
original backing files; inspect their complete `qemu-img info --backing-chain`
before deleting any such cache. This rule never authorizes deleting evidence.

Each slot has only a thin qcow2 overlay backed by that shared image, private
UEFI variables, cloud-init seed, and newly generated SSH client/host keys. Its
unique cloud-init instance ID applies those keys on first boot. Slot mode rejects
Provider egress, USB passthrough, interactive terminals and retained resets.
Use only credential-free prepared inputs and commands. The retained failed guest
(`dackn.8`, `~/.cache/louiselm-a0mvo.fe0XzX8V/cache`) and persistent first-Run VM
(`~/.local/state/louiselm/first-run/louiselm-launcher-vm`) retain their existing
one-at-a-time procedure. Slot preparation refuses existing unmarked VM directories;
never enroll either retained guest as a slot.

Admission is serialized across Sessions. The default cap is **two registered
slots**, including stopped slots; the legacy default unit is separate. Prepare
and start require **20 GiB free after growth reservations**: every registered
slot reserves its remaining possible 32 GiB overlay growth plus 16 MiB for
metadata/firmware/seed on that filesystem. These are admission bounds,
not preallocated files or a runtime filesystem quota; unrelated disk writers can
still consume space. `LOUISELM_VM_MAX_SLOTS` accepts 1–8 (default 2), and
`LOUISELM_VM_MIN_FREE_GIB` accepts 1–1024 (default 20). Sessions must agree on
these operator settings; do not raise the cap or lower the floor to bypass a
refusal. A refusal reports free/needed space and cleanup commands.

`--slot status` lists all registered slots, their owner, liveness, age, allocated
disk bytes and unit state; shared base bytes are listed separately. It does not
connect to guests. Other commands require the exact verified owner. To reclaim
slots whose owners are gone, use one command:

```sh
./scripts/launcher-vm --slot cleanup --gone
```

Cleanup rechecks death under the admission and slot locks, verifies the running
QEMU belongs to that cache, stops only its exact unit, then removes its overlay,
UEFI variables, seed and private keys and releases its slot reservation. A failed
stop preserves the overlay/reservation. Logs and small ownership markers remain.
Live or unknown owners are protected. Liveness first queries the recorded editor
for the exact Session; when the editor is unreachable it uses
`agent-liveness-snapshot`'s transcript evidence (45-minute default silence window).
Missing or ambiguous evidence is unknown, never permission to delete. This
command only visits registered throwaway slots; it cannot clean legacy,
retained failed, or persistent first-Run VMs.

## Build a fresh signed launcher guest

Use a **new destination for every attempt**. Keep the existing guest stopped
and intact. The builder starts one restricted overlay, checks automatic updates,
installs the signed release, configures the Control broker, enables enforcement
and certifies this boot. It leaves the guest running under the one-hour limit.
It never requests egress, attaches hardware, signs, imports a Provider credential
or starts a Run.

### Review once per release and base

Use a trusted checkout and the credential-free, flattened prepared base in
the [slot pool](#parallel-throwaway-slots). The builder needs an existing pool
base even for a persistent guest. Prepare and enroll missing inputs separately.
Review the prepared disk and UEFI provenance as well as their **actual bytes**.
The provisioning ID in the filename alone does not pin installed packages.
On the host these commands identify the two files and their SHA-256 hashes
without starting a guest:

```sh
base=$(./scripts/launcher-vm --slot plan | jq -er .base_image)
sha256sum "$base" "$base.vars.fd"
```

Use a private input directory containing the following files.

- `bundle/` is the standard seven-component clean release with `manifest.json`
  and `manifest.sig`. If it still needs signing, the maintainer reviews the
  qualified release and uses the Release key in a private terminal for
  `release sign` and `release verify` as in the
  [one-token ceremony](https://github.com/euri10/louiselm/blob/main/docs/recovery-ceremony.md). Use the existing signing store.
  Rebuilding the same approved release takes no new touch.
- `primary.pub` and `release.pub` are the two **current public** Ed25519-SK
  role keys verified independently against the enrolled fingerprints. Keep
  signing handles, private keys, stores and credentials out of the directory.
- `review.json` is a separately trusted record. Fill in the exact release ID
  from the approved release review and the five lowercase SHA-256 hashes
  (64 hex digits each). `skills` pins the reviewed bootstrap executable
  `bundle/bin/louiselm-skills` before it can verify any signatures. Obtain it
  from the independent build review. `primary` and `release` pin the complete
  public files, including comments and final newlines. Never accept pins
  supplied only by the bundle being checked.

```json
{
  "release_id": "sha256:REVIEWED_RELEASE_ID",
  "skills": "BOOTSTRAP_HASH",
  "primary": "PRIMARY_PUBLIC_FILE_HASH",
  "release": "RELEASE_PUBLIC_FILE_HASH",
  "base": "PREPARED_DISK_HASH",
  "firmware": "PREPARED_VARS_HASH",
  "conformance": "enforced"
}
```

Review this exact fresh-install policy before invoking the command. Operator
`vm` (1000), non-login `louiselm-broker` (1500:1500), four slots starting at
UID 2000000 and GID 3000000. Only an empty first installation moves from
`pre_cutover` to `enforced` using the installed policy command and its exclusive
idle-pool check. No policy waiver or change to Agent approval choices is implied.

The fresh installer mounts a separate 1 GiB tmpfs at `/run/louiselm` on
each boot. It keeps mode 0700, broker ownership and the guest's
`nodev,nosuid,noexec` restrictions. This is a ceiling. It reserves no memory
and leaves the shared `/run` limit unchanged. Existing guests are unchanged.

Before reviewing a new Run, measure `df -B1 /run/louiselm /var/lib/louiselm`
and check available memory on the intended guest. Allow for every retained
Session, including rehearsal and verifier scratch data, on the second volume.
The December three-worker site gate used 7,215,964,160 bytes of retained
state on a private test filesystem (louiselm-dcpqi). Allow headroom for
growth and existing data. The broker's estimate covers only staging. A 1 GiB ceiling
can accommodate three heads of the December site workload. Larger selections
or other retained inputs on that boot can still exceed it.

### Build, inspect and retire

Wait until the default unit and port 22554 are free. Use a new absolute path
under an owned private parent on the pool filesystem. The real guest keeps
hard links to the read-only base and firmware so its backing survives retirement.
Never write or change permissions through either name.

```sh
export XDG_CACHE_HOME="$HOME/.local/state/louiselm/guest-NEW-NAME"
./scripts/build-launcher-guest sha256:REVIEWED_RELEASE_ID /private/reviewed-inputs "$XDG_CACHE_HOME"
```

Require exit zero and the exact release, boot UUID, certificate digest,
`policy=enforced checks=47`. The installed certifier must pass and its output
must match the protected record, with confirmed cleanup, no pending attempt,
no failures and no occupied identities. Review pins remain in the destination
and guest evidence in `/home/vm/first-boot` and the protected launcher store.
The public-key bootstrap store stays provisional forever.

1. For explicit `skills=off`, skip Skill Admission. For Skills on, first require
   a reviewed USB-capable base (the standard cloud kernel lacks USB). Follow
   [explicit recovery connections](#explicit-recovery-connections), fresh
   [production setup](https://github.com/euri10/louiselm/blob/main/docs/recovery-ceremony.md#atomic-production-setup) and
   [Skill Admission](https://github.com/euri10/louiselm/blob/main/skills-core/README.md#the-manual-ceremony) privately.
   Review the exact packages and Agent scope, touch the Primary key, witness
   and activate the Generation. Detach hardware before any egress.
2. Launcher readiness ends here. Install the separately reviewed workload
   inputs (runtime, capture, plugin, tracker and source) and prepare a fresh
   selection using the [Bead executor](https://github.com/euri10/louiselm/blob/main/docs/bead-executor.md). Any reboot, including
   a switch to an explicitly authorized egress boot, needs current installed
   certification again and the exact no-Provider rehearsal before dispatch.
   The maintainer separately authorizes credential provisioning and spending.
3. On failure stop work. With this destination still selected, run
   `./scripts/launcher-vm stop` if running. Preserve the whole directory at
   its original path, including the disk, backing, firmware, keys and logs,
   plus all snapshots, workspace/source, consumed history, proofs and Run
   reports. Protect credential-bearing evidence and revoke exposed credentials.
   No automatic deletion or extraction replaces that evidence
   (louiselm-agent-scratch-cache-growth-3q2fo, louiselm-dackn.8).
   Keep unresolved cleanup and accounting open. A replacement grants no
   recovery, retry, spending or identity-reuse permission. Build at a new path
   with a fresh selection instead of repairing or resetting the retired guest.

### Disposable signed gate

From an ACP Session, inspect active units and slot capacity first. Use a clean,
trusted, unsigned standard release build and a new private disk-backed work path:

```sh
./scripts/test-launcher-guest-vm /private/unsigned-bundle "$HOME/.cache/NEW-GATE-NAME"
```

The gate signs a copy using disposable software keys and invokes the same builder
with `--slot`. On exit it removes the signing copy, keys and temporary trust
store and requests cleanup of its registered slot. Confirm cleanup succeeded
and preserve cited logs and `cache/review.json` before removing your disposable
work directory. For inspection, the builder's `--slot` form leaves the slot
to its owner. Run
`XDG_CACHE_HOME=/absolute/new-slot ./scripts/launcher-vm --slot cleanup` even
after failure. The hosted KVM job uses its fresh default VM and the same
first-boot installer. Neither test establishes physical key acceptance.
`python3 scripts/test-launcher-guest.py` checks the host command offline.

## Deliberate package maintenance and measurement drift

Trusted guest preparation disables and masks `unattended-upgrades.service`,
`apt-daily.timer`, `apt-daily-upgrade.timer` and their two APT services. Cloud-init
applies the same policy to fresh default and throwaway overlays, including those
made from an older shared base. `start` waits for cloud-init and checks the policy
before returning. Existing overlays are checked, not silently repaired.
The offline gate rejects any enabled or active update unit:

```sh
# In the selected throwaway guest; put only the trusted script under test.
./scripts/launcher-vm --slot put scripts/launcher-guest-updates /home/vm/launcher-guest-updates
./scripts/launcher-vm --slot exec sh /home/vm/launcher-guest-updates check
```

Keep automatic updates off even when a real Run temporarily has guest egress.
Freezing packages is deliberate reproducibility, not a substitute for security
maintenance. A maintainer updates them in a separate maintenance window:

1. Stop Runs and prove disposal; resolve occupied or poisoned reservations
   through the authorized lifecycle before changing measured software. Preserve
   the release identity, authority, keys, accounting and evidence. Prefer a fresh
   guest; retained evidence guests such as dackn.8 are never maintenance targets.
2. With deliberate trusted provisioning egress, refresh APT metadata, review the
   proposed authenticated package changes, and apply the selected updates using
   explicit `apt-get` commands. The masked timers/services stay masked; manual
   APT does not require enabling them. Reboot if the update requires it.
3. Review the changed tools' provenance, then re-measure by rerunning the signed
   release's root `louiselm-skills launcher install` with the original operator,
   broker IDs and pool bounds ([installer recipe](../skills-core/README.md#manual-launcher-authority-acceptance)).
   Never edit stored digests, reset history, enlarge the pool or bypass refusal.
4. Require trusted `release status` and `launcher status --robot-json`, rerun
   `louiselm-launch certify` and the applicable offline installed gates/rehearsal,
   and recheck the update-policy gate before allowing another Run. A stale
   certificate or changed measurement never grants continuing authority.

`launcher status` names **Measured system-tool drift** for changed `getent`
(provided by Debian's `libc-bin`), `ssh-keygen` or Bubblewrap bytes. Its existing
`*_changed` failure codes and untrusted result remain; a package update is a
possible cause, not something inferred solely from a hash mismatch. Review APT
history and provenance before accepting new measurements.

Host preparation scripts can protect a fresh guest independently of the installed
release. Shipping the new compiled status diagnostic requires a newly qualified,
signed release containing it; an existing signed bundle does not gain the change.

## Capped live OpenAI acceptance

`louiselm-qbr.5.1.3.13` is a maintainer-run check, never a CI gate. First create
a dedicated OpenAI API project and set a monthly spend limit of about $20 with
**Enforce a hard limit** enabled in Project settings → Limits → Spend. A spend
alert alone does not stop requests, and [OpenAI says hard-limit enforcement can
lag slightly](https://developers.openai.com/api/docs/guides/spend-limits). Create
a project-scoped key for this disposable check. Do not send the key to an Agent,
put it in an environment variable, or paste it into Beads.

Use a committed revision containing
`privileged_installed_brokered_stock_codex_real_openai`; a `git archive HEAD`
does not contain uncommitted edits. Start from a fresh overlay and inspect the
explicit guest-egress mode:

```sh
./scripts/launcher-vm status
./scripts/launcher-vm reset --discard
./scripts/launcher-vm plan --provider-egress
./scripts/launcher-vm start --provider-egress
git archive HEAD skills-core scripts/fetch-stock-codex-chain \
  docs/recovery-ceremony.md tests/fixtures/verified_posture_v1.json \
  tests/fixtures/provider_config.json tests/fixtures/preflight_v1.json \
  tests/fixtures/preflight_request_v2.json \
  tests/fixtures/broker_attention_projection.json \
  tests/fixtures/provider_metadata_disclosure.json |
  ./scripts/launcher-vm exec tar -x -C /home/vm
./scripts/launcher-vm exec python3 /home/vm/scripts/fetch-stock-codex-chain \
  /var/tmp/louiselm-stock-chain
# A failed build must stop here: the target dir can hold older binaries.
set -o pipefail
TEST_BIN=$(./scripts/launcher-vm exec env PATH=/home/vm/.cargo/bin:/usr/bin:/bin \
  CARGO_NET_OFFLINE=true CARGO_BUILD_JOBS=2 \
  CARGO_PROFILE_DEV_DEBUG=line-tables-only \
  CARGO_TARGET_DIR=/var/tmp/louiselm-skills-target \
  cargo test --manifest-path /home/vm/skills-core/Cargo.toml \
  --all-features --locked --no-run 2>&1 |
  sed -n 's/.*unittests src\/lib.rs (\(.*\))$/\1/p') && test -n "$TEST_BIN"
./scripts/launcher-vm exec sudo -n strip --strip-debug \
  /var/tmp/louiselm-skills-target/debug/louiselm-launch
./scripts/launcher-vm exec sudo -n env \
  LOUISELM_REQUIRE_BROKER_GUARD=1 \
  LOUISELM_STOCK_CODEX_DIR=/var/tmp/louiselm-stock-chain \
  timeout 180 unshare --net "$TEST_BIN" \
  launch_supervisor::system::installed_tests::guard::privileged_installed_brokered_stock_codex_completes_prompt \
  --exact --nocapture --test-threads=1
./scripts/launcher-vm exec getent ahostsv4 api.openai.com
```

Run the same offline command with
`privileged_installed_brokered_stock_codex_skills_off_completes_prompt` too. It
consumes the generated, registered `louiselm-discovery.json`, checks `/skills`
reports no Skills, verifies writable Codex state, completes a mocked-upstream
prompt, then checks Park/Resume and disposal. The separate installed
`privileged_installed_skills_off_masks_all_native_roots` gate checks empty mounts,
nested roots and rename/recreate denial from the Agent and workspace helpers.
Both stock gates must pass before provisioning a key or making a paid
request. They also check the installed guard and measured runtime. The stripped
debug launcher stays within the installed profile's 128 MiB file limit.
`TEST_BIN` is the library test binary cargo reports: the target dir also holds
the `main.rs` test binary and leftovers from earlier builds, so do not glob for it.
`start` refuses a base prepared from older provisioning inputs or
`Cargo.lock`, so this build does not meet a stale crate cache.

Choose one IPv4 literal from the last command for `OPENAI_IP` below. Before
provisioning the key, the maintainer opens `./scripts/launcher-vm terminal` in a
private, unrecorded terminal and runs the following inside the guest. The key is
typed at the silent prompt; it never appears in an argument, shell history or
the Agent's environment:

```sh
sudo -n bash -c 'umask 077; read -r -s -p "Project API key: " key </dev/tty; printf "\n" >/dev/tty; printf %s "$key" > /root/louiselm-live-openai.key; unset key'
```

Certification refuses the guest's initial network namespace, while the live
tests need egress. Create a separate namespace with NAT egress, and enter only
its network namespace with `nsenter`. `ip netns exec` also remounts `/sys` in a
new mount namespace, which hides the guard's BPF state (`GuardUnavailable`).
The namespace does not survive a guest restart; run this again after one.

```sh
./scripts/launcher-vm exec sudo -n env DEBIAN_FRONTEND=noninteractive \
  apt-get install -y -qq --no-install-recommends nftables
./scripts/launcher-vm exec sudo -n bash -c 'set -euo pipefail
ip netns add live
ip link add veth-host type veth peer name veth-live
ip link set veth-live netns live
ip addr add 10.200.0.1/30 dev veth-host; ip link set veth-host up
ip -n live addr add 10.200.0.2/30 dev veth-live
ip -n live link set veth-live up; ip -n live link set lo up
ip -n live route add default via 10.200.0.1
echo 1 > /proc/sys/net/ipv4/ip_forward
nft add table ip livenat
nft "add chain ip livenat post { type nat hook postrouting priority 100; }"
nft add rule ip livenat post ip saddr 10.200.0.0/30 oifname enp0s4 masquerade'
```

Run both ignored tests as guest root, replacing `OPENAI_IP` with the selected
literal. They refuse absent/unsafe key files and require both opt-in variables.
Their only upstream is `https://api.openai.com/v1/responses`, through the
broker's selected IP and TLS hostname.

- `privileged_installed_brokered_real_openai_refusals_precede_upstream` costs
  nothing. The raw fixture sender, not Codex, sends an above-ceiling effort and
  a Model outside the allowlist to the real-key broker. Both must be refused
  with `capability_denied` and zero recorded upstream attempts. Stock Codex may
  lower an unsupported effort before sending, so it cannot prove this refusal
  (louiselm-4j6lt).
- `privileged_installed_brokered_stock_codex_real_openai` runs two real Luna
  turns at low effort under a two-request Run limit. A third prompt must exhaust
  the Run, Park the Session and create a `run_parked` Attention item.

```sh
for test in privileged_installed_brokered_real_openai_refusals_precede_upstream \
  privileged_installed_brokered_stock_codex_real_openai; do
  ./scripts/launcher-vm exec sudo -n env \
    LOUISELM_REQUIRE_BROKER_GUARD=1 LOUISELM_REQUIRE_LIVE_OPENAI=1 \
    LOUISELM_STOCK_CODEX_DIR=/var/tmp/louiselm-stock-chain \
    LOUISELM_LIVE_OPENAI_IP=OPENAI_IP \
    nsenter --net=/run/netns/live timeout 180 "$TEST_BIN" \
    "launch_supervisor::system::installed_tests::guard::$test" \
    --exact --ignored --nocapture --test-threads=1 || break
done
```

Record the test's redacted markers, compiled revision, Node/Codex/adapter
versions and hashes, chosen IP, request count and typed denial/Park/Attention
outcomes on the issue. Never record key bytes, response content or ACP payloads.
The custody probes scan Session process state, files and broker records for the
key. A passing result is disposable-VM acceptance, not host installation.
Finally stop the VM, revoke the project key, and discard the credential-bearing
overlay. `reset --discard` archives the old overlay instead of erasing it; after
revocation, remove that exact archived disk by its printed path. Keep the prior
unrelated overlays untouched.

## Explicit recovery connections

Only after the maintainer authorizes temporary token access, identify the
connected YubiKey with `lsusb -d 1050:0407`. Use that exact BUS:DEVICE pair,
not a saved address from a previous boot/replug.

The base image's Debian cloud kernel has `CONFIG_USB_SUPPORT` disabled.
Recovery needs a separately approved USB-capable **guest** kernel; no host
kernel change is needed. The retained recovery VM was upgraded in
`louiselm-d5y8`, preserving its cloud kernel and a standalone disk/UEFI backup.
That does not change the prepared base: a fresh/reset VM still needs this check.
Inspect `uname -r` and the corresponding `/boot/config-*`; installation alone
does not prove the right kernel booted. In the retained VM, a guest GRUB drop-in
selects the USB-capable kernel because the retained cloud flavor otherwise sorts
first. Exact package authentication, selection and rollback evidence live in
`louiselm-d5y8`. Startup with `--yubikey` requires configuration 1 and an associated
`ID_FIDO_TOKEN=1` HID character device that the guest root signing identity can
open read/write. The metadata-only probe reads and writes no token data. Failure
stops the VM before signing; SSH readiness and USB enumeration alone are not enough.

```sh
./scripts/launcher-vm plan --yubikey 003:002   # inspect only, no device access
./scripts/launcher-vm start --yubikey 003:002  # stopped VM only
```

This exposes the **whole selected USB YubiKey**, including its FIDO, OTP and
CCID interfaces, to the guest until the VM stops. It does not limit access to
particular resident credentials. Use only the trusted disposable guest; create
fresh QA credentials with distinct unused resident user IDs. Never reset the
token, overwrite existing credentials, or use it simultaneously on the host.
This is native USB passthrough, not software-key emulation or an SSH agent.
The currently accepted device is 1050:0407; the wrapper pins bus/address and
vendor/product, requires existing device access, and never changes host
permissions. A replug or unavailable device is a reason to stop and recheck,
not to choose another device automatically. Requesting attachment on an already
running VM refuses. Afterward stop the VM explicitly; verify the token returns
to the host. Normal startup has no hardware attachment.

For the real ceremony, the **maintainer** opens a private, unrecorded local
terminal and runs:

```sh
./scripts/launcher-vm terminal
```

This opens an interactive SSH TTY as guest `vm`, with no agent forwarding and
the existing pinned host key. It does not run setup/signing commands. The TTY
check rejects pipes but cannot detect a terminal recorder: the operator must
ensure privacy. Never run this command through an Agent terminal for secrets.

When the installed tool prints a temporary `http://localhost:PORT/random-path/`
URL, the maintainer uses a **second private host terminal**:

```sh
./scripts/launcher-vm forward PORT  # substitute only the printed numeric port
```

Keep that foreground tunnel running while opening the exact URL in the trusted
host browser. It binds only 127.0.0.1 and forwards to the same guest loopback port,
preserving the WebAuthn origin. It fails if the local port is occupied; do not
substitute another port or expose it on the LAN. Ctrl-C closes it. Each new URL
may require a different port/tunnel, including the final confirmation page;
never paste the random path or browser challenge into chat. Both SSH helpers
are bounded to one hour, and do not hold the VM mutation lock. The original VM
deadline still applies; they cannot extend it. Guest egress remains restricted.

`exec` has a 15-minute deadline; transfers have five minutes. Effectful commands
take an exclusive nonblocking lock, so competing commands fail clearly;
`status` and `logs` remain available during preparation or execution.
`stop` is idempotent and does not delete state. `reset --discard` retains the
previous disk and firmware variables under a printed `discarded.*` directory;
these consume disk until explicitly removed. Legacy guests have no automatic
cleanup command. The one-hour unit deadline is an emergency stop, not a clean
snapshot: stop the guest explicitly after work.

UEFI is intentional: on the maintainer's QEMU 10.0.11 / Ryzen AI host, this
image reset immediately through legacy BIOS with either host or qemu64 CPU.
OVMF with the host CPU booted normally. `-no-reboot` prevents silent reboot
loops. Firmware code is read-only; guest-writable variables are private copies.

## Run existing checks

Copy only committed crate sources, not the host checkout, `.git`, credentials,
or a writable shared mount. For uncommitted changes, explicitly select the
files to transfer; do not assume this archive contains them.

```sh
git archive HEAD skills-core docs/recovery-ceremony.md \
  tests/fixtures/verified_posture_v1.json tests/fixtures/provider_config.json \
  tests/fixtures/preflight_v1.json tests/fixtures/preflight_request_v2.json \
  tests/fixtures/broker_attention_projection.json \
  tests/fixtures/provider_metadata_disclosure.json |
  ./scripts/launcher-vm exec tar -x -C /home/vm
./scripts/launcher-vm exec env \
  PATH=/home/vm/.cargo/bin:/usr/bin:/bin \
  CARGO_NET_OFFLINE=true CARGO_BUILD_JOBS=2 \
  CARGO_PROFILE_DEV_DEBUG=line-tables-only \
  CARGO_TARGET_DIR=/var/tmp/louiselm-skills-target \
  cargo test --manifest-path /home/vm/skills-core/Cargo.toml --all-features --locked
```

`prepare` installs `libssl-dev` for the OpenSSL development dependency already
declared by `skills-core`; its headers and `openssl.pc` are needed in addition
to the runtime libraries. This happens during trusted preparation, before
normal startup restricts guest egress. Refresh a stale baseline with `prepare`,
rather than enabling network access in a test guest to install missing headers.

`prepare` copies committed `skills-core` sources, all six shared JSON fixtures
listed above, and the recovery guide included by the onboarding test. These
files are compile prerequisites for the full test suite; exporting only the
crate is incomplete. It fetches locked dependencies and compiles all tests
offline without running them.
Builds use the same line-table debug metadata as the skills-core CI gate.
The clean baseline thus retains dependency and build caches across resets.
Normal builds are offline; do not silently enable guest egress.

An interrupted `prepare` is never resumed inside its partially installed disk.
The next attempt, with the VM stopped, retains that build disk, its UEFI
variables and serial log under `interrupted.*`, then provisions a fresh overlay
from the checksum-verified Debian image. It does not regenerate trust checksums
from the interrupted installation. The verifier's offline check must pass before
the completed disk is synced, shut down and published as a prepared base.
Retained interrupted disks are evidence, not prepared bases or reusable caches.

The base is named by its provisioning inputs: `prepared-<id>.qcow2`, where the
id hashes the Debian image checksum, the package list, the Rust toolchain and
`Cargo.lock` at `HEAD`, plus the bytes of `scripts/verifier-toolchain`. Checkout
paths do not affect the ID: identical provisioning inputs select the same base.
`plan` prints the current `base_image`. After any of those inputs change:

```sh
./scripts/launcher-vm prepare         # builds the new base; the old one stays
./scripts/launcher-vm reset --discard # archives the old overlay, new one on the new base
```

Until then `start` and `reset` refuse with that instruction. `start` also
refuses an overlay built on another base, rather than failing later inside the
guest. A base is never overwritten or deleted by the script: archived overlays
(`discarded.*`) and retained disks keep their backing file. Delete an old base
by hand only after checking with `qemu-img info` that no kept overlay uses it
(louiselm-6y1ee).

Correcting the earlier path-dependent fingerprint changes existing base IDs.
Old bases and overlays stay intact; the same explicit `prepare` and
`reset --discard` procedure applies. Startup never accepts or rebases a retained
disk merely because its previous ID included a checkout path (louiselm-d7mxk).

The default launcher VM has one shared systemd unit and SSH port, so do not prepare
that default while another default guest is active or in use. Parallel throwaway
gates use `--slot` instead. All commands that connect to or
stop a running VM verify its QEMU state directory against the selected cache.
If the VM belongs to another cache, they refuse before SSH or shutdown. Inspect
`systemctl --user show louiselm-launcher-vm.service -p ExecStart` and use the
original `XDG_CACHE_HOME` only when that guest is the intended target. Do not
remove SSH pins or disable host-key checking to work around a cache mismatch.
`status` still reports the shared unit; it does not prove cache ownership.

Existing privileged CI recipes are in `.github/workflows/ci.yml`, under
`cargo (skills-core)`. Execute them **inside the guest**. Keep build artifacts
under `/var/tmp/louiselm-skills-target`, mode `0755`, so the assigned test UID
can traverse them (louiselm-4p9v).

The privileged registry step runs the entire registry integration binary with
`LOUISELM_REQUIRE_ROOT_REGISTRY=1`. It rejects missing root/initial-user-namespace
authority instead of skipping. Runtime trees must contain only root-owned
regular files and directories, without group/other write permission; even
internal symlinks, FIFOs and sockets are refused. Unlisted immutable files are
supported, but their contents are not added to the existing measurement format.

The production relay step runs the library tests selected by
`launch_supervisor::system::relay_tests` with `LOUISELM_REQUIRE_SYSTEM_RELAY=1`.
Build `louiselm-launch` first, as in CI: the fixture requires its real bootstrap
and Bubblewrap, and cannot silently skip when the flag is set. It proves
quiescence and direct Disposal close controller I/O after a positive-control
echo, with the controller left open. These NamespaceOnly fixtures do not prove
assigned outer identity or end-to-end Verified posture.

The privileged supervisor composition runs three scenarios through the production
relay: an Agent exits successfully after echo while its controller remains open;
and a controller closes stdin, with the fake broker acknowledging the receipt
chain and settling any controller-loss Park before Disposal; and, after a
positive-control echo, the controller closes its output read half while keeping
input open. The resulting real relay write failure must produce a causal
`relay_failed` terminal receipt before returning its error. All three check
actual outer credentials. The ordinary kernel-signal regression separately proves
handoff survival and retained parent-death protection, without root or unsafe code.

Prove initial-user-namespace identity with
`LOUISELM_REQUIRE_INITIAL_HOST_IDENTITY=1`; a passing test that printed a
skip is not conformance evidence. Fake-broker tests do not prove the installed
real-broker ceremony. The remaining broker work is `louiselm-qbr.5.1.1`.

The nonprivileged wrapper contract is checked by
`./scripts/test-launcher-vm.sh`; it executes no VM, download, or sudo command.

## Embedded Sender guard

The `Sender guard object and loader (disposable KVM)` CI job prepares this same pinned
guest and runs both gates below. Fresh preparation includes `clang`,
`linux-libc-dev`, `libbpf-dev`, `libelf-dev`, Python 3 and `iproute2`; a base
prepared from an older package list is refused until the next `prepare`.

```sh
./scripts/launcher-vm start
git archive HEAD scripts/test-sender-guard.py scripts/test-sender-guard-loader.py scripts/test-sender-guard-handoff.py scripts/probes/codex-kernel-guard \
  skills-core/src/launch_supervisor/sender_guard/binding.bpf.c skills-core/src/launch_supervisor/sender_guard/lifecycle.bpf.c |
  ./scripts/launcher-vm exec tar -x -C /var/tmp
./scripts/launcher-vm exec python3 /var/tmp/scripts/test-sender-guard.py \
  --disposable-vm /var/tmp/louiselm-skills-target/debug/louiselm-launch
./scripts/launcher-vm exec sudo -n python3 /var/tmp/scripts/test-sender-guard-loader.py \
  /var/tmp/louiselm-skills-target/debug/deps
./scripts/launcher-vm exec sudo -n python3 /var/tmp/scripts/test-sender-guard-handoff.py \
  /var/tmp/louiselm-skills-target/debug/deps /var/tmp/louiselm-skills-target/debug/deps
./scripts/launcher-vm stop
```

Preparation builds the launcher from the archived crate. Transfer and rebuild
explicitly selected changed sources when testing uncommitted work. The gate
extracts the object from that launcher without privilege, checks its six
programs, eight maps and BTF data, then loads those bytes using the existing
ownership probe and system libbpf inside the guest. It also compiles the
binding-only missing-owner-hook negative control from the shared source.

All four ownership variants are required: owner death at the actual upstream
write, death before admission, owner exec with orderly close, and broker crash.
They retain helper-denial positive controls, protected pins/frozen maps and
confirmed cleanup. The second gate invokes the production Rust loader through
the library-test executable, with distinct-UID broker/runtime fixtures and real
authenticated enrollment responses. It checks two Sessions sharing an upstream,
helper denials, runtime/supervisor exit and exec, broker crash, revision,
connection retirement and disposal. A cached admission cannot cross loss at the
actual write. All owned map IDs must disappear after cleanup. A directory
argument requires exactly one library-test executable; an exact path can be
used for transferred local builds.

Production Provider activation remains separate; a passing result is component
evidence, not installed conformance or a Verified Session. The host needs no
root access, account key or Provider
connection. Missing KVM/BPF-LSM/BTF or failed probes fail the gate, never skip.
