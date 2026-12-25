"""Select push VM work. This comparison never provides release evidence."""

import json
import os
import re
import subprocess
import sys


JOB = "Sender guard VM on main"


def exercised(path):
    # The guest receives the entire tree. Exempt only passive snapshot content.
    # LuaLS and StyLua traverse the tree, and Capture embeds an Android fixture.
    if path.endswith((".lua", ".luau", "/AGENTS.md", "/stylua.toml", "/.luarc.json")):
        return True
    if path.startswith("docs/") and path.endswith(".md"):
        return path.startswith("docs/agent-") or path == "docs/recovery-ceremony.md"
    if path.startswith("android/"):
        return path.startswith("android/app/src/test/resources/")
    return not path.startswith(("usage-cli/", "blog/"))


def last_pass(get, repository):
    # A green workflow with a skipped VM cannot advance the comparison base.
    runs = get("actions/workflows/sender.yml/runs?branch=main&per_page=20")["workflow_runs"]
    for run in runs:
        if (run["status"] != "completed" or run["conclusion"] == "cancelled"
                or run["head_branch"] != "main" or run["event"] not in ("push", "schedule", "workflow_dispatch")
                or run["head_repository"]["full_name"] != repository):
            continue
        if run["conclusion"] != "success":
            return None
        sha, run_id, attempt = run["head_sha"], run["id"], run["run_attempt"]
        if not (re.fullmatch("[0-9a-f]{40}", sha) and type(run_id) is int and run_id > 0
                and type(attempt) is int and attempt > 0):
            return None
        listing = get(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
        jobs = listing["jobs"]
        matches = [job for job in jobs if job["name"] == JOB]
        if len(jobs) != listing["total_count"] or len(matches) != 1:
            return None
        job = matches[0]
        if (job["run_id"] != run_id or job["run_attempt"] != attempt
                or job["head_sha"] != sha or job["status"] != "completed"):
            return None
        if job["conclusion"] == "success":
            return sha
        if job["conclusion"] != "skipped":
            return None
    return None


def needed(get, repository, root="."):
    try:
        base = last_pass(get, repository)
        if not base:
            print("No recent Sender pass on main", file=sys.stderr)
            return True
        subprocess.run(["git", "merge-base", "--is-ancestor", base, "HEAD"], cwd=root, check=True)
        changed = subprocess.check_output(
            ["git", "diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--"], cwd=root)
        print(f"Comparing against Sender pass at {base}", file=sys.stderr)
        return any(exercised(os.fsdecode(path)) for path in changed.split(b"\0") if path)
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError) as error:
        print(f"Sender comparison unavailable ({type(error).__name__}), running VM", file=sys.stderr)
        return True


if __name__ == "__main__":
    repository = os.environ["GITHUB_REPOSITORY"]

    def github(path):
        return json.loads(subprocess.check_output(["gh", "api", f"repos/{repository}/{path}"], timeout=10))

    print("run=true" if needed(github, repository) else "run=false")
