"""Read GitHub CI evidence for one release revision and attempt at a time."""

import base64
import hashlib
import json
from pathlib import Path
import re
import sys
from urllib.parse import urlencode


CHECKS = json.loads(Path(__file__).with_name("release-checks.json").read_text())
# Exact release-checks.json before the Android split (Plugin 0.4.0 PR #28).
PRE_SPLIT_SHA256 = "1d49ac566564b8254f394285c2e272e96dfb6458e4a87a10b0d7a10a7ac17313"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def required_checks(component, checks):
    required = {name for name, owners in checks.items() if component in owners}
    require(required, "unknown release component")
    return required


def index_jobs(jobs, checks=CHECKS):
    indexed = {}
    for job in jobs:
        name = job["name"]
        require(name in checks, "unclassified CI check")
        require(name not in indexed, f"duplicate CI check: {name}")
        indexed[name] = job
    return indexed


def check_jobs(component, jobs, checks=CHECKS):
    required = required_checks(component, checks)
    require(required <= jobs.keys(), f"missing required checks: {sorted(required - jobs.keys())}")
    for name in sorted(required):
        job = jobs[name]
        require(job["status"] == "completed" and job["conclusion"] == "success",
                f"{component} required check did not pass: {name}")


def interrupted_checks(component, jobs, checks):
    """Return cancelled requirements, or None if fresh operator action is needed."""
    interrupted = set()
    for name in required_checks(component, checks):
        job = jobs.get(name)
        if not job or job["status"] != "completed" or job["conclusion"] not in ("success", "cancelled"):
            return None
        if job["conclusion"] == "cancelled":
            interrupted.add(name)
    return interrupted


def same_repository(run, repository):
    return all((run.get(key) or {}).get("full_name") == repository
               for key in ("repository", "head_repository"))


def same_source(run, repository, workflow_id, event, branch):
    return (run["workflow_id"] == workflow_id and run["event"] == event
            and run["head_branch"] == branch and same_repository(run, repository))


def unique_run(get, repository, sha, event):
    listing = get(f"actions/workflows/ci.yml/runs?head_sha={sha}&event={event}&per_page=100")
    runs = listing["workflow_runs"]
    require(listing["total_count"] == len(runs), f"incomplete {event} CI listing")
    local = [run for run in runs if same_repository(run, repository)]
    require(len(local) == 1, f"missing or ambiguous {event} CI")
    return local[0]


def require_supersession(get, run, jobs, pr_number):
    # Only ordinary first attempts share this concurrency group. A generic
    # cancellation, a later tip, or timing alone says nothing about the cause.
    ref = f"refs/pull/{pr_number}/merge" if pr_number else "refs/heads/main"
    message = f"Canceling since a higher priority waiting request for CI-{ref} exists"
    cause = None
    for job in jobs.values():
        if job["conclusion"] != "cancelled":
            continue
        annotations = get(f"check-runs/{job['id']}/annotations?per_page=100")
        require(len(annotations) < 100, "incomplete supersession annotations")
        for note in annotations:
            if (note["message"] == message and note["path"] == ".github"
                    and note["annotation_level"] == "failure" and note["start_line"] == note["end_line"] == 1
                    and note["title"] == note["raw_details"] == ""):
                cause = job["id"]
            elif "cancel" in note["message"].lower() and note["message"] != "The operation was canceled.":
                raise ValueError("conflicting cancellation cause, cannot prove supersession")
    require(cause, "missing CI supersession annotation")
    query = urlencode(dict(event=run["event"], branch=run["head_branch"], per_page=100,
                           created=f"{run['created_at']}..{run['updated_at']}"))
    listing = get("actions/workflows/ci.yml/runs?" + query)
    require(len(listing["workflow_runs"]) == listing["total_count"], "incomplete supersession listing")
    for newer in listing["workflow_runs"]:
        if (same_source(newer, run["repository"]["full_name"], run["workflow_id"],
                        run["event"], run["head_branch"])
                and newer["run_number"] > run["run_number"] and newer["id"] != run["id"]
                and re.fullmatch(r"[0-9a-f]{40}", newer["head_sha"]) and newer["head_sha"] != run["head_sha"]
                and run["created_at"] <= newer["created_at"] <= run["updated_at"]
                and (not pr_number or [p["number"] for p in newer["pull_requests"]] == [pr_number])):
            print(f"CI {run['id']}/1 {run['head_sha']} superseded on {ref}: "
                  f"annotation {cause}, newer CI {newer['id']} {newer['head_sha']}", file=sys.stderr)
            return
    raise ValueError("no newer same-ref CI to confirm supersession")


def read_attempt(get, repository, workflow_id, run, sha, event, branch, pr_number=None):
    run_id = run["id"]
    attempt = run["run_attempt"]
    label = f"{event} CI"
    require(type(run_id) is int and run_id > 0 and type(attempt) is int and attempt > 0
            and re.fullmatch(r"[0-9a-f]{40}", sha) and run["head_sha"] == sha
            and same_source(run, repository, workflow_id, event, branch)
            and run["status"] == "completed"
            and (run["conclusion"] in ("success", "failure")
                 or (attempt == 1 and run["conclusion"] == "cancelled")),
            f"{label} requires a completed run from the exact trusted revision")
    if event == "pull_request":
        # GitHub's open PR links can disappear after merge. The approved
        # head and branch above remain mandatory even without a link.
        links = [p["number"] for p in run["pull_requests"]]
        require(pr_number and links in ([], [pr_number]), "pull_request CI link conflicts or is ambiguous")

    listing = get(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
    jobs = listing["jobs"]
    require(len(jobs) == listing["total_count"], f"{label} incomplete job listing")
    seen = set()
    for job in jobs:
        require(job["run_id"] == run_id and job["head_sha"] == sha and job.get("run_attempt") == attempt
                and type(job["id"]) is int and job["id"] > 0 and job["id"] not in seen,
                f"{label} job identity mismatch")
        seen.add(job["id"])
    checks = CHECKS
    if any(job["name"] not in CHECKS for job in jobs):
        # A retry checks out current main. Never let a PR choose its own
        # requirements, or combine partial results from two job layouts.
        source = get(f"contents/scripts/release-checks.json?ref={sha}")
        require(source["encoding"] == "base64", "unexpected check map encoding")
        raw = base64.b64decode(source["content"])
        require(hashlib.sha256(raw).hexdigest() == PRE_SPLIT_SHA256, "unclassified CI check")
        checks = json.loads(raw)
    indexed = index_jobs(jobs, checks)
    if run["conclusion"] == "cancelled":
        require_supersession(get, run, indexed, pr_number)
    if run["conclusion"] == "failure":
        require(any(job["status"] == "completed" and job["conclusion"] in ("failure", "timed_out")
                    for job in jobs), f"{label} failure was not explained by an unrelated job")
    return indexed, checks


def require_current(get, repository, evidence):
    run_id, attempt, conclusion, sha, event = evidence
    listed = unique_run(get, repository, sha, event)
    current = get(f"actions/runs/{run_id}")
    for run in (listed, current):
        require(same_repository(run, repository) and run["event"] == event
                and run["id"] == run_id and run["run_attempt"] == attempt and run["head_sha"] == sha
                and run["status"] == "completed" and run["conclusion"] == conclusion,
                f"CI run {run_id} changed during inspection")


def evidence(run):
    return run["id"], run["run_attempt"], run["conclusion"], run["head_sha"], run["event"]


def check_run(get, repository, workflow_id, component, run, sha, event, branch, pr_number=None):
    jobs, checks = read_attempt(get, repository, workflow_id, run, sha, event, branch, pr_number)
    check_jobs(component, jobs, checks)
    actor = run.get("triggering_actor") or {}
    if run["run_attempt"] > 1 and actor.get("type") != "User":
        # The only automatic exception is the first full retry of a superseded
        # push. Prior results can veto this attempt, never fill in its gaps.
        require(event == "push" and run["run_attempt"] == 2 and actor.get("type") == "Bot"
                and actor.get("login") == "github-actions[bot]",
                "expected an explicit operator retry")
        original = get(f"actions/runs/{run['id']}/attempts/1")
        require(original["id"] == run["id"] and original["run_attempt"] == 1
                and original["conclusion"] == "cancelled", "expected an explicit operator retry")
        previous, previous_checks = read_attempt(get, repository, workflow_id, original, sha, event, branch)
        require(interrupted_checks(component, previous, previous_checks) is not None,
                f"{component} needs an explicit operator retry after failed or incomplete CI")
    return evidence(run)


def push_run(get, run_id):
    run = get(f"actions/runs/{run_id}")
    require(run["id"] == run_id, "wrong main push run")
    return run


def checked_push(get, repository, run_id, component, trigger=None):
    workflow_id = get("actions/workflows/ci.yml")["id"]
    run = push_run(get, run_id)
    sha = run["head_sha"]
    require(trigger is None or trigger == (sha, str(run["run_attempt"])),
            "push CI no longer matches the triggering attempt")
    push = check_run(get, repository, workflow_id, component, run, sha, "push", "main")
    require_current(get, repository, push)
    return sha, workflow_id, push
