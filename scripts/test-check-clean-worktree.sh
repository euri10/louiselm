#!/usr/bin/env bash
set -euo pipefail

check=$(cd "$(dirname "$0")" && pwd)/check-clean-worktree
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
unset "${!GIT_@}"
export HOME="$scratch" XDG_CONFIG_HOME="$scratch" GIT_CONFIG_NOSYSTEM=1 LC_ALL=C
repo="$scratch/Run checkout"
git init -q -b main "$repo"
echo original >"$repo/tracked"
git -C "$repo" add tracked
git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.org commit -qm initial

refuses() {
    if "$check" "$repo" >"$scratch/out" 2>"$scratch/err"; then
        cat "$scratch/err" >&2
        echo "FAIL: preflight accepted $1" >&2
        exit 1
    fi
    if grep -q PASS "$scratch/out" "$scratch/err" || ! grep -Fq "$2" "$scratch/err"; then
        cat "$scratch/out" "$scratch/err" >&2
        echo "FAIL: expected refusal for $1 with '$2'" >&2
        exit 1
    fi
}

index="$repo/.git/index"
cp "$index" "$scratch/index"
chmod 000 "$index"
if [[ -r $index ]]; then
    # Root can still read mode 000. Force a real index read failure instead.
    echo truncated >"$index"
fi
refuses "unreadable index" "git status failed"
grep -Fq 'index permissions' "$scratch/err"
mv "$scratch/index" "$index"

# A regular status would refresh the cached stat data and replace the index.
touch -t 200001010000 "$repo/tracked"
before=$(stat -c '%i %u %g %a %y' "$index")
"$check" "$repo"
[[ $(stat -c '%i %u %g %a %y' "$index") == "$before" ]] || {
    echo "FAIL: clean preflight changed index metadata" >&2
    exit 1
}

git -C "$repo" config status.showUntrackedFiles no
touch "$repo/untracked"
refuses untracked "local changes"
rm "$repo/untracked"
echo changed >"$repo/tracked"
refuses unstaged "local changes"
git -C "$repo" add tracked
refuses staged "local changes"
echo "Clean worktree preflight tests passed"
