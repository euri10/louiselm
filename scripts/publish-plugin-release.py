#!/usr/bin/env python3
"""Publish a component draft only after exact main and release PR checks."""

import argparse
import base64
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tomllib

from android_release import assets, certificate, take_key, version_code
from release_ci import (check_run, checked_push, evidence, interrupted_checks, push_run, read_attempt,
                        require, require_current, unique_run)

COMPONENTS = ("plugin", "capture", "android")


def approved_pr(get, repository, component, sha, linked):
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
    return pr


def checked_release_pr(get, repository, workflow_id, component, sha, linked):
    pr = approved_pr(get, repository, component, sha, linked)
    if not pr:
        return None
    head = pr["head"]["sha"]
    require(re.fullmatch(r"[0-9a-f]{40}", head), "invalid release PR head")
    run = unique_run(get, repository, head, "pull_request")
    return check_run(get, repository, workflow_id, component, run, head, "pull_request", pr["head"]["ref"], pr["number"])


def pages(get, path):
    page = 1
    while True:
        items = get(path + (f"&page={page}" if page > 1 else ""))
        yield from items
        if len(items) < 100:
            break
        page += 1


def cancelled_plan(get, repository, run_id, sha):
    run = push_run(get, run_id)
    require(run["head_sha"] == sha and run["conclusion"] == "cancelled" and run["run_attempt"] == 1,
            "automatic recovery requires the first cancelled push at the triggering SHA")
    workflow_id = get("actions/workflows/ci.yml")["id"]
    jobs, checks = read_attempt(get, repository, workflow_id, run, sha, "push", "main")
    linked = list(pages(get, f"commits/{sha}/pulls?per_page=100"))
    plan = "skip"
    for component in COMPONENTS:
        if not approved_pr(get, repository, component, sha, linked):
            continue
        if interrupted_checks(component, jobs, checks):
            plan = "retry"
            break
        plan = "evaluate"
    # The release workflow serializes requests. Check the unique push and
    # attempt again after PR lookup, immediately before returning to the caller.
    require_current(get, repository, evidence(run))
    if plan == "skip":
        print(f"Skipped superseded push {sha}: no release merge", file=sys.stderr)
    return plan


def summary_file(sha, path):
    # The workflow checks out full main history, which may have advanced on retry.
    mode = subprocess.check_output(["git", "ls-tree", "--full-tree", "--format=%(objectmode)", sha, "--", path])
    if not mode:
        return None
    require(mode.strip() in (b"100644", b"100755"), f"{path} must be a regular file")
    return subprocess.check_output(["git", "cat-file", "blob", f"{sha}:{path}"])


def publication_request(sha, tag, notes):
    data = {"draft": False, "make_latest": "false"}
    path = f".github/release-summaries/{tag}.md"
    content = summary_file(sha, path)
    if content is None:
        return data
    try:
        summary = content.decode("utf-8-sig").rstrip()
    except UnicodeDecodeError:
        raise ValueError(f"{path} must be UTF-8") from None
    require(summary, f"{path} is empty")
    prefix = summary + "\n\n"
    body = notes if notes.startswith(prefix) else prefix + notes
    require(len(body) <= 125_000, f"{path} and generated notes exceed GitHub's limit of 125000 characters")
    return dict(data, body=body)


def publish(api, repository, run_id, component="plugin", prepare_assets=None, trigger=None):
    require(component in COMPONENTS, "unsupported component")
    prefix = f"repos/{repository}/"

    def get(path):
        return api(prefix + path)

    sha, workflow_id, push = checked_push(get, repository, run_id, component, trigger)

    # Recovery runs before draft creation. Refuse an ineligible release merge
    # here even if Release Please has not prepared its draft yet.
    linked = pages(get, f"commits/{sha}/pulls?per_page=100")
    pr_evidence = checked_release_pr(get, repository, workflow_id, component, sha, linked)
    if pr_evidence:
        require_current(get, repository, pr_evidence)

    def source(path):
        content = get(f"contents/{path}?ref={sha}")
        require(content["encoding"] == "base64", "unexpected source encoding")
        return base64.b64decode(content["content"]).decode()

    published = []
    for release in pages(get, "releases?per_page=100"):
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
        elif component == "android":
            require(source("android/VERSION").strip() == version
                    and json.loads(source(".release-please-manifest.json"))["android"] == version,
                    "Android tag, android/VERSION and manifest must agree")
            certificate()
            changelog = "android/CHANGELOG.md"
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
        if release["draft"]:
            request = publication_request(sha, tag, release["body"])
        else:
            require(release["immutable"] and refs, "published release must already be immutable and tagged")
        record = dict(component=component, version=version, tag=tag, sha=sha, release_id=release["id"])
        if component == "android" and release["draft"]:
            # Phones refuse an older version code. Compare with every published app.
            code = version_code(version)
            require(all(version_code(other["tag_name"].removeprefix("android-v")) < code
                        for other in pages(get, "releases?per_page=100")
                        if other["tag_name"].startswith("android-v") and not other["draft"]),
                    "Android version must be higher than every published version")
            if prepare_assets is None:
                # This job has no signing key. Report the draft for the approved signing job.
                published.append(dict(record, pending=True))
                continue
        if component == "capture" or (component == "android" and release["draft"]):
            prepare_assets(repository, release, sha, version)
        # Recheck both attempts after potentially lengthy native preparation.
        require_current(get, repository, push)
        require_current(get, repository, pr_evidence)
        if release["draft"]:
            result = api(prefix + f"releases/{release['id']}", request)
            require(not result["draft"] and result["immutable"] and result["id"] == release["id"]
                    and result["tag_name"] == tag and result["target_commitish"] == sha,
                    "GitHub did not confirm immutable publication; inspect before retrying")
        published.append(record)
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
    parser.add_argument("--component", choices=COMPONENTS, default="plugin")
    parser.add_argument("--unsigned-apk", type=Path, help="sign and publish this checked Android build")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--metadata-file", type=Path)
    mode.add_argument("--check-push", action="store_true", help="print the eligible main SHA without publishing")
    mode.add_argument("--cancelled-plan", metavar="TRIGGER_SHA", help="classify a cancelled main push")
    args = parser.parse_args()
    key = take_key()
    require(not args.unsigned_apk or args.component == "android", "--unsigned-apk needs --component android")
    require(args.repository == "euri10/louiselm", "only the release authority may publish")
    trigger = None
    if os.environ.get("GITHUB_EVENT_NAME") == "workflow_run":
        trigger = (os.environ.get("TRIGGER_SHA"), os.environ.get("TRIGGER_ATTEMPT"))
    if args.check_push or args.cancelled_plan:
        def get(path):
            return github_api(f"repos/{args.repository}/{path}")
        if args.cancelled_plan:
            require(trigger == (args.cancelled_plan, "1"), "expected the first triggering attempt")
            print(cancelled_plan(get, args.repository, args.run_id, args.cancelled_plan))
            return
        sha, _, _ = checked_push(get, args.repository, args.run_id, args.component, trigger)
        print(sha)
        return
    if args.component == "capture":
        from capture_release import prepare_assets
    elif args.unsigned_apk:
        prepare_assets = assets(args.unsigned_apk, key)
    else:
        prepare_assets = None
    metadata = json.dumps(publish(github_api, args.repository, args.run_id, args.component, prepare_assets, trigger))
    if args.metadata_file:
        args.metadata_file.write_text(metadata + "\n")
    print(metadata)


if __name__ == "__main__":
    main()
