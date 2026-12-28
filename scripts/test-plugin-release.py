#!/usr/bin/env python3
"""Publication API fixtures: no credentials or network required."""

import base64
import copy
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True

import release_ci as ci


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


release = load("publish-plugin-release")
policy = load("check-release-commits")
SHA = "a" * 40
HEAD = "b" * 40
TAG = "plugin-v0.1.0"


def setUpModule():
    # These API fixtures use synthetic commits. The GitLab fixture reads a real Git tree.
    unittest.enterModuleContext(patch.object(release, "summary_file", return_value=None))


class ComponentChecks(unittest.TestCase):
    def test_only_affected_components_require_each_check(self):
        for name, affected in [
            ("cargo (usage-cli)", []),
            ("cargo (capture-service)", ["capture"]),
            ("Android unit tests", ["android"]),
            ("Android lint and build", ["android"]),
            ("Android Gradle isolation", ["android"]),
            ("mini.test (nvim stable)", ["plugin"]),
            ("mini.test (nvim nightly)", []),
            ("Android, Capture and Neovim phone control (questions)", ["plugin", "capture", "android"]),
            ("Android, Capture and Neovim phone control (sending and queue)", ["plugin", "capture", "android"]),
            ("Android, Capture and Neovim phone control (reading and voice)", ["plugin", "capture", "android"]),
            ("Android, Capture and Neovim phone control (plans and requests)", ["plugin", "capture", "android"]),
            ("Android, Capture and Neovim phone control (reconciliation and settings)", ["plugin", "capture", "android"]),
            ("Plugin release contract", ["plugin", "capture", "android"]),
        ]:
            for component in ("plugin", "capture", "android"):
                with self.subTest(name=name, component=component):
                    self.assertIn(name, ci.CHECKS)
                    for outcome in ("failure", "skipped", "missing"):
                        jobs = ci.index_jobs(
                            dict(name=job, status="completed", conclusion=outcome if job == name else "success")
                            for job in ci.CHECKS if job != name or outcome != "missing"
                        )
                        if component in affected:
                            reason = "missing" if outcome == "missing" else "required check did not pass"
                            with self.assertRaisesRegex(ValueError, reason):
                                ci.check_jobs(component, jobs)
                        else:
                            ci.check_jobs(component, jobs)

    def test_reject_unknown_or_duplicate_checks(self):
        jobs = [dict(name=name, status="completed", conclusion="success") for name in ci.CHECKS]
        for extra in [jobs[0], dict(jobs[0], name="New CI gate")]:
            with self.assertRaisesRegex(ValueError, "unclassified|duplicate"):
                ci.index_jobs(jobs + [extra])


class ApiCredentials(unittest.TestCase):
    def test_administration_token_is_used_only_for_settings_read(self):
        settings = "repos/euri10/louiselm/immutable-releases"
        with patch.dict(os.environ, {"GH_TOKEN": "publication-fixture", "GH_IMMUTABILITY_TOKEN": "settings-fixture"}):
            for path, data, token in [
                (settings, None, "settings-fixture"),
                ("repos/euri10/louiselm/actions/runs/10", None, "publication-fixture"),
                ("repos/euri10/louiselm/releases/7", {"draft": False}, "publication-fixture"),
                (settings, {"enabled": False}, "publication-fixture"),
                ("repos/other/repo/immutable-releases", None, "publication-fixture"),
            ]:
                with self.subTest(path=path, data=data), patch.object(release.subprocess, "run") as run:
                    run.return_value.stdout = '{"ok":true}'
                    self.assertEqual(release.github_api(path, data), {"ok": True})
                    effective_env = run.call_args.kwargs.get("env") or os.environ
                    self.assertEqual(effective_env["GH_TOKEN"], token)
                    self.assertNotIn("GH_IMMUTABILITY_TOKEN", effective_env)
                    self.assertNotIn(token, run.call_args.args[0])
            self.assertEqual(os.environ["GH_TOKEN"], "publication-fixture")

    def test_missing_settings_token_fails_before_request(self):
        with patch.dict(os.environ, {"GH_TOKEN": "publication-fixture"}, clear=True):
            with patch.object(release.subprocess, "run") as run:
                with self.assertRaisesRegex(ValueError, "GH_IMMUTABILITY_TOKEN.*Administration.*read"):
                    release.github_api("repos/euri10/louiselm/immutable-releases")
                run.assert_not_called()

    def test_api_failure_names_boundary_without_exposing_response(self):
        with patch.dict(os.environ, {"GH_IMMUTABILITY_TOKEN": "settings-fixture"}):
            failure = subprocess.CalledProcessError(1, ["gh", "api"], stderr="private response fixture")
            with patch.object(release.subprocess, "run", side_effect=failure):
                with self.assertRaisesRegex(RuntimeError, "Administration.*read") as error:
                    release.github_api("repos/euri10/louiselm/immutable-releases")
                self.assertNotIn("private response fixture", str(error.exception))
                self.assertNotIn("settings-fixture", str(error.exception))


class Publication(unittest.TestCase):
    def setUp(self):
        self.writes = []
        self.draft = dict(id=7, tag_name=TAG, target_commitish=SHA, draft=True,
                          immutable=False, assets=[], body="## 0.1.0\n\nFeatures", html_url="https://fixture/release")
        self.run = dict(id=10, run_attempt=2, run_number=20, triggering_actor={"type": "User"},
                        created_at="2026-12-16T06:44:07Z", updated_at="2026-12-16T07:02:32Z", workflow_id=3, head_sha=SHA, head_branch="main",
                        event="push", status="completed", conclusion="success",
                        repository={"full_name": "euri10/louiselm"}, head_repository={"full_name": "euri10/louiselm"})
        self.pr = dict(number=4, merged=True, merge_commit_sha=SHA, merged_by={"type": "User"},
                       base={"ref": "main", "repo": {"full_name": "euri10/louiselm"}},
                       head={"sha": HEAD, "ref": "release-please--branches--main--components--plugin",
                             "repo": {"full_name": "euri10/louiselm"}},
                       labels=[{"name": "autorelease: tagged"}])
        self.pr_run = dict(self.run, id=11, head_sha=HEAD, event="pull_request",
                           head_branch=self.pr["head"]["ref"], pull_requests=[{"number": 4}])
        self.pr_runs = [self.pr_run]
        self.push_runs = [self.run]
        self.newer = []
        self.annotations = []
        self.original = None
        self.jobs = {
            run["id"]: [dict(id=i, name=name, run_id=run["id"], run_attempt=2, head_sha=run["head_sha"],
                             status="completed", conclusion="success") for i, name in enumerate(ci.CHECKS, 1)]
            for run in (self.run, self.pr_run)
        }
        self.immutable = True
        self.refs = []
        self.version = "0.1.0"

    def api(self, path, data=None):
        if path == "repos/euri10/louiselm": return {"private": False}
        path = path.removeprefix("repos/euri10/louiselm/")
        if data is not None:
            self.writes.append((path, data))
            assert path == "releases/7" and data["draft"] is False and data["make_latest"] == "false"
            self.draft.update(draft=False, immutable=True, body=data.get("body", self.draft["body"]))
            self.refs = [{"ref": "refs/tags/" + self.draft["tag_name"], "object": {"type": "commit", "sha": SHA}}]
            return copy.deepcopy(self.draft)
        if path == "actions/runs/10": return self.run
        if path == "actions/runs/11": return self.pr_run
        if path.startswith("check-runs/"):
            return self.annotations
        if self.original and path == "actions/runs/10/attempts/1":
            return self.original[0]
        if self.original and path == "actions/runs/10/attempts/1/jobs?per_page=100":
            return dict(total_count=len(self.original[1]), jobs=self.original[1])
        for run_id, jobs in self.jobs.items():
            attempt = self.run["run_attempt"] if run_id == 10 else self.pr_run["run_attempt"]
            if path == f"actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100":
                return dict(total_count=len(jobs), jobs=jobs)
        if path == "actions/workflows/ci.yml": return {"id": 3}
        if path == "immutable-releases": return {"enabled": self.immutable}
        if path == "releases?per_page=100": return [copy.deepcopy(self.draft)]
        if path == f"commits/{SHA}/pulls?per_page=100": return [{"number": 4}]
        if path == "pulls/4": return self.pr
        if path.startswith("actions/workflows/ci.yml/runs?"):
            runs = self.newer if "created=" in path else self.push_runs if "event=push" in path else self.pr_runs
            return dict(total_count=len(runs), workflow_runs=runs)
        if path == "git/matching-refs/tags/" + TAG: return self.refs
        if path.startswith("contents/"):
            filename = path.removeprefix("contents/").split("?")[0]
            value = {
                "VERSION": self.version + "\n",
                ".release-please-manifest.json": json.dumps({".": "0.1.0"}),
                "lua/louiselm/version.lua": '-- Generated by scripts/generate-plugin-version; do not edit.\nreturn { version = "0.1.0" } -- x-release-please-version\n',
                "CHANGELOG.md": "# Plugin changelog\n\n## 0.1.0\n",
            }[filename]
            return {"encoding": "base64", "content": base64.b64encode(value.encode()).decode()}
        raise AssertionError(path)

    def publish(self):
        return release.publish(self.api, "euri10/louiselm", 10)

    def fail_job(self, run, name):
        run["conclusion"] = "failure"
        next(j for j in self.jobs[run["id"]] if j["name"] == name)["conclusion"] = "failure"

    def cancel(self, run, name="cargo (usage-cli)"):
        run.update(conclusion="cancelled", run_attempt=1)
        for job in self.jobs[run["id"]]:
            job["run_attempt"] = 1
            if job["name"] == name:
                job["conclusion"] = "cancelled"
        ref = "refs/heads/main" if run is self.run else "refs/pull/4/merge"
        # GitHub check-runs/153217826390/annotations, CI 49737398693 attempt 1.
        self.annotations = [dict(path=".github", start_line=1, end_line=1, title="", raw_details="",
                                 annotation_level="failure",
                                 message=f"Canceling since a higher priority waiting request for CI-{ref} exists")]
        self.newer = [dict(run, id=12, run_number=21, head_sha="c" * 40, created_at="2026-12-16T07:02:30Z")]

    def test_superseded_unrelated_cancellation_allows_only_complete_checks(self):
        for which in ("run", "pr_run"):
            self.setUp()
            self.cancel(getattr(self, which))
            self.assertEqual(self.publish()[0]["tag"], TAG)
            self.setUp()
            self.cancel(getattr(self, which), "Plugin version")
            with self.assertRaisesRegex(ValueError, "required check"):
                self.publish()
            self.assertFalse(self.writes)

    def test_no_inferred_supersession(self):
        for change in [
            lambda: self.annotations.clear(),
            lambda: self.annotations[0].update(message="The operation was canceled."),
            lambda: self.annotations[0].update(path="test.py"),
            lambda: self.annotations.append(dict(self.annotations[0], message="The run was canceled by user.")),
            lambda: self.newer.clear(),
            lambda: self.newer[0].update(head_branch="other"),
            lambda: self.newer[0].update(event="workflow_dispatch"),
            lambda: self.newer[0].update(workflow_id=4),
            lambda: self.newer[0].update(head_repository={"full_name": "fork/repo"}),
            lambda: self.newer[0].update(run_number=19),
            lambda: self.newer[0].update(head_sha=SHA),
            lambda: self.newer[0].update(created_at="2026-12-16T08:00:00Z"),
        ]:
            self.setUp()
            self.cancel(self.run)
            change()
            with self.assertRaisesRegex(ValueError, "supersession"):
                self.publish()
            self.assertFalse(self.writes)

    def test_no_missing_attempt_or_ambiguous_push(self):
        self.jobs[10][0].pop("run_attempt")
        with self.assertRaisesRegex(ValueError, "job identity"):
            self.publish()
        self.setUp()
        self.push_runs.append(dict(self.run, id=33, status="queued"))
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            self.publish()
        self.assertFalse(self.writes)

    def test_peer_auto_rerun_cannot_erase_failure(self):
        self.cancel(self.run, "cargo (capture-service)")
        self.jobs[10][0]["conclusion"] = "failure"
        self.original = copy.deepcopy((self.run, self.jobs[10]))
        self.run.update(run_attempt=2, conclusion="success", triggering_actor={"type": "Bot", "login": "github-actions[bot]"})
        for job in self.jobs[10]:
            job.update(run_attempt=2, conclusion="success")
        with self.assertRaisesRegex(ValueError, "operator"):
            self.publish()
        self.assertFalse(self.writes)
        self.run.update(triggering_actor={"type": "User"})
        self.assertEqual(self.publish()[0]["tag"], TAG)

    def plan(self, sha=SHA):
        return release.cancelled_plan(lambda path: self.api("repos/euri10/louiselm/" + path),
                                      "euri10/louiselm", 10, sha)

    def test_only_approved_interrupted_release_can_retry(self):
        self.cancel(self.run, "Plugin version")
        self.assertEqual(self.plan(), "retry")
        self.pr["merged_by"]["type"] = "Bot"
        with self.assertRaisesRegex(ValueError, "maintainer-merged"):
            self.plan()
        self.pr["head"]["ref"] = "ordinary"
        with contextlib.redirect_stderr(io.StringIO()) as log:
            self.assertEqual(self.plan(), "skip")
        self.assertIn(SHA, log.getvalue())
        self.assertIn("no release", log.getvalue())
        self.assertFalse(self.writes)

    def test_retry_not_needed_or_forbidden(self):
        self.cancel(self.run)
        self.assertEqual(self.plan(), "evaluate")
        for reason in ("failure", "timed_out", "skipped", "neutral", None):
            self.setUp()
            self.cancel(self.run, "Plugin version")
            self.jobs[10][0]["conclusion"] = reason
            self.assertEqual(self.plan(), "evaluate")
        self.setUp()
        self.cancel(self.run, "Plugin version")
        self.jobs[10].pop(0)
        self.assertEqual(self.plan(), "evaluate")
        self.assertFalse(self.writes)

    def test_retry_shared_with_peer_but_never_clears_its_failure(self):
        self.cancel(self.run, "Plugin version")
        next(j for j in self.jobs[10] if j["name"] == "cargo (capture-service)")["conclusion"] = "failure"
        self.assertEqual(self.plan(), "retry")
        self.original = copy.deepcopy((self.run, self.jobs[10]))
        self.run.update(run_attempt=2, conclusion="success", triggering_actor={"type": "Bot", "login": "github-actions[bot]"})
        for job in self.jobs[10]:
            job.update(run_attempt=2, conclusion="success")
        self.assertEqual(self.publish()[0]["tag"], TAG)
        with self.assertRaisesRegex(ValueError, "operator"):
            ci.checked_push(lambda path: self.api("repos/euri10/louiselm/" + path), "euri10/louiselm", 10, "capture")
        with self.assertRaisesRegex(ValueError, "first cancelled push"):
            self.plan()

    def test_retry_requires_current_first_cancellation(self):
        self.cancel(self.run, "Plugin version")
        with self.assertRaisesRegex(ValueError, "first cancelled push"):
            self.plan(HEAD)
        self.annotations.clear()
        with self.assertRaisesRegex(ValueError, "supersession"):
            self.plan()
        self.run.update(run_attempt=2)
        with self.assertRaisesRegex(ValueError, "first cancelled push"):
            self.plan()
        self.setUp()
        self.cancel(self.run, "Plugin version")
        self.push_runs.append(dict(self.run, id=22))
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            self.plan()
        self.push_runs.pop()
        self.push_runs[0] = dict(self.run, run_attempt=2)
        with self.assertRaisesRegex(ValueError, "changed"):
            self.plan()
        self.assertFalse(self.writes)

    def test_workflow_event_cannot_follow_a_newer_attempt(self):
        for mode in ([], ["--check-push"]):
            args = ["publish", "--repository", "euri10/louiselm", "--run-id", "10", *mode]
            with patch.dict(os.environ, GITHUB_EVENT_NAME="workflow_run", TRIGGER_ATTEMPT="1", TRIGGER_SHA=SHA), \
                    patch.object(release, "github_api", self.api), patch.object(sys, "argv", args):
                with self.assertRaisesRegex(ValueError, "triggering attempt"):
                    release.main()
            self.assertFalse(self.writes)

    def test_unattributed_or_unrelated_bot_retry_is_not_operator_evidence(self):
        for actor in (None, {}, {"type": "Bot", "login": "another[bot]"}):
            self.run["triggering_actor"] = actor
            with self.assertRaisesRegex(ValueError, "operator"):
                self.publish()
            self.assertFalse(self.writes)

    def test_wrong_pr_supersession_is_refused(self):
        self.cancel(self.pr_run)
        self.newer[0]["pull_requests"] = [{"number": 8}]
        with self.assertRaisesRegex(ValueError, "supersession"):
            self.publish()
        self.assertFalse(self.writes)

    def test_merged_pr_head_is_independent_of_open_branch_links(self):
        # GitHub now lists open #28 on #6's historical CI 35326177635.
        # Never substitute a linked branch tip for the merged PR's head.
        self.pr_run["pull_requests"] = []
        self.assertEqual(self.publish()[0]["tag"], TAG)
        for links, head in [([], SHA), ([4, 28], HEAD), ([28], HEAD)]:
            self.setUp()
            self.pr_run.update(pull_requests=[{"number": n} for n in links], head_sha=head)
            with self.assertRaisesRegex(ValueError, "pull_request CI"):
                self.publish()
            self.assertFalse(self.writes)

    def test_pre_split_checks_are_bound_to_each_exact_revision(self):
        old = subprocess.check_output([
            "git", "show", "f7bf9561b57ff14b8fdc3e873db78f37fe6e3d45:scripts/release-checks.json",
        ])
        for run_id in (10, 11):
            with self.subTest(run=run_id):
                self.setUp()
                jobs = self.jobs[run_id]
                path = f"repos/euri10/louiselm/contents/scripts/release-checks.json?ref={jobs[0]['head_sha']}"
                jobs[:] = [dict(jobs[0], id=i, name=name) for i, name in enumerate(json.loads(old), 1)]

                def api(request, data=None):
                    if request == path:
                        return dict(encoding="base64", content=base64.b64encode(policy_bytes).decode())
                    return self.api(request, data)

                def publish():
                    return release.publish(api, "euri10/louiselm", 10)

                for policy_bytes in (Path("scripts/release-checks.json").read_bytes(),
                                     old.replace(b'"plugin", ', b'')):
                    with self.assertRaisesRegex(ValueError, "unclassified"):
                        publish()
                policy_bytes = old
                jobs.append(dict(jobs[0], id=99, name="Android unit tests"))
                with self.assertRaisesRegex(ValueError, "unclassified"):
                    publish()
                jobs.pop()
                phone = next(j for j in jobs if j["name"].endswith("(answers and sending)"))
                jobs.remove(phone)
                with self.assertRaisesRegex(ValueError, "missing"):
                    publish()
                jobs.append(phone)
                with patch.dict(phone, conclusion="failure"), self.assertRaisesRegex(ValueError, "required check"):
                    publish()
                self.assertFalse(self.writes)
                self.assertEqual(publish()[0]["tag"], TAG)

    def test_capture_requires_cargo_on_both_revisions(self):
        def check(run, component):
            ci.check_run(lambda path: self.api("repos/euri10/louiselm/" + path),
                         "euri10/louiselm", 3, component, run, run["head_sha"],
                         run["event"], run["head_branch"], 4 if run is self.pr_run else None)

        for run in (self.run, self.pr_run):
            jobs = self.jobs[run["id"]]
            capture_job = next(job for job in jobs if job["name"] == "cargo (capture-service)")
            check(run, "capture")
            for conclusion in ("skipped", "cancelled", "failure", "neutral", None):
                capture_job["conclusion"] = conclusion
                with self.assertRaisesRegex(ValueError, "required check did not pass: cargo"):
                    check(run, "capture")
                for peer in ("plugin", "android"):
                    check(run, peer)
            capture_job["conclusion"] = "success"
            for field, wrong in (("run_id", 99), ("head_sha", "c" * 40), ("run_attempt", 1)):
                with patch.dict(capture_job, {field: wrong}), self.assertRaisesRegex(ValueError, "job identity"):
                    check(run, "capture")
            jobs.remove(capture_job)
            with self.assertRaisesRegex(ValueError, "missing required checks: .*cargo"):
                check(run, "capture")
            jobs.append(capture_job)

    def test_plugin_accepts_unrelated_failures_on_either_revision(self):
        for run in (10, 11):
            self.setUp()
            self.fail_job(self.run if run == 10 else self.pr_run, "cargo (capture-service)")
            self.assertEqual(self.publish()[0]["tag"], TAG)

    def test_incomplete_or_wrong_evidence_never_publishes(self):
        for run_id in (10, 11):
            for change, reason in [
                ({"status": "in_progress"}, "required check"),
                ({"conclusion": "skipped"}, "required check"),
                ({"conclusion": "cancelled"}, "required check"),
                ({"conclusion": "failure"}, "required check"),
                ({"conclusion": "neutral"}, "required check"),
                ({"head_sha": "c" * 40}, "job identity"),
                ({"run_attempt": 1}, "job identity"),
                ({"run_id": 25}, "job identity"),
                (None, "missing required"),
            ]:
                with self.subTest(run=run_id, change=change):
                    self.setUp()
                    jobs = self.jobs[run_id]
                    if change:
                        jobs[0].update(change)
                    else:
                        jobs.pop(0)
                    with self.assertRaisesRegex(ValueError, reason):
                        self.publish()
                    self.assertFalse(self.writes)

    def test_rerun_of_failed_jobs_keeps_green_results_of_the_same_commit(self):
        # GitHub lists carried results with new IDs and the current attempt.
        # Only their times show that they ran before it (CI 51906412936/2).
        for run in (self.run, self.pr_run):
            run.update(run_attempt=2, conclusion="success", triggering_actor={"type": "User"},
                       run_started_at="2026-12-26T06:12:25Z")
            for number, job in enumerate(self.jobs[run["id"]]):
                job.update(id=run["id"] * 1000 + number, run_attempt=2,
                           started_at="2026-12-26T06:12:34Z" if number == 0 else "2026-12-26T06:01:27Z")
        saved = copy.deepcopy(self.jobs)
        self.assertEqual(self.publish()[0]["tag"], TAG)
        for run_id in (10, 11):
            for change, reason in (("failure", "required check"), (None, "missing required")):
                with self.subTest(run=run_id, change=change):
                    self.setUp()
                    for run in (self.run, self.pr_run):
                        run.update(run_attempt=2, conclusion="success", triggering_actor={"type": "User"})
                    self.jobs.update(copy.deepcopy(saved))
                    if change:
                        self.jobs[run_id][0]["conclusion"] = change
                    else:
                        self.jobs[run_id].pop(0)
                    with self.assertRaisesRegex(ValueError, reason):
                        self.publish()
                    self.assertFalse(self.writes)

    def test_publication_selects_one_run_from_this_repository(self):
        other = {"full_name": "other/repo"}
        self.pr_runs.insert(0, dict(self.pr_run, id=12, head_repository=other))
        self.pr_runs.append(dict(self.pr_run, id=13, repository=other))
        self.pr_runs.append(dict(self.pr_run, id=14, head_repository=None))
        self.assertEqual(self.publish()[0]["tag"], TAG)
        self.assertEqual(len(self.writes), 1)

    def test_publication_requires_a_complete_run_listing(self):
        def api(path, data=None):
            result = self.api(path, data)
            if "event=pull_request" in path:
                result["total_count"] += 1
            return result
        with self.assertRaisesRegex(ValueError, "incomplete pull_request CI"):
            release.publish(api, "euri10/louiselm", 10)
        self.assertFalse(self.writes)

    def test_no_older_green_pr_or_wrong_authority_can_rescue_a_release(self):
        for change in [
            {"workflow_id": 55}, {"head_branch": "other"}, {"pull_requests": [{"number": 5}]},
            {"status": "queued"}, {"conclusion": "cancelled"}, {"event": "push"},
            {"repository": {"full_name": "other/repo"}}, {"head_repository": {"full_name": "fork/repo"}},
        ]:
            with self.subTest(change=change):
                self.setUp()
                self.pr_run.update(change)
                with self.assertRaisesRegex(ValueError, "pull_request CI"):
                    self.publish()
                self.assertFalse(self.writes)
        self.setUp()
        self.pr_runs.append(dict(self.pr_run, id=12, status="queued"))
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            self.publish()
        self.assertFalse(self.writes)

    def test_no_partial_job_listing_or_attempt_change(self):
        for scenario in ("truncated", "rerun"):
            self.setUp()
            def api(path, data=None):
                result = self.api(path, data)
                if "/attempts/2/jobs" in path:
                    if scenario == "truncated":
                        result["total_count"] += 1
                    else:
                        self.run["run_attempt"] += 1
                return result
            with self.assertRaisesRegex(ValueError, "incomplete|changed"):
                release.publish(api, "euri10/louiselm", 10)
            self.assertFalse(self.writes)

    def test_workflow_preflight_checks_only_eligible_source_without_writes(self):
        for component, allowed in [("plugin", True), ("capture", False)]:
            self.fail_job(self.run, "cargo (capture-service)")
            args = ["publish", "--repository", "euri10/louiselm", "--run-id", "10",
                    "--component", component, "--check-push"]
            with patch.object(release, "github_api", self.api), patch.object(sys, "argv", args), \
                    contextlib.redirect_stdout(io.StringIO()) as output:
                if allowed:
                    release.main()
                    self.assertEqual(output.getvalue().strip(), SHA)
                else:
                    with self.assertRaisesRegex(ValueError, "required check"):
                        release.main()
            self.assertFalse(self.writes)

    def test_public_repository_cli_preserves_release_authority(self):
        with patch.object(release, "github_api", self.api), contextlib.redirect_stdout(io.StringIO()) as output:
            with patch.object(sys, "argv", ["publish", "--repository", "euri10/louiselm", "--run-id", "10"]):
                release.main()
            self.assertEqual(json.loads(output.getvalue())[0]["tag"], TAG)
            self.assertEqual(len(self.writes), 1)
            with patch.object(sys, "argv", ["publish", "--repository", "other/repository", "--run-id", "10"]):
                with self.assertRaisesRegex(ValueError, "release authority"):
                    release.main()
            self.assertEqual(len(self.writes), 1)

    def test_cli_writes_the_published_metadata_for_downstream_sync(self):
        with tempfile.TemporaryDirectory() as directory:
            metadata = Path(directory) / "release.json"
            with patch.object(release, "github_api", self.api), contextlib.redirect_stdout(io.StringIO()):
                with patch.object(sys, "argv", ["publish", "--repository", "euri10/louiselm", "--run-id", "10",
                                               "--metadata-file", str(metadata)]):
                    release.main()
            self.assertEqual(json.loads(metadata.read_text()), [
                dict(component="plugin", version="0.1.0", tag=TAG, sha=SHA, release_id=7),
            ])

    def test_publish_then_retry_never_changes_published_bytes_or_tag(self):
        self.publish()
        self.assertEqual(self.writes, [("releases/7", {"draft": False, "make_latest": "false"})])
        original = copy.deepcopy(self.draft)
        self.publish()
        self.assertEqual(len(self.writes), 1)
        self.assertEqual(self.draft, original)

    def test_summary_is_published_once_even_on_draft_recovery(self):
        notes = self.draft["body"]
        expected = "Résumé\n\n" + notes
        for body in (notes, expected):
            with self.subTest(body=body), patch.object(release, "summary_file", return_value="Résumé\n".encode()):
                self.setUp()
                self.draft["body"] = body
                records = self.publish()
                self.assertEqual(self.publish(), records)
                self.assertEqual(self.writes, [("releases/7", {"draft": False, "make_latest": "false", "body": expected})])

    def test_combined_body_limit_counts_characters_including_separator(self):
        with patch.object(release, "summary_file", return_value="é".encode()):
            self.draft["body"] = "x" * 124998
            with self.assertRaisesRegex(ValueError, "125000 characters"):
                self.publish()
            self.assertFalse(self.writes)
            self.draft["body"] = "x" * 124997
            self.publish()
            self.assertEqual(len(self.draft["body"]), 125000)

    def test_retry_rechecks_both_revisions_before_sync(self):
        self.publish()
        self.fail_job(self.pr_run, "mini.test (nvim stable)")
        with self.assertRaisesRegex(ValueError, "required check"):
            self.publish()
        self.assertEqual(len(self.writes), 1)

    def test_refuse_unexpected_published_identity(self):
        def api(path, data=None):
            result = self.api(path, data)
            return dict(result, target_commitish=HEAD) if data else result
        with self.assertRaisesRegex(ValueError, "immutable publication"):
            release.publish(api, "euri10/louiselm", 10)

    def test_failures_remain_unpublished(self):
        for mutate in [
            lambda: self.run.update(conclusion="failure"),
            lambda: self.run.update(event="pull_request"),
            lambda: self.run.update(head_branch="other"),
            lambda: self.run.update(workflow_id=99),
            lambda: self.pr_run.update(head_sha="c" * 40),
            lambda: self.pr_run.update(conclusion="failure"),
            lambda: self.pr.update(merged_by={"type": "Bot"}),
            lambda: self.pr.update(merge_commit_sha="c" * 40),
            lambda: setattr(self, "immutable", False),
            lambda: setattr(self, "version", "0.2.0"),
            lambda: self.draft.update(assets=[{"name": "partial"}]),
            lambda: self.refs.append({"ref": "refs/tags/" + TAG, "object": {"type": "commit", "sha": "c" * 40}}),
        ]:
            with self.subTest(mutate=mutate):
                self.setUp()
                mutate()
                with self.assertRaises(ValueError): self.publish()
                self.assertEqual(self.writes, [])
                self.assertTrue(self.draft["draft"])

    def test_recovery_refuses_ineligible_merge_even_before_draft_creation(self):
        self.draft["target_commitish"] = "c" * 40
        self.fail_job(self.pr_run, "mini.test (nvim stable)")
        with self.assertRaisesRegex(ValueError, "required check"):
            self.publish()
        self.assertFalse(self.writes)
        # A merge for the peer cannot suppress this component's proposals.
        self.pr["head"]["ref"] = "release-please--branches--main--components--capture"
        self.assertEqual(self.publish(), [])

    def test_newer_unchecked_draft_is_not_published_by_older_ci(self):
        self.draft["target_commitish"] = "c" * 40
        self.publish()
        self.assertEqual(self.writes, [])

    def test_non_plugin_draft_is_ignored(self):
        self.draft["tag_name"] = "capture-v0.1.0"
        self.publish()
        self.assertEqual(self.writes, [])


class CapturePublication(unittest.TestCase):
    def setUp(self):
        self.fixture = Publication()
        self.fixture.setUp()
        self.fixture.draft['tag_name'] = 'capture-v0.1.0'
        self.fixture.pr['head']['ref'] = 'release-please--branches--main--components--capture'
        self.fixture.pr_run['head_branch'] = self.fixture.pr['head']['ref']
        self.prepared = []

    def api(self, path, data=None):
        if '/contents/' in path:
            filename = path.split('/contents/')[1].split('?')[0]
            value = {
                'capture-service/Cargo.toml': '[package]\nname="louiselm-capture"\nversion="0.1.0"\n',
                'capture-service/Cargo.lock': '[[package]]\nname="louiselm-capture"\nversion="0.1.0"\n',
                '.release-please-manifest.json': '{"capture-service":"0.1.0"}',
                'capture-service/CHANGELOG.md': '## 0.1.0\n',
            }[filename]
            return dict(encoding='base64', content=base64.b64encode(value.encode()).decode())
        if '/git/matching-refs/tags/capture-' in path:
            return []
        return self.fixture.api(path, data)

    def prepare(self, repository, draft, sha, version):
        self.prepared.append((repository, sha, version))

    def test_capture_summary_is_checked_before_asset_preparation(self):
        for content, reason in [(b"", "empty"), (b" \n\t", "empty"), (b"\xff", "UTF-8"),
                                (b"x" * 125000, "125000 characters")]:
            with self.subTest(reason=reason), patch.object(release, "summary_file", return_value=content):
                self.setUp()
                with self.assertRaisesRegex(ValueError, "capture-v0.1.0.md.*" + reason):
                    release.publish(self.api, "euri10/louiselm", 10, "capture", self.prepare)
                self.assertFalse(self.prepared)
                self.assertFalse(self.fixture.writes)
        self.setUp()
        notes = self.fixture.draft["body"]
        with patch.object(release, "summary_file", return_value=b"Capture fixture") as read:
            release.publish(self.api, "euri10/louiselm", 10, "capture", self.prepare)
            read.assert_called_once_with(SHA, ".github/release-summaries/capture-v0.1.0.md")
        self.assertEqual(self.fixture.draft["body"], "Capture fixture\n\n" + notes)

    def test_capture_is_independent_of_lua_lint_but_requires_shared_results(self):
        for run_id in (10, 11):
            for name in ("lua-language-server", "cargo (capture-service)", "Capture and Neovim phone control"):
                with self.subTest(run=run_id, name=name):
                    self.setUp()
                    self.fixture.fail_job(self.fixture.run if run_id == 10 else self.fixture.pr_run, name)
                    if name == "lua-language-server":
                        self.assertEqual(release.publish(self.api, "euri10/louiselm", 10, "capture", self.prepare)[0]["component"], "capture")
                    else:
                        with self.assertRaisesRegex(ValueError, "required check"):
                            release.publish(self.api, "euri10/louiselm", 10, "capture", self.prepare)
                        self.assertFalse(self.prepared)
                        self.assertFalse(self.fixture.writes)

    def test_capture_requires_approved_exact_source_before_build_or_publication(self):
        self.fixture.pr_run['conclusion'] = 'failure'
        with self.assertRaisesRegex(ValueError, 'pull_request CI'):
            release.publish(self.api, 'euri10/louiselm', 10, component='capture', prepare_assets=self.prepare)
        self.assertEqual(self.prepared, [])
        self.assertEqual(self.fixture.writes, [])
        self.fixture.pr_run['conclusion'] = 'success'
        result = release.publish(self.api, 'euri10/louiselm', 10, component='capture', prepare_assets=self.prepare)
        self.assertEqual(self.prepared, [('euri10/louiselm', SHA, '0.1.0')])
        self.assertEqual(result[0]['component'], 'capture')

    def test_attempt_restarted_during_asset_build_cannot_publish(self):
        for run_id in (10, 11):
            self.setUp()
            def restart(*args):
                run = self.fixture.run if run_id == 10 else self.fixture.pr_run
                run["run_attempt"] += 1
            with self.assertRaisesRegex(ValueError, "changed"):
                release.publish(self.api, "euri10/louiselm", 10, "capture", restart)
            self.assertFalse(self.fixture.writes)

    def test_final_run_selection_uses_the_same_repository(self):
        def new_run(*args):
            self.fixture.pr_runs.append(dict(self.fixture.pr_run, id=101,
                                             head_repository={"full_name": "other/repo"}))
        result = release.publish(self.api, "euri10/louiselm", 10, "capture", new_run)
        self.assertEqual(result[0]["component"], "capture")
        self.assertEqual(len(self.fixture.writes), 1)

    def test_second_run_appearing_during_build_prevents_publication(self):
        for event in ("push", "pull_request"):
            self.setUp()
            def new_run(*args):
                runs = self.fixture.push_runs if event == "push" else self.fixture.pr_runs
                runs.append(dict(runs[0], id=101))
            with self.assertRaisesRegex(ValueError, "ambiguous"):
                release.publish(self.api, "euri10/louiselm", 10, "capture", new_run)
            self.assertFalse(self.fixture.writes)

    def test_incomplete_assets_leave_draft_unpublished(self):
        def fail(*args):
            raise ValueError('incomplete assets')
        with self.assertRaisesRegex(ValueError, 'incomplete assets'):
            release.publish(self.api, 'euri10/louiselm', 10, component='capture', prepare_assets=fail)
        self.assertEqual(self.fixture.writes, [])


class AndroidPublication(unittest.TestCase):
    def setUp(self):
        self.fixture = Publication()
        self.fixture.setUp()
        self.fixture.draft["tag_name"] = "android-v0.2.0"
        self.fixture.pr["head"]["ref"] = "release-please--branches--main--components--android"
        self.fixture.pr_run["head_branch"] = self.fixture.pr["head"]["ref"]
        self.version = "0.2.0"
        self.others = []
        self.prepared = []
        self.enterContext(patch.object(release, "certificate", return_value="c" * 64))

    def api(self, path, data=None):
        if "/contents/" in path:
            value = {
                "android/VERSION": self.version + "\n",
                ".release-please-manifest.json": '{"android":"0.2.0"}',
                "android/CHANGELOG.md": "## 0.2.0\n",
            }[path.split("/contents/")[1].split("?")[0]]
            return dict(encoding="base64", content=base64.b64encode(value.encode()).decode())
        if "/git/matching-refs/tags/android-" in path:
            return self.fixture.refs
        if path.endswith("releases?per_page=100"):
            return self.fixture.api(path) + self.others
        return self.fixture.api(path, data)

    def publish(self, prepare=None):
        return release.publish(self.api, "euri10/louiselm", 10, "android", prepare)

    def prepare(self, repository, draft, sha, version):
        self.prepared.append((repository, sha, version))

    def test_job_without_the_key_reports_the_draft_and_publishes_nothing(self):
        record = dict(component="android", version="0.2.0", tag="android-v0.2.0", sha=SHA, release_id=7)
        self.assertEqual(self.publish(), [dict(record, pending=True)])
        self.assertEqual(self.fixture.writes, [])
        self.assertEqual(self.publish(self.prepare), [record])
        self.assertEqual(self.prepared, [("euri10/louiselm", SHA, "0.2.0")])
        self.assertEqual(len(self.fixture.writes), 1)
        # A retry after publication needs neither the key nor another approval.
        self.assertEqual(self.publish(), [record])
        self.assertEqual(len(self.prepared), 1)

    def test_failed_signing_and_missing_certificate_leave_the_draft(self):
        def fail(*args):
            raise ValueError("Android signing key is missing")
        with self.assertRaisesRegex(ValueError, "signing key is missing"):
            self.publish(fail)
        with patch.object(release, "certificate", side_effect=ValueError("signing is not set up")):
            with self.assertRaisesRegex(ValueError, "not set up"):
                self.publish()
        self.assertEqual(self.fixture.writes, [])

    def test_versions_agree_and_never_go_back(self):
        self.version = "0.1.0"
        with self.assertRaisesRegex(ValueError, "must agree"):
            self.publish(self.prepare)
        self.version = "0.2.0"
        def other(tag, draft=False):
            return dict(id=8, tag_name=tag, target_commitish="d" * 40, draft=draft)
        self.others = [other("android-v0.10.0")]
        with self.assertRaisesRegex(ValueError, "higher than every published"):
            self.publish(self.prepare)
        self.assertEqual((self.prepared, self.fixture.writes), ([], []))
        self.others = [other("android-v0.1.9"), other("plugin-v0.9.0"), other("android-v0.3.0", draft=True)]
        self.assertEqual(self.publish(self.prepare)[0]["version"], "0.2.0")

    def test_only_android_and_shared_checks_can_block_it(self):
        for run_id in (10, 11):
            for name, blocks in [("lua-language-server", False), ("cargo (capture-service)", False), ("Android unit tests", True),
                                 ("Android lint and build", True), ("Plugin release contract", True)]:
                with self.subTest(run=run_id, name=name):
                    self.setUp()
                    self.fixture.fail_job(self.fixture.run if run_id == 10 else self.fixture.pr_run, name)
                    if blocks:
                        with self.assertRaisesRegex(ValueError, "required check"):
                            self.publish(self.prepare)
                        self.assertEqual((self.prepared, self.fixture.writes), ([], []))
                    else:
                        self.publish(self.prepare)


class CommitPolicy(unittest.TestCase):
    def test_commit_history_passes_and_tooling_only_fix_is_rejected(self):
        excluded = json.loads(Path("release-please-config.json").read_text())["packages"]["."]["exclude-paths"]
        with self.assertRaises(ValueError):
            policy.validate("fix(site): update build", ["scripts/build-site", ".beads/issues.jsonl"], excluded)
        policy.main()

    def test_root_companion_and_site_files_cannot_drive_releases(self):
        for filename in policy.NON_PLUGIN_FILES:
            policy.validate("build: update tool", [filename], ["site"])
            for message in ["fix: tool", "feat!: tool", "chore: tool\n\nBREAKING CHANGE: upgrade", "chore: tool\n\nRelease-As: 1.0.0"]:
                with self.assertRaises(ValueError):
                    policy.validate(message, [filename, "site/index.md"], ["site"])
        policy.validate("feat: plugin and site", ["lua/x.lua", "package.json"], [])
        policy.validate("feat: site", ["site/index.md"], ["site"])

    def test_disposable_history_checks_actual_commit_messages_and_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def git(*args):
                return subprocess.check_output([
                    "git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
                    "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args,
                ], cwd=root, text=True, stderr=subprocess.DEVNULL).strip()

            git("init", "--quiet")
            (root / "package.json").write_text('{"legacy":true}')
            git("add", "package.json")
            git("commit", "--quiet", "-m", "feat: legacy tooling before policy")
            baseline = git("rev-parse", "HEAD")
            (root / "release-please-config.json").write_text(json.dumps({
                "packages": {".": {"exclude-paths": ["site"]}},
            }))
            (root / "package.json").write_text("{}")
            git("add", "package.json")
            git("commit", "--quiet", "-m", "build: site tooling")
            script = str(Path(policy.__file__).resolve())
            command = [
                sys.executable, "-c",
                "import runpy, sys; runpy.run_path(sys.argv[1])['main'](sys.argv[2])",
                script, baseline,
            ]
            result = subprocess.run(command, cwd=root, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("1 commits checked", result.stdout)
            (root / "package.json").write_text('{"private":true}')
            git("add", "package.json")
            git("commit", "--quiet", "-m", "feat: site tooling")
            result = subprocess.run(command, cwd=root, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(git("rev-parse", "HEAD"), result.stderr)


class VersionProjection(unittest.TestCase):
    def test_stale_projection_and_unapproved_major_fail_the_real_check(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts").mkdir()
            (root / "lua/louiselm").mkdir(parents=True)
            generator = root / "scripts/generate-plugin-version"
            shutil.copy(Path(__file__).with_name("generate-plugin-version"), generator)
            for version in ["0.7.2", "1.0.0"]:
                (root / "VERSION").write_text(version + "\n")
                (root / ".release-please-manifest.json").write_text(json.dumps({".": version}))
                result = subprocess.run([str(generator)], capture_output=True)
                self.assertEqual(result.returncode == 0, version == "0.7.2")
                if version == "0.7.2":
                    self.assertEqual(subprocess.run([str(generator), "--check"], capture_output=True).returncode, 0)
                    (root / "lua/louiselm/version.lua").write_text('return { version = "0.7.1" }\n')
                    self.assertNotEqual(subprocess.run([str(generator), "--check"], capture_output=True).returncode, 0)


if __name__ == "__main__":
    unittest.main()
