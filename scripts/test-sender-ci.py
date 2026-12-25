"""Offline Sender selection against real Git history and synthetic Actions replies."""

from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

import sender_ci as sender


class Inputs(unittest.TestCase):
    def test_exercised_inputs(self):
        for path in (
            ".github/actions/sender-guard-vm/action.yml", ".github/workflows/ci.yml",
            ".github/workflows/sender.yml", "scripts/launcher-vm", "scripts/build-ci-br",
            "scripts/test-consumed-recovery-vm", "scripts/verifier-toolchain",
            "skills-core/src/lib.rs", "capture-service/Cargo.lock", "rust-toolchain.toml",
            "tests/fixtures/provider_config.json", "lua/plugin.lua", "doc/api.md",
            "VERSION", ".beads/issues.jsonl", "docs/recovery-ceremony.md",
            "docs/agent-testing.md", "android/AGENTS.md", "blog/tool.lua",
            "android/app/src/test/resources/phone-control-v1.json", "future/input",
        ):
            self.assertTrue(sender.exercised(path), path)

    def test_job_and_guest_inputs_stay_covered(self):
        def check_inputs(source):
            for path in re.findall(r"\b(?:docs|android|usage-cli|blog)/[\w./-]+", source):
                if not sender.exercised(path):
                    raise ValueError(f"uncovered Sender input: {path}")

        # Audit direct inputs, including the VM helper scripts named by the
        # action and the extra instruction files measured by the stock fixture.
        action = Path(".github/actions/sender-guard-vm/action.yml").read_text()
        check_inputs(action)
        check_inputs(Path(".github/workflows/sender.yml").read_text())
        check_inputs(Path("skills-core/src/launch_supervisor/installed_workspace_tests.rs").read_text())
        for script in set(re.findall(r"scripts/[\w./-]+", action)):
            if Path(script).is_file():
                check_inputs(Path(script).read_text())
        for new_input in ("docs/extra.md", "android/app/New.kt", "usage-cli/src/main.rs"):
            with self.assertRaisesRegex(ValueError, new_input):
                check_inputs(f"git archive HEAD scripts/launcher-vm {new_input} | tar -x")


class Selection(unittest.TestCase):
    def git(self, *args):
        return subprocess.check_output(["git", "-C", self.repo, *args], text=True).strip()

    def commit(self, path):
        target = self.repo / path
        target.parent.mkdir(exist_ok=True, parents=True)
        target.write_text(path)
        self.git("add", "--", path)
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                 "commit", "--no-gpg-sign", "-qm", "test")
        return self.git("rev-parse", "HEAD")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.git("init", "-q")
        self.base = self.commit("lua/old.lua")
        self.commit("docs/guide.md")
        self.repository = "owner/project"
        self.run = dict(id=17, run_attempt=2, head_sha=self.base, head_branch="main",
                        event="push", head_repository={"full_name": self.repository},
                        status="completed", conclusion="success")
        self.runs = [self.run]
        self.skipped = dict(self.run, id=18, head_sha=self.git("rev-parse", "HEAD"))
        self.job = dict(name="Sender guard VM on main",
                        run_id=17, run_attempt=2, head_sha=self.base,
                        status="completed", conclusion="success")
        self.jobs = [self.job]

    def get(self, path):
        if path == "actions/workflows/sender.yml/runs?branch=main&per_page=20":
            return {"workflow_runs": self.runs}
        if path == "actions/runs/17/attempts/2/jobs?per_page=100":
            return {"jobs": self.jobs, "total_count": len(self.jobs)}
        if path == "actions/runs/18/attempts/2/jobs?per_page=100":
            return {"jobs": [dict(self.job, run_id=18, head_sha=self.skipped["head_sha"],
                                  conclusion="skipped")], "total_count": 1}
        raise AssertionError(path)

    def needed(self):
        return sender.needed(self.get, self.repository, self.repo)

    def test_only_passive_changes_skip(self):
        self.commit("android/app/Screen.kt")
        self.commit("usage-cli/src/main.rs")
        self.assertFalse(self.needed())
        self.commit("docs/check.lua")
        self.assertTrue(self.needed())

    def test_replacement_accounts_for_cancelled_or_skipped_predecessors(self):
        self.runs.insert(0, self.skipped)
        self.assertFalse(self.needed())
        changed = self.commit("skills-core/Cargo.toml")
        self.commit("docs/after.md")
        self.runs.insert(0, dict(self.run, id=19, head_sha=changed, conclusion="cancelled"))
        self.assertTrue(self.needed())
        self.skipped["head_sha"] = changed
        self.assertTrue(self.needed())

    def test_failed_nightly_cannot_fall_back_to_older_pass(self):
        self.runs.insert(0, dict(self.run, id=19, event="schedule", conclusion="failure"))
        self.assertTrue(self.needed())

    def test_deletion_and_rename_out_of_scope(self):
        self.git("mv", "lua/old.lua", "docs/passive.md")
        self.commit("docs/other.md")
        self.assertTrue(self.needed())

    def test_unknown_comparison_runs(self):
        def offline(_):
            raise subprocess.TimeoutExpired("gh", 10)

        self.assertTrue(sender.needed(offline, self.repository, self.repo))
        self.job["head_sha"] = self.run["head_sha"] = "0" * 40
        self.assertTrue(self.needed())
        self.job["head_sha"] = self.run["head_sha"] = self.base
        for change in (dict(head_sha="0" * 40), dict(head_branch="other"),
                       dict(event="pull_request"), dict(head_repository={"full_name": "fork/repo"})):
            self.runs = [dict(self.run, **change)]
            self.assertTrue(self.needed())
        self.runs = []
        self.assertTrue(self.needed())
        for reply in ({}, {"workflow_runs": [None]}):
            self.assertTrue(sender.needed(lambda _: reply, self.repository, self.repo))

    def test_wrong_attempt_missing_or_inconclusive_job_never_grants_skip(self):
        for change in (dict(run_attempt=1), dict(run_id=19), dict(head_sha="a" * 40),
                       dict(conclusion="skipped"), dict(conclusion="cancelled"),
                       dict(status="in_progress"), dict(conclusion="failure")):
            self.jobs = [dict(self.job, **change)]
            self.assertTrue(self.needed())
        for jobs in ([], [self.job, self.job]):
            self.jobs = jobs
            self.assertTrue(self.needed())


if __name__ == "__main__":
    unittest.main()
