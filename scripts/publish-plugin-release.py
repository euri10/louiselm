#!/usr/bin/env python3
"""Publish a component draft only after exact main and release PR checks."""

import argparse
import base64
import json
import os
from pathlib import Path
import re
import subprocess
import tomllib


def require(condition, message):
    if not condition:
        raise ValueError(message)


CHECKS = json.loads(Path(__file__).with_name("release-checks.json").read_text())


def check_jobs(component, jobs):
    required = {name for name, owners in CHECKS.items() if component in owners}
    require(required, "unknown release component")
    seen = set()
    for job in jobs:
        name = job["name"]
        require(name in CHECKS, "unclassified CI check")
        require(name not in seen, f"duplicate CI check: {name}")
        seen.add(name)
        if name in required:
            require(job["status"] == "completed" and job["conclusion"] == "success",
                    f"{component} required check did not pass: {name}")
    require(required <= seen, f"missing required checks: {sorted(required - seen)}")


def check_run(get, repository, workflow_id, component, run, sha, event, branch):
    run_id = run["id"]
    attempt = run["run_attempt"]
    label = f"{component} {event} CI"
    require(type(run_id) is int and run_id > 0 and type(attempt) is int and attempt > 0
            and re.fullmatch(r"[0-9a-f]{40}", sha) and run["head_sha"] == sha
            and run["workflow_id"] == workflow_id and run["event"] == event
            and run["head_branch"] == branch and run["status"] == "completed"
            and run["conclusion"] in ("success", "failure")
            and run["repository"]["full_name"] == repository
            and run["head_repository"]["full_name"] == repository,
            f"{label} requires a completed run from the exact trusted revision")

    # The entire classified workflow fits on one page. Never pool attempts.
    listing = get(f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")
    jobs = listing["jobs"]
    require(len(jobs) == listing["total_count"], f"{label} incomplete job listing")
    for job in jobs:
        require(job["run_id"] == run_id and job["head_sha"] == sha
                and job.get("run_attempt", attempt) == attempt, f"{label} job identity mismatch")
    check_jobs(component, jobs)
    if run["conclusion"] == "failure":
        require(any(job["status"] == "completed" and job["conclusion"] in ("failure", "timed_out")
                    for job in jobs), f"{label} failure was not explained by an unrelated job")
    return run_id, attempt, run["conclusion"]


def require_current(get, evidence):
    run_id, attempt, conclusion = evidence
    current = get(f"actions/runs/{run_id}")
    require(current["id"] == run_id and current["run_attempt"] == attempt
            and current["status"] == "completed" and current["conclusion"] == conclusion,
            f"CI run {run_id} changed during inspection")


def checked_push(get, repository, run_id, component):
    workflow_id = get("actions/workflows/ci.yml")["id"]
    run = get(f"actions/runs/{run_id}")
    require(run["id"] == run_id, "wrong main push run")
    sha = run["head_sha"]
    evidence = check_run(get, repository, workflow_id, component, run, sha, "push", "main")
    require_current(get, evidence)
    return sha, workflow_id, evidence


def checked_release_pr(get, repository, workflow_id, component, sha, linked):
    branch = "release-please--branches--main--components--" + component
    selected = []
    for link in linked:
        pr = get(f"pulls/{link['number']}")
        if pr["head"]["ref"] == branch and pr["merge_commit_sha"] == sha:
            selected.append(pr)
    if not selected:
        return None
    require(len(selected) == 1, "ambiguous component release PR")
    pr = selected[0]
    require(pr["merged"] and pr["merged_by"]["type"] == "User"
            and pr["base"]["ref"] == "main" and pr["base"]["repo"]["full_name"] == repository
            and pr["head"]["repo"]["full_name"] == repository
            and any(label["name"] in ("autorelease: pending", "autorelease: tagged") for label in pr["labels"]),
            "expected a maintainer-merged component release PR")
    head = pr["head"]["sha"]
    require(re.fullmatch(r"[0-9a-f]{40}", head), "invalid release PR head")
    listing = get(f"actions/workflows/ci.yml/runs?head_sha={head}&event=pull_request&per_page=100")
    runs = listing["workflow_runs"]
    require(listing["total_count"] == len(runs) == 1, "missing or ambiguous pull_request CI")
    require(not runs[0]["pull_requests"] or any(link["number"] == pr["number"] for link in runs[0]["pull_requests"]),
            "pull_request CI belongs to a different PR")
    return check_run(get, repository, workflow_id, component, runs[0], head, "pull_request", pr["head"]["ref"])


def publish(api, repository, run_id, component="plugin", prepare_assets=None):
    require(component in ("plugin", "capture"), "unsupported component")
    prefix = f"repos/{repository}/"

    def get(path):
        return api(prefix + path)

    def pages(path):
        page = 1
        while True:
            items = get(path + (f"&page={page}" if page > 1 else ""))
            yield from items
            if len(items) < 100:
                break
            page += 1

    sha, workflow_id, push = checked_push(get, repository, run_id, component)

    # Recovery runs before draft creation. Refuse an ineligible release merge
    # here even if Release Please has not prepared its draft yet.
    linked = pages(f"commits/{sha}/pulls?per_page=100")
    pr_evidence = checked_release_pr(get, repository, workflow_id, component, sha, linked)
    if pr_evidence:
        require_current(get, pr_evidence)

    def source(path):
        content = get(f"contents/{path}?ref={sha}")
        require(content["encoding"] == "base64", "unexpected source encoding")
        return base64.b64decode(content["content"]).decode()

    published = []
    for release in pages("releases?per_page=100"):
        tag = release["tag_name"]
        if not tag.startswith(component + "-v") or release["target_commitish"] != sha:
            continue
        require(re.fullmatch(component + r"-v0\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", tag), "component release must remain 0.x.y")
        version = tag.removeprefix(component + "-v")
        require(version != "0.0.0", "0.0.0 is an unreleased checkout")
        require(get("immutable-releases")["enabled"], "enable GitHub immutable releases before publication")
        if component == "plugin":
            require(source("VERSION").strip() == version
                and json.loads(source(".release-please-manifest.json"))["."] == version
                and source("lua/louiselm/version.lua") == (
                    "-- Generated by scripts/generate-plugin-version; do not edit.\n"
                    f'return {{ version = "{version}" }} -- x-release-please-version\n'),
                    "tag, manifest, VERSION and consumed Lua version must agree")
            require(not release["assets"], "plugin release must have notes and only GitHub's complete source archives")
            changelog = "CHANGELOG.md"
        else:
            package = tomllib.loads(source("capture-service/Cargo.toml"))["package"]
            locked = [item for item in tomllib.loads(source("capture-service/Cargo.lock"))["package"] if item["name"] == "louiselm-capture"]
            require(package["name"] == "louiselm-capture" and package["version"] == version
                    and len(locked) == 1 and locked[0]["version"] == version
                    and json.loads(source(".release-please-manifest.json"))["capture-service"] == version,
                    "capture tag, Cargo metadata and manifest must agree")
            changelog = "capture-service/CHANGELOG.md"
            require(prepare_assets is not None, "capture publication requires checked assets")
        require(re.search(r"^## .*\b" + re.escape(version) + r"\b", source(changelog), re.M), "release changelog is missing")
        require(release["body"], "release notes are missing")

        refs = [ref for ref in get(f"git/matching-refs/tags/{tag}") if ref["ref"] == f"refs/tags/{tag}"]
        for ref in refs:
            obj = ref["object"]
            while obj["type"] == "tag":
                obj = get(f"git/tags/{obj['sha']}")["object"]
            require(obj["type"] == "commit" and obj["sha"] == sha, "existing release tag points to a different commit; never move it")
        require(pr_evidence, "draft must come from one maintainer-merged component release PR")
        if not release["draft"]:
            require(release["immutable"] and refs, "published release must already be immutable and tagged")
        if component == "capture":
            prepare_assets(repository, release, sha, version)
        # Recheck both attempts after potentially lengthy native preparation.
        require_current(get, push)
        require_current(get, pr_evidence)
        if release["draft"]:
            result = api(prefix + f"releases/{release['id']}", {"draft": False, "make_latest": "false"})
            require(not result["draft"] and result["immutable"] and result["id"] == release["id"]
                    and result["tag_name"] == tag and result["target_commitish"] == sha,
                    "GitHub did not confirm immutable publication; inspect before retrying")
        published.append(dict(component=component, version=version, tag=tag, sha=sha, release_id=release["id"]))
    return published


def github_api(path, data=None):
    method = "PATCH" if data is not None else "GET"
    command = ["gh", "api", path, "--method", method]
    env = os.environ.copy()
    settings_token = env.pop("GH_IMMUTABILITY_TOKEN", None)
    settings_read = path == "repos/euri10/louiselm/immutable-releases" and data is None
    if settings_read:
        require(settings_token, "GH_IMMUTABILITY_TOKEN requires an App token with Administration read")
        env["GH_TOKEN"] = settings_token
    if data is not None:
        command += ["--input", "-"]
    try:
        result = subprocess.run(command, input=json.dumps(data) if data is not None else None,
                                text=True, capture_output=True, check=True, env=env)
    except subprocess.CalledProcessError as error:
        hint = "check the installed App has Administration read" if settings_read else "check token permissions and GitHub availability"
        # Do not print API response bodies or credential-bearing environments.
        raise RuntimeError(f"GitHub API {method} {path} failed (exit {error.returncode}); {hint}") from None
    return json.loads(result.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--run-id", required=True, type=int)
    parser.add_argument("--component", choices=("plugin", "capture"), default="plugin")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--metadata-file", type=Path)
    mode.add_argument("--check-push", action="store_true", help="print the eligible main SHA without publishing")
    args = parser.parse_args()
    require(args.repository == "euri10/louiselm", "only the release authority may publish")
    if args.check_push:
        def get(path):
            return github_api(f"repos/{args.repository}/{path}")
        sha, _, _ = checked_push(get, args.repository, args.run_id, args.component)
        print(sha)
        return
    if args.component == "capture":
        from capture_release import prepare_assets
    else:
        prepare_assets = None
    metadata = json.dumps(publish(github_api, args.repository, args.run_id, args.component, prepare_assets))
    if args.metadata_file:
        args.metadata_file.write_text(metadata + "\n")
    print(metadata)


if __name__ == "__main__":
    main()
