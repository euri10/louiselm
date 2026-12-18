#!/usr/bin/env bash
set -euo pipefail
umask 077
native=$(realpath "$1")
archive=$(realpath "$2")
actor=${3:?}
# Use only the private captured export, inside scripts/with-scratch.
: "${LOUISELM_SCRATCH:?run with scripts/with-scratch}"
expected=292f10633ca33f77770326c89936ef8b7576d0e5d4a7bac85ef4301695734c94
printf '%s  %s\n' "$expected" "$archive" | sha256sum -c --quiet -
work=$(mktemp -d "$LOUISELM_SCRATCH/import.XXXXXXXX")
cd "$work"
mkdir canon exported exported/.beads
tar xf "$archive" -C canon
sha256sum "$native" "$archive" | cut -d' ' -f1
date -u
uptime
cd canon
env -i BEADS_DIR="$PWD/.beads" TMPDIR="$work" \
  "$native" sync --import-only --actor "$actor" --json >/dev/null
timeout -k 1s 10s env -i TMPDIR="$work/exported" BEADS_JSONL="$work/exported/.beads/issues.jsonl" \
  "$native" sync --flush-only --allow-external-jsonl --no-auto-import --no-auto-flush \
  --db "$PWD/.beads/beads.db" --actor "$actor" --json >/dev/null
cp .beads/policy.yaml "$work/exported/.beads"
printf '%s' '{"database":"beads.db","jsonl_export":"issues.jsonl"}' > "$work/exported/.beads/metadata.json"
cd "$work/exported/.beads"
sha256sum issues.jsonl issues.history.jsonl policy.yaml
cd "$work"
export TIMEFORMAT='elapsed=%3R user=%3U system=%3S'
for sample in warmup 1 2 3; do
  cp -r exported "$sample"
  cd "$work/$sample/.beads"
  printf '%s ' "$sample"
  time env -i TMPDIR="$work/$sample" BEADS_DIR="$PWD" \
    "$native" sync --import-only --json --actor "$actor" >/dev/null
  test -s beads.db
  cmp "$work/exported/.beads/issues.history.jsonl" issues.history.jsonl
  cmp "$work/exported/.beads/issues.jsonl" issues.jsonl
  cd "$work"
done
for copy in canon 3; do
  cd "$work/$copy"
  env -i BEADS_DIR="$PWD/.beads" "$native" show louiselm-z2jip louiselm-yyljc louiselm-ysi38 --json |
    jq -Sc 'map({id,title,description,notes,design,status,assignee,acceptance_criteria,labels,updated_at})|sort_by(.id)' |
    sha256sum | grep '^26926eb883ae2c96e031f2981aecde4e1aa1094245bf52ba096efcd982ab4ee0 '
  # Count only the disposable copies, as in the native history test.
  sqlite3 -readonly .beads/beads.db 'select count(*) from events' > "$work/$copy.count"
done
cmp "$work/canon.count" "$work/3.count"
test "$(cat "$work/3.count")" -eq 18874
echo "verified native views and $(cat "$work/3.count") events"
date -u
