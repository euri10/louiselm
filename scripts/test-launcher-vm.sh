#!/usr/bin/env bash
set -euo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
vm="$script_dir/launcher-vm"
fido_probe="$script_dir/launcher-vm-fido"
sh -n "$fido_probe"

# The plan is the same argv used to launch, without downloads or VM side effects.
plan=$(bash "$vm" plan)
jq -e '
  .schema == "louiselm.launcher-vm.plan/1" and
  .network == "restricted" and
  (.qemu | index("q35,accel=kvm")) != null and
  (.qemu | index("4096")) != null and
  (.qemu | any(test("^file=.*/run\\.qcow2,format=qcow2,cache=none,if=none,id=root$"))) and
  (.qemu | index("2")) != null and
  (.qemu | index("-no-reboot")) != null and
  (.qemu | index("file=/usr/share/OVMF/OVMF_CODE_4M.fd,format=raw,if=pflash,readonly=on")) != null and
  (.qemu | index("user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:22554-:22")) != null and
  (.qemu | index("on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny")) != null and
  (.systemd | index("MemoryMax=5G")) != null and
  (.systemd | index("MemorySwapMax=0")) != null and
  (.systemd | index("CPUQuota=200%")) != null and
  (.systemd | index("RuntimeMaxSec=3600")) != null and
  ([.qemu[] | select(test("virtfs|virtiofs|usb-host|recovery-usb|u2f|pcap|vhost-vsock|guestfwd|/dev/sd"))] | length) == 0 and
  (.base_image | test("/louiselm-launcher-vm/prepared-[0-9a-f]{16}\\.qcow2$"))
' <<<"$plan" >/dev/null

# Real Provider acceptance opts the guest into egress; normal starts stay offline.
provider_plan=$(bash "$vm" plan --provider-egress)
jq -e '
  .network == "provider-egress" and
  (.qemu | index("user,id=net0,restrict=off,hostfwd=tcp:127.0.0.1:22554-:22")) != null and
  ([.qemu[] | select(test("guestfwd|virtfs|virtiofs|vhost-vsock"))] | length) == 0
' <<<"$provider_plan" >/dev/null
if bash "$vm" plan --provider-egress --yubikey 003:002 >/dev/null 2>&1; then
  echo 'accepted simultaneous Provider egress and hardware passthrough' >&2; exit 1
fi

# Recovery access is explicit and pins both the address and the known token.
recovery_plan=$(bash "$vm" plan --yubikey 003:002)
jq -e '
  (.qemu | index("qemu-xhci,id=recovery-usb")) != null and
  (.qemu | index("usb-host,bus=recovery-usb.0,hostbus=3,hostaddr=2,vendorid=0x1050,productid=0x0407")) != null and
  (.qemu | index("user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:22554-:22")) != null
' <<<"$recovery_plan" >/dev/null
for selector in 0:2 3:0 256:2 3:256 3:2,pcap=/tmp/capture /dev/hidraw2; do
  if bash "$vm" plan --yubikey "$selector" >/dev/null 2>&1; then
    echo 'accepted unsafe USB selector' >&2; exit 1
  fi
done
for port in 0 22 22554 65536 123456789123456789 1234:remote:22; do
  if bash "$vm" forward "$port" >/dev/null 2>&1; then
    echo 'accepted unsafe browser port' >&2; exit 1
  fi
done
if bash "$vm" terminal </dev/null >/dev/null 2>&1; then
  echo 'accepted non-operator terminal' >&2; exit 1
fi

# Refuse unsafe QEMU option characters and malformed invocations before effects.
if XDG_CACHE_HOME='relative' bash "$vm" plan >/dev/null 2>&1; then
  echo 'accepted relative state path' >&2; exit 1
fi
if XDG_CACHE_HOME='/tmp/cache,option' bash "$vm" plan >/dev/null 2>&1; then
  echo 'accepted QEMU option injection' >&2; exit 1
fi
XDG_CACHE_HOME='/tmp/regular-cache' bash "$vm" plan >/dev/null
if bash "$vm" reset >/dev/null 2>&1; then
  echo 'reset did not require explicit discard acknowledgement' >&2; exit 1
fi
if bash "$vm" exec >/dev/null 2>&1; then
  echo 'exec accepted no command' >&2; exit 1
fi

# A private fixture substitutes only process/SSH endpoints, never starts QEMU.
test_dir=$(mktemp -d "${TMPDIR:-/var/tmp}/louiselm-vm-test.XXXXXX")
interrupted_archive=
vm_fixture_pid=
cleanup() {
  if [[ -n $vm_fixture_pid ]]; then
    kill "$vm_fixture_pid" 2>/dev/null || true
    wait "$vm_fixture_pid" 2>/dev/null || true
  fi
  rm -rf -- "$test_dir/checkout-one" "$test_dir/checkout two"
  if [[ -n $interrupted_archive ]]; then
    rm -r -- "$interrupted_archive"
  fi
  rm -f -- "$test_dir/poweroff" "$test_dir/bin/systemctl" "$test_dir/bin/ssh" "$test_dir/bin/udevadm" "$test_dir/ssh-args" \
    "$test_dir/bin/prepare-provision" "$test_dir/bin/scp" "$test_dir/bin/qemu-img" \
    "$test_dir/prepare-commands" "$test_dir/prepare-archive" "$test_dir/prepare-argv" \
    "$test_dir/hold" "$test_dir/kvm" "$test_dir/other cache/louiselm-launcher-vm/control.lock" \
    "$test_dir/bin/prepare-refusal" "$test_dir/bin/"{curl,sha512sum,qemu-system-x86_64,xorriso,rustup,systemd-run} \
    "$test_dir/cache/louiselm-launcher-vm/"{build*.qcow2,build*.vars.fd,serial.log,debian*.qcow2} \
    "$test_dir/cache/louiselm-launcher-vm/"prepared*.qcow2{,.vars.fd} \
    "$test_dir/cache/louiselm-launcher-vm/"{client-key,client-key.pub,host-key,host-key.pub,known_hosts,seed.iso} \
    "$test_dir/cache/louiselm-launcher-vm/run.qcow2" \
    "$test_dir/cache/louiselm-launcher-vm/control.lock"
  if [[ -d $test_dir/firmware ]]; then
    rm -- "$test_dir/firmware/"{OVMF_CODE_4M.fd,OVMF_VARS_4M.fd}
    rmdir -- "$test_dir/firmware"
  fi
  if [[ -d $test_dir/cache/louiselm-launcher-vm/seed ]]; then
    rm -- "$test_dir/cache/louiselm-launcher-vm/seed/"{meta-data,user-data}
    rmdir -- "$test_dir/cache/louiselm-launcher-vm/seed"
  fi
  if [[ -d $test_dir/fido ]]; then
    rm -f -- "$test_dir/fido/usb/1-1/"{idVendor,idProduct,bConfigurationValue} \
      "$test_dir/fido/hidraw/hidraw0/device" "$test_dir/fido/nodes/hidraw0"
    rmdir -- "$test_dir/fido/usb/1-1/fido" "$test_dir/fido/usb/2-1/fido" \
      "$test_dir/fido/usb/1-1" "$test_dir/fido/usb/2-1" "$test_dir/fido/usb" \
      "$test_dir/fido/hidraw/hidraw0" "$test_dir/fido/hidraw" \
      "$test_dir/fido/nodes" "$test_dir/fido"
  fi
  rmdir -- "$test_dir/other cache/louiselm-launcher-vm" "$test_dir/other cache" \
    "$test_dir/cache/louiselm-launcher-vm" "$test_dir/cache" "$test_dir/bin" "$test_dir"
}
trap cleanup EXIT
mkdir -m 700 -p "$test_dir/bin" "$test_dir/cache/louiselm-launcher-vm"
cat >"$test_dir/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
if [[ -n ${VM_TEST_DISPOSE:-} && -f ${VM_TEST_PREPARE_ARGV:-} ]]; then
  VM_TEST_ACTIVE=1 VM_TEST_LOAD=loaded
fi
if [[ -n ${VM_TEST_DISPOSE:-} && -f $VM_TEST_DISPOSE ]]; then
  VM_TEST_ACTIVE=0
  VM_TEST_LOAD=${VM_TEST_AFTER_POWEROFF:-not-found}
fi
case $2 in
  is-active) [[ ${VM_TEST_ACTIVE:-0} == 1 ]] ;;
  is-failed) exit 1 ;;
  stop) echo stop >>"${VM_TEST_DISPOSE:?}"; exit 47 ;;
  show)
    if [[ $* == *MainPID* ]]; then echo "${VM_TEST_PID:-0}"
    else echo "${VM_TEST_LOAD:-not-found}"; fi
    ;;
  *) exit 1 ;;
esac
MOCK
cat >"$test_dir/bin/ssh" <<'MOCK'
#!/usr/bin/env bash
if [[ ${@: -1} == 'step-fixture ' || ${@: -1} == 'cancel-fixture ' ||
      ( -n ${VM_TEST_DISPOSE:-} && ${@: -1} == *'apt-get update -qq ' ) ]]; then
  # Require exclusion even when SSH closes extra descriptors.
  exec 9>&-
  trap 'echo cancelling; read -r -t 40 reply && [[ $reply == release ]] || exit 99; exit 143' TERM
  if [[ ${@: -1} == 'cancel-fixture ' ]]; then kill -TERM "$$"; fi
  echo ready
  read -r -t 40
  exit 99
fi
if [[ -n ${VM_TEST_DISPOSE:-} && ${@: -1} == 'sudo -n poweroff ' ]]; then
  if flock -n "$XDG_CACHE_HOME/louiselm-launcher-vm/control.lock" true; then
    echo unlocked >>"$VM_TEST_DISPOSE"
    exit 1
  fi
  echo poweroff >>"$VM_TEST_DISPOSE"
  exit 0
fi
if [[ -n ${VM_TEST_PREPARE_LOG:-} ]]; then
  guest_command=${@: -1}
  printf '%s\n' "$guest_command" >>"$VM_TEST_PREPARE_LOG"
  if [[ $guest_command == 'tar -x -C /home/vm ' ]]; then
    tar -tf - >"$VM_TEST_PREPARE_ARCHIVE"
  fi
  exit 0
fi
printf '%s\n' "$@" >"$VM_TEST_SSH_ARGS"
exit 42
MOCK
chmod +x "$test_dir/bin/systemctl" "$test_dir/bin/ssh"
export XDG_CACHE_HOME="$test_dir/cache" PATH="$test_dir/bin:$PATH"
export VM_TEST_ACTIVE=1 VM_TEST_LOAD=loaded VM_TEST_SSH_ARGS="$test_dir/ssh-args"
mkdir -m 700 -p "$test_dir/other cache/louiselm-launcher-vm"
mkfifo "$test_dir/hold"
exec 7<>"$test_dir/hold"
# Only the process argv is doubled: no QEMU, SSH server or real unit starts.
bash -c 'exec -a /usr/bin/qemu-system-x86_64 bash -c "read -r -t 600" -serial "$1"' \
  _ "file:$XDG_CACHE_HOME/louiselm-launcher-vm/serial.log" <&7 &
vm_fixture_pid=$!
export VM_TEST_PID=$vm_fixture_pid
for attempt in {1..100}; do
  if tr '\0' '\n' <"/proc/$vm_fixture_pid/cmdline" | grep -Fxq /usr/bin/qemu-system-x86_64; then break; fi
  sleep 0.01
done
base=$(bash "$vm" plan | jq -r .base_image)
# louiselm-d7mxk: identical inputs must select the same base from any checkout.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
for checkout in "$test_dir/checkout-one" "$test_dir/checkout two"; do
  mkdir -p "$checkout/scripts" "$checkout/skills-core"
  cp -- "$vm" "$script_dir/verifier-toolchain" "$script_dir/launcher-guest-updates" "$checkout/scripts/"
  cp -- "$script_dir/../rust-toolchain.toml" "$checkout/"
  git -C "$script_dir/.." show HEAD:skills-core/Cargo.lock >"$checkout/skills-core/Cargo.lock"
  git init -q --template= --initial-branch=main "$checkout"
  git -C "$checkout" add -- skills-core/Cargo.lock
  git -C "$checkout" -c user.name=Fixture -c user.email=fixture@example.invalid \
    -c core.hooksPath=/dev/null commit --no-gpg-sign -qm fixture
  checkout_base=$(bash "$checkout/scripts/launcher-vm" plan | jq -r .base_image)
  [[ $checkout_base == "$base" ]] || { echo 'identical checkout inputs selected a different VM base' >&2; exit 1; }
done
changed_checkout="$test_dir/checkout two"
printf '\n# changed verifier bytes\n' >>"$changed_checkout/scripts/verifier-toolchain"
changed_base=$(bash "$changed_checkout/scripts/launcher-vm" plan | jq -r .base_image)
[[ $changed_base != "$base" ]] || { echo 'changed verifier bytes reused the VM base' >&2; exit 1; }
cp -- "$script_dir/verifier-toolchain" "$changed_checkout/scripts/verifier-toolchain"
printf '\n# changed locked dependencies\n' >>"$changed_checkout/skills-core/Cargo.lock"
git -C "$changed_checkout" add -- skills-core/Cargo.lock
git -C "$changed_checkout" -c user.name=Fixture -c user.email=fixture@example.invalid \
  -c core.hooksPath=/dev/null commit --no-gpg-sign -qm 'changed lockfile'
changed_base=$(bash "$changed_checkout/scripts/launcher-vm" plan | jq -r .base_image)
[[ $changed_base != "$base" ]] || { echo 'changed HEAD lockfile reused the VM base' >&2; exit 1; }
for change in 's/^image_sha=/image_sha=changed-/' \
  's/^packages=(bubblewrap/packages=(changed-package bubblewrap/' \
  's/ libssl-dev//'; do
  sed "$change" "$vm" >"$test_dir/checkout-one/scripts/launcher-vm"
  changed_base=$(bash "$test_dir/checkout-one/scripts/launcher-vm" plan | jq -r .base_image)
  [[ -n $changed_base && $changed_base != "$base" ]] || { echo "changed provisioning input reused the VM base: $change" >&2; exit 1; }
done
# The guest toolchain is the repository's one Rust pin.
cp -- "$vm" "$test_dir/checkout-one/scripts/launcher-vm"
pin="$test_dir/checkout-one/rust-toolchain.toml"
sed 's/^channel = .*/channel = "1.0.0"/' "$script_dir/../rust-toolchain.toml" >"$pin"
changed_base=$(bash "$test_dir/checkout-one/scripts/launcher-vm" plan | jq -r .base_image)
[[ -n $changed_base && $changed_base != "$base" ]] || { echo 'changed Rust toolchain reused the VM base' >&2; exit 1; }
sed 's/^channel = .*/channel = "stable"/' "$script_dir/../rust-toolchain.toml" >"$pin"
if message=$(bash "$test_dir/checkout-one/scripts/launcher-vm" plan 2>&1); then
  echo 'planned a VM base from a floating Rust toolchain' >&2; exit 1
fi
grep -Fq 'exact stable release' <<<"$message" || { echo "unhelpful toolchain refusal: $message" >&2; exit 1; }
cp -- "$script_dir/../rust-toolchain.toml" "$pin"
# louiselm-6y1ee: a base built from other provisioning inputs is never used.
touch "$test_dir/cache/louiselm-launcher-vm/prepared.qcow2"
export VM_TEST_ACTIVE=0 VM_TEST_LOAD=not-found
if message=$(bash "$vm" start 2>&1); then
  echo 'started without a base for the current provisioning inputs' >&2; exit 1
fi
grep -Fq 'run prepare' <<<"$message" || { echo "unhelpful missing-base refusal: $message" >&2; exit 1; }
if bash "$vm" reset --discard >/dev/null 2>&1; then
  echo 'reset created an overlay without a current base' >&2; exit 1
fi

# An interrupted prepare must retain its evidence and start from the pinned
# image, not retry inside the partially installed verifier/Rustup disk.
build=${base/prepared-/build-}
printf 'interrupted build\n' >"$build"
printf 'interrupted UEFI\n' >"$build.vars.fd"
printf 'interrupted serial\n' >"$test_dir/cache/louiselm-launcher-vm/serial.log"
touch "$test_dir/cache/louiselm-launcher-vm/$(jq -r '.image_url | split("/")[-1]' <<<"$plan")"
cat >"$test_dir/bin/prepare-refusal" <<'MOCK'
#!/usr/bin/env bash
exit 43
MOCK
chmod +x "$test_dir/bin/prepare-refusal"
for tool in curl sha512sum qemu-system-x86_64 xorriso rustup systemd-run; do
  ln -s prepare-refusal "$test_dir/bin/$tool"
done
export VM_TEST_ACTIVE=1 VM_TEST_LOAD=loaded
if bash "$vm" prepare >/dev/null 2>&1; then
  echo 'prepare accepted a live VM unit' >&2; exit 1
fi
[[ -f $build && -f $build.vars.fd ]] || { echo 'prepare moved a protected live disk' >&2; exit 1; }
export VM_TEST_ACTIVE=0 VM_TEST_LOAD=not-found
touch "$base"
bash "$vm" prepare >/dev/null
[[ -f $build && -f $build.vars.fd ]] || { echo 'prepare moved evidence after successful publication' >&2; exit 1; }
rm -- "$base"
if bash "$vm" prepare >/dev/null 2>&1; then
  echo 'prepare accepted the deliberately invalid pinned-image fixture' >&2; exit 1
fi
archives=("$test_dir/cache/louiselm-launcher-vm/"interrupted.*)
[[ ${#archives[@]} == 1 && -d ${archives[0]} ]] || { echo 'interrupted preparation was not retained separately' >&2; exit 1; }
interrupted_archive=${archives[0]}
[[ ! -e $build && ! -e $build.vars.fd ]] || { echo 'prepare reused the interrupted disk' >&2; exit 1; }
[[ $(<"$interrupted_archive/${build##*/}") == 'interrupted build' ]] || { echo 'lost interrupted disk evidence' >&2; exit 1; }
[[ $(<"$interrupted_archive/${build##*/}.vars.fd") == 'interrupted UEFI' ]] || { echo 'lost interrupted UEFI evidence' >&2; exit 1; }
[[ $(<"$interrupted_archive/serial.log") == 'interrupted serial' ]] || { echo 'lost interrupted serial evidence' >&2; exit 1; }
for tool in curl sha512sum qemu-system-x86_64 xorriso rustup systemd-run; do
  rm -- "$test_dir/bin/$tool"
done

# louiselm-gg5r: exercise prepare's real package, archive and Cargo commands.
# Only external endpoints are doubled; no package install, VM or download runs.
# The no-VM CI runner need not have OVMF or KVM access (louiselm-z1x6p):
# use disposable firmware/device fixtures and export actual checkout sources.
mkdir -- "$test_dir/firmware"
touch "$test_dir/kvm" "$test_dir/firmware/"{OVMF_CODE_4M.fd,OVMF_VARS_4M.fd}
export VM_TEST_SOURCE_ROOT="$script_dir/.."
prepare_vm="$test_dir/checkout-one/scripts/launcher-vm"
sed -e "s@/usr/share/OVMF/@$test_dir/firmware/@g" \
  -e "s@/dev/kvm@$test_dir/kvm@g" \
  -e 's/git -C "\$project_root" archive HEAD/git -C "$VM_TEST_SOURCE_ROOT" archive HEAD/' \
  "$vm" >"$prepare_vm"
cat >"$test_dir/bin/prepare-provision" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case ${0##*/} in
  sha512sum) read -r _ ;;
  qemu-img) touch -- "${@: -2:1}" ;;
  systemd-run) printf '%s\n' "$@" >"$VM_TEST_PREPARE_ARGV" ;;
  scp|xorriso) ;;
  *) exit 43 ;;
esac
MOCK
chmod +x "$test_dir/bin/prepare-provision"
for tool in curl sha512sum qemu-system-x86_64 qemu-img xorriso rustup systemd-run scp; do
  ln -s prepare-provision "$test_dir/bin/$tool"
done
export VM_TEST_PREPARE_LOG="$test_dir/prepare-commands"
export VM_TEST_PREPARE_ARCHIVE="$test_dir/prepare-archive"
export VM_TEST_PREPARE_ARGV="$test_dir/prepare-argv"

# louiselm-i3k30: model one possible overlap. The hosted lock holder is unknown.
# Use the actual disposal arguments, never evaluate workflow shell as test code.
workflow="$script_dir/../.github/workflows/ci.yml"
sender_action="$script_dir/../.github/actions/sender-guard-vm/action.yml"
read -r -a dispose_args < <(awk '
  /- name: Dispose the guest$/ { disposal=1; next }
  disposal && /^      - |^  [^ ]/ { exit 1 }
  disposal && $1 == "./scripts/launcher-vm" && $2 == "stop" { $1=""; print; exit }
' "$workflow")
dispose() { timeout 20 bash "$vm" "${dispose_args[@]}"; }
wait_message='launcher-vm: waiting up to 10s for the VM command lock'
export VM_TEST_DISPOSE="$test_dir/poweroff"
dispose_during_cancel() {
  dispose 2>&1 | {
    read -r event
    [[ $event == "$wait_message" ]] || {
      echo "expected disposal to wait during cancellation, got: $event" >&2; exit 1
    }
    # Prepare has its own EXIT trap. Only it can power off before release.
    if [[ -n ${VM_TEST_PREPARE_ARGV:-} ]]; then
      [[ $(<"$VM_TEST_DISPOSE") == poweroff ]]
    else
      [[ ! -e $VM_TEST_DISPOSE ]]
    fi
    echo release >&6
    cat
  }
}

# Model #8287/#8290 with signals to the step shell alone. Keep a following
# command to prevent tail exec. Pass fixture events outside captured stdout.
cancel_step() {
  local step_pid event result
  coproc STEP {
    exec env --default-signal=INT GITHUB_ACTIONS=true bash -ec "$1" _ "${2:-$vm}" "$step_command"
  }
  step_pid=$STEP_PID
  exec 5<&"${STEP[0]}" 6>&"${STEP[1]}"
  read -r -t 10 event <&5
  [[ $event == ready ]]
  kill -INT "$step_pid"
  kill -TERM "$step_pid"
  result=0
  wait "$step_pid" || result=$?
  [[ $result == 143 ]]
  read -r -t 10 event <&5 && [[ $event == cancelling ]] || {
    echo 'step cancellation did not reach foreground SSH' >&2; exit 1
  }
  dispose_during_cancel
  [[ $(<"$VM_TEST_DISPOSE") == poweroff ]]
  exec 5<&- 6>&-
  rm -- "$VM_TEST_DISPOSE"
}
step_command='bash "$1" exec step-fixture; exit 99'

# Job 153195246075 was cancelled after disabling automatic updates. Model
# the next SSH call hanging. Prepare must never publish an interrupted base.
grep -Eq '^[[:space:]]+exec \./scripts/launcher-vm prepare$' "$sender_action" || {
  echo 'CI must exec the preparation step' >&2; exit 1
}
cancel_step 'exec bash "$1" prepare' "$prepare_vm"
[[ ! -e $base && -e $build ]]
rm -- "$build" "$build.vars.fd" "$VM_TEST_PREPARE_ARGV" "$VM_TEST_PREPARE_LOG"
unset VM_TEST_DISPOSE

bash "$prepare_vm" prepare >/dev/null
grep -Fxq 'sudo -n sh -s -- disable ' "$VM_TEST_PREPARE_LOG" || {
  echo 'prepare did not disable automatic package updates' >&2; exit 1
}
grep -Fxq 'sudo -n sh -s -- check ' "$VM_TEST_PREPARE_LOG" || {
  echo 'prepare omitted the automatic package update gate' >&2; exit 1
}
awk '/sudo -n sh -s -- disable / { sealed=1 }
  /apt-get update/ { if (!sealed) exit 1 }' "$VM_TEST_PREPARE_LOG" || {
  echo 'prepare refreshed packages before disabling automatic updates' >&2; exit 1
}
grep -Fxq 'bootcmd:' "$test_dir/cache/louiselm-launcher-vm/seed/user-data"
grep -Fq 'cloud-init-per instance louiselm-no-auto-updates' "$test_dir/cache/louiselm-launcher-vm/seed/user-data"
grep -Fq 'systemctl mask --now "$@"' "$test_dir/cache/louiselm-launcher-vm/seed/user-data"
grep -Eq 'apt-get install .* libssl-dev( |$)' "$VM_TEST_PREPARE_LOG" || {
  echo 'prepare omitted the declared OpenSSL development dependency' >&2; exit 1
}
for prerequisite in skills-core/Cargo.toml skills-core/Cargo.lock scripts/bead-rehearse.lua docs/recovery-ceremony.md \
  tests/fixtures/verified_posture_v1.json tests/fixtures/provider_config.json \
  tests/fixtures/preflight_v1.json tests/fixtures/preflight_request_v2.json \
  tests/fixtures/broker_attention_projection.json tests/fixtures/provider_metadata_disclosure.json; do
  grep -Fxq "$prerequisite" "$VM_TEST_PREPARE_ARCHIVE" || {
    echo "prepare omitted compile prerequisite: $prerequisite" >&2; exit 1
  }
done
grep -Fq 'cargo test --manifest-path /home/vm/skills-core/Cargo.toml --all-features --locked --offline --no-run ' \
  "$VM_TEST_PREPARE_LOG" || { echo 'prepare did not compile locked tests offline' >&2; exit 1; }
grep -Fxq 'user,id=net0,restrict=off,hostfwd=tcp:127.0.0.1:22554-:22' \
  "$VM_TEST_PREPARE_ARGV"
[[ -f $base && $(stat -c %a -- "$base") == 400 ]] || {
  echo 'prepare did not publish an immutable baseline' >&2; exit 1
}
unset VM_TEST_PREPARE_LOG VM_TEST_PREPARE_ARCHIVE VM_TEST_PREPARE_ARGV VM_TEST_SOURCE_ROOT
for tool in curl sha512sum qemu-system-x86_64 qemu-img xorriso rustup systemd-run scp; do
  rm -- "$test_dir/bin/$tool"
done

touch "$base"
qemu-img create -q -u -f qcow2 -F qcow2 -b "$test_dir/cache/louiselm-launcher-vm/prepared.qcow2" \
  "$test_dir/cache/louiselm-launcher-vm/run.qcow2" 1G
if message=$(bash "$vm" start 2>&1); then
  echo 'started an overlay built on a stale base' >&2; exit 1
fi
grep -Fq 'reset --discard' <<<"$message" || { echo "unhelpful stale-overlay refusal: $message" >&2; exit 1; }
rm -- "$test_dir/cache/louiselm-launcher-vm/run.qcow2"
export VM_TEST_ACTIVE=1 VM_TEST_LOAD=loaded
if bash "$vm" start --yubikey 003:002 >/dev/null 2>&1; then
  echo 'accepted hardware attachment to active VM' >&2; exit 1
fi
if bash "$vm" start --provider-egress >/dev/null 2>&1; then
  echo 'accepted network-mode change to active VM' >&2; exit 1
fi
if bash "$vm" start >/dev/null 2>&1; then
  echo 'accepted ambiguous network mode on active VM' >&2; exit 1
fi
if bash "$vm" reset --discard >/dev/null 2>&1; then
  echo 'reset accepted a live unit' >&2; exit 1
fi
set +e
bash "$vm" exec printf '%s' 'space; $literal'
result=$?
set -e
[[ $result == 42 ]] || { echo 'lost remote exit status' >&2; exit 1; }
for option in StrictHostKeyChecking=yes IdentityAgent=none ForwardAgent=no BatchMode=yes; do
  grep -Fxq "$option" "$test_dir/ssh-args"
done
grep -Fxq 'printf %s space\;\ \$literal ' "$test_dir/ssh-args"
# louiselm-w9xgw: the unit/port is shared; another cache must never connect or stop it.
rm -- "$test_dir/ssh-args"
for action in 'exec true' stop 'forward 43219' 'put fixture /home/vm/fixture' 'get /home/vm/fixture fixture'; do
  if message=$(XDG_CACHE_HOME="$test_dir/other cache" bash "$vm" $action 2>&1); then
    echo "wrong cache accepted $action" >&2; exit 1
  fi
  grep -Fq 'running VM belongs to a different cache' <<<"$message" || {
    echo "wrong cache reached $action instead of refusing: $message" >&2; exit 1
  }
  [[ ! -e $test_dir/ssh-args ]] || { echo 'wrong-cache command reached SSH' >&2; exit 1; }
done
if message=$(VM_TEST_PID=0 bash "$vm" exec true 2>&1); then
  echo 'accepted an unidentifiable running VM' >&2; exit 1
fi
grep -Fq 'cannot identify running VM' <<<"$message" || { echo "wrong identity refusal: $message" >&2; exit 1; }
[[ ! -e $test_dir/ssh-args ]] || { echo 'unidentifiable VM reached SSH' >&2; exit 1; }

export VM_TEST_DISPOSE="$test_dir/poweroff"
cancel_step "$step_command"

# A surviving command-substitution shell or recovery coordinator would keep
# timeout parented after the step dies. Check the workflow uses the same
# exec forms exercised below, without running arbitrary workflow text.
awk '
  /\$\(.*(launcher-vm|controller_guest)/ {
    if (!/\$\(exec /) { print "missing exec at action.yml:" NR > "/dev/stderr"; failed=1 }
    captures++
  }
  /bash scripts\/test-consumed-recovery-vm / { recovery=($1 == "exec") }
  END {
    if (!captures || !recovery) print "expected guest captures and exec into recovery" > "/dev/stderr"
    exit (failed || !captures || !recovery)
  }
' "$sender_action"
cancel_step 'exec 3>&1; library_test=$(exec bash "$1" exec step-fixture >&3); exit 99'
cancel_step 'exec bash -ec "$2" _ "$1"'

coproc CANCEL { bash "$vm" exec cancel-fixture; }
cancel_pid=$CANCEL_PID
exec 6>&"${CANCEL[1]}"
read -r -t 10 event <&"${CANCEL[0]}"
[[ $event == cancelling ]]
result=0
message=$(timeout 5 bash "$vm" stop 2>&1) || result=$?
[[ $result == 1 && $message == 'launcher-vm: another VM command is running' ]]
dispose_during_cancel
exec 6>&-
result=0
wait "$cancel_pid" || result=$?
[[ $result == 143 && $(<"$VM_TEST_DISPOSE") == poweroff ]]
dispose
[[ $(<"$VM_TEST_DISPOSE") == poweroff ]]
rm -- "$VM_TEST_DISPOSE"
result=0
message=$(XDG_CACHE_HOME="$test_dir/other cache" dispose 2>&1) || result=$?
[[ $result == 1 && $message == *'running VM belongs to a different cache'* ]]
[[ ! -e $VM_TEST_DISPOSE && ! -e $VM_TEST_SSH_ARGS ]]
result=0
VM_TEST_AFTER_POWEROFF=loaded dispose || result=$?
[[ $result == 47 && $(<"$VM_TEST_DISPOSE") == $'poweroff\nstop' ]]
rm -- "$VM_TEST_DISPOSE"

# Sustained contention must fail without a shutdown attempt.
exec 8>"$test_dir/cache/louiselm-launcher-vm/control.lock"
flock -n 8
result=0
message=$(dispose 2>&1) || result=$?
[[ $result == 1 && $message == "$wait_message"$'\nlauncher-vm: could not acquire the VM command lock within 10s' ]]
[[ ! -e $VM_TEST_DISPOSE && ! -e $VM_TEST_SSH_ARGS ]]
unset VM_TEST_DISPOSE

# Long-lived tunnels must not reserve the mutation lock or expose the LAN.
set +e
bash "$vm" forward 043219 >/dev/null 2>&1
result=$?
set -e
[[ $result == 64 ]] || { echo 'accepted ambiguous port spelling' >&2; exit 1; }
set +e
bash "$vm" forward 43219
result=$?
set -e
[[ $result == 42 ]] || { echo 'lost tunnel exit status or held control lock' >&2; exit 1; }
for option in StrictHostKeyChecking=yes IdentityAgent=none ForwardAgent=no BatchMode=yes ExitOnForwardFailure=yes 127.0.0.1:43219:127.0.0.1:43219; do
  grep -Fxq "$option" "$test_dir/ssh-args"
done
grep -Fxq -- '-N' "$test_dir/ssh-args"
flock -u 8
exec 8>&-
export VM_TEST_ACTIVE=0 VM_TEST_LOAD=not-found
if bash "$vm" start --yubikey 255:255 >/dev/null 2>&1; then
  echo 'started with missing/inaccessible hardware' >&2; exit 1
fi
[[ ! -e $test_dir/cache/louiselm-launcher-vm/run.qcow2 ]] || { echo 'hardware refusal created an image' >&2; exit 1; }
if bash "$vm" forward 43219 >/dev/null 2>&1; then
  echo 'forward accepted stopped VM' >&2; exit 1
fi
bash "$vm" stop
bash "$vm" stop

# louiselm-bzfc4: enumeration alone succeeded in the actual recovery guest,
# although configuration failed and no FIDO HID transport existed.
export VM_TEST_FIDO_ROOT="$test_dir/fido" VM_TEST_FIDO_PROPERTIES=ID_FIDO_TOKEN=1
export VM_TEST_FIDO_UDEV_STATUS=0
mkdir -p "$test_dir/fido/usb/"{1-1,2-1}/fido \
  "$test_dir/fido/hidraw/hidraw0" "$test_dir/fido/nodes"
printf '1050\n' >"$test_dir/fido/usb/1-1/idVendor"
printf '0407\n' >"$test_dir/fido/usb/1-1/idProduct"
printf '\n' >"$test_dir/fido/usb/1-1/bConfigurationValue"
cat >"$test_dir/bin/udevadm" <<'MOCK'
#!/usr/bin/env bash
[[ $* == "info --query=property --name=$VM_TEST_FIDO_ROOT/nodes/hidraw0" ]] || exit 90
[[ $VM_TEST_FIDO_UDEV_STATUS == 0 ]] || { echo 'udev inspection failed' >&2; exit 1; }
printf '%s\n' "$VM_TEST_FIDO_PROPERTIES"
MOCK
chmod +x "$test_dir/bin/udevadm"
check_fido() {
  setsid --wait sh "$fido_probe" "$test_dir/fido/usb" "$test_dir/fido/hidraw" "$test_dir/fido/nodes"
}
refuse_fido() {
  if message=$(check_fido 2>&1); then
    echo "accepted $1" >&2; exit 1
  fi
  grep -Fq 'selected YubiKey has no configured accessible FIDO HID transport' <<<"$message" || {
    echo "wrong FIDO refusal for $1: $message" >&2; exit 1
  }
}
refuse_fido 'unconfigured VID/PID-only USB device'
printf '1\n' >"$test_dir/fido/usb/1-1/bConfigurationValue"
refuse_fido 'configured USB device without an associated HID'
ln -s "$test_dir/fido/usb/1-1/fido" "$test_dir/fido/hidraw/hidraw0/device"
ln -s /dev/null "$test_dir/fido/nodes/hidraw0"
check_fido
printf '\n' >"$test_dir/fido/usb/1-1/bConfigurationValue"
refuse_fido 'unconfigured USB device with lingering HID metadata'
printf '0\n' >"$test_dir/fido/usb/1-1/bConfigurationValue"
refuse_fido 'configuration zero with lingering HID metadata'
printf '1\n' >"$test_dir/fido/usb/1-1/bConfigurationValue"
export VM_TEST_FIDO_PROPERTIES=ID_INPUT_KEYBOARD=1
refuse_fido 'OTP-only HID'
export VM_TEST_FIDO_PROPERTIES=ID_FIDO_TOKEN=1
rm -- "$test_dir/fido/hidraw/hidraw0/device"
ln -s "$test_dir/fido/usb/2-1/fido" "$test_dir/fido/hidraw/hidraw0/device"
refuse_fido 'FIDO HID belonging to another USB device'
rm -- "$test_dir/fido/hidraw/hidraw0/device"
ln -s "$test_dir/fido/usb/1-1/fido" "$test_dir/fido/hidraw/hidraw0/device"
rm -- "$test_dir/fido/nodes/hidraw0"
touch "$test_dir/fido/nodes/hidraw0"
refuse_fido 'regular file in place of a HID character device'
rm -- "$test_dir/fido/nodes/hidraw0"
ln -s /dev/tty "$test_dir/fido/nodes/hidraw0"
# setsid leaves no controlling terminal: the character node exists, but its
# read/write open fails. No test reads from or writes to a real terminal.
refuse_fido 'FIDO character node that cannot be opened'
rm -- "$test_dir/fido/nodes/hidraw0"
ln -s /dev/null "$test_dir/fido/nodes/hidraw0"
export VM_TEST_FIDO_UDEV_STATUS=1
refuse_fido 'failed HID metadata inspection'
export VM_TEST_FIDO_UDEV_STATUS=0
check_fido
python3 "$script_dir/test-launcher-vm-slots.py"
python3 "$script_dir/test-launcher-guest-updates.py"
echo 'launcher-vm safety contract: passed'
