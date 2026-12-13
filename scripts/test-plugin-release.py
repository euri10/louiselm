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


class ComponentChecks(unittest.TestCase):
    def test_only_affected_components_require_each_check(self):
        for name, affected in [
            ("cargo (skills-core)", ["trusted"]),
            ("cargo (capture-service)", ["capture"]),
            ("Android tests, lint, and build", ["android"]),
            ("mini.test (nvim stable)", ["plugin"]),
            ("mini.test (nvim nightly)", []),
            ("Broker, Capture and Neovim skill requests", ["plugin", "capture", "trusted"]),
            ("Android, Capture and Neovim phone control", ["plugin", "capture", "android"]),
            ("Plugin release contract", ["plugin", "capture", "android", "trusted"]),
        ]:
            for component in ("plugin", "capture", "android", "trusted"):
                with self.subTest(name=name, component=component):
                    jobs = [dict(name=job, status="completed", conclusion="failure" if job == name else "success")
                            for job in release.CHECKS]
                    if component in affected:
                        with self.assertRaisesRegex(ValueError, "required check"):
                            release.check_jobs(component, jobs)
                        with self.assertRaisesRegex(ValueError, "missing"):
                            release.check_jobs(component, [j for j in jobs if j["name"] != name])
                    else:
                        release.check_jobs(component, jobs)

    def test_reject_unknown_or_duplicate_checks(self):
        jobs = [dict(name=name, status="completed", conclusion="success") for name in release.CHECKS]
        for extra in [jobs[0], dict(jobs[0], name="New CI gate")]:
            with self.assertRaisesRegex(ValueError, "unclassified|duplicate"):
                release.check_jobs("plugin", jobs + [extra])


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
        self.run = dict(id=10, run_attempt=2, workflow_id=3, head_sha=SHA, head_branch="main",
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
        self.jobs = {
            run["id"]: [dict(name=name, run_id=run["id"], run_attempt=2, head_sha=run["head_sha"],
                             status="completed", conclusion="success") for name in release.CHECKS]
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
            assert path == "releases/7" and data == {"draft": False, "make_latest": "false"}
            self.draft.update(draft=False, immutable=True)
            self.refs = [{"ref": "refs/tags/" + TAG, "object": {"type": "commit", "sha": SHA}}]
            return copy.deepcopy(self.draft)
        if path == "actions/runs/10": return self.run
        if path == "actions/runs/11": return self.pr_run
        for run_id, jobs in self.jobs.items():
            if path == f"actions/runs/{run_id}/attempts/2/jobs?per_page=100":
                return dict(total_count=len(jobs), jobs=jobs)
        if path == "actions/workflows/ci.yml": return {"id": 3}
        if path == "immutable-releases": return {"enabled": self.immutable}
        if path == "releases?per_page=100": return [copy.deepcopy(self.draft)]
        if path == f"commits/{SHA}/pulls?per_page=100": return [{"number": 4}]
        if path == "pulls/4": return self.pr
        if path.startswith("actions/workflows/ci.yml/runs?"): return dict(total_count=len(self.pr_runs), workflow_runs=self.pr_runs)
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
        self.assertEqual(len(self.writes), 1)
        original = copy.deepcopy(self.draft)
        self.publish()
        self.assertEqual(len(self.writes), 1)
        self.assertEqual(self.draft, original)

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

    def test_capture_is_independent_of_lua_lint_but_requires_shared_results(self):
        for run_id in (10, 11):
            for name in ("lua-language-server", "cargo (capture-service)", "Broker, Capture and Neovim skill requests"):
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

    def test_incomplete_assets_leave_draft_unpublished(self):
        def fail(*args):
            raise ValueError('incomplete assets')
        with self.assertRaisesRegex(ValueError, 'incomplete assets'):
            release.publish(self.api, 'euri10/louiselm', 10, component='capture', prepare_assets=fail)
        self.assertEqual(self.fixture.writes, [])


class CommitPolicy(unittest.TestCase):
    def test_protected_history_exception_does_not_relax_commit_policy(self):
        excluded = json.loads(Path("release-please-config.json").read_text())["packages"]["."]["exclude-paths"]
        with self.assertRaises(ValueError):
            policy.validate("fix(vm): archive Provider disclosure fixture", ["scripts/launcher-vm", ".beads/issues.jsonl"], excluded)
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
