"""Exercise the pinned br against a disposable Git index and a fresh clone."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

JSONL = ".beads/issues.jsonl"
HISTORY = ".beads/issues.history.jsonl"


class BeadsSync(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith(("GIT_", "BEADS_", "BD_", "BR_"))}
        self.env.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
        self.git("init", "-q", "--initial-branch=main")

    def tearDown(self):
        self.directory.cleanup()

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, env=self.env, check=True,
                              capture_output=True, text=True).stdout

    def test_native_br_replays_only_selected_history_in_a_fresh_clone(self):
        executable = os.environ.get("LOUISELM_TEST_BR", "br")
        actor = os.environ["LOUISELM_TEST_BR_ACTOR"]

        def br(root, *args, refusal=None, author=actor):
            env = dict(self.env, BEADS_DIR=str(root / ".beads"), BEADS_DB=str(root / ".beads/beads.db"),
                       BEADS_JSONL=str(root / JSONL), BEADS_CACHE_DIR=str(root / ".beads"), RUST_LOG="error")
            result = subprocess.run([executable, *args, "--actor", author, "--json"], cwd=root,
                                    env=env, capture_output=True, text=True, timeout=30)
            if refusal:
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(refusal, result.stdout + result.stderr)
                return
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return json.loads(result.stdout)

        br(self.root, "init", "--prefix", "fixture")
        (self.root / ".beads/policy.yaml").write_text(
            "workflow:\n  strict: true\n  gates:\n    'open -> closed':\n      require_all: [qa]\n")
        first = br(self.root, "create", "baseline-a")["id"]
        second = br(self.root, "create", "baseline-b", "--assignee", "worker")["id"]
        br(self.root, "sync", "--flush-only")
        self.git("add", ".beads/policy.yaml")
        br(self.root, "sync", "--stage", first, second)
        br(self.root, "sync", "--check")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "native baseline")

        br(self.root, "update", first, "--title", "other-native-session", author="fixture/other")
        br(self.root, "update", second, "--title", "selected-native-session é 🦀")
        br(self.root, "gate", "report", second, "--gate", "qa", "--provider", "fixture",
           "--status", "pass", "--to", "closed")
        br(self.root, "gate", "report", first, "--gate", "qa", "--provider", "fixture",
           "--status", "fail", "--to", "closed", author="fixture/other")
        br(self.root, "close", second, "--reason", "native replay fixture")
        expected = br(self.root, "gate", "list", second)["history"]
        self.assertEqual([row["gate"] for row in expected], ["qa"])
        br(self.root, "sync", "--flush-only")

        before = [(self.root / name).read_bytes() for name in (JSONL, HISTORY)]
        index = self.git("write-tree")
        br(self.root, "sync", "--stage", first, "fixture-missing", refusal="fixture-missing is absent")
        self.assertEqual(self.git("write-tree"), index)
        br(self.root, "sync", "--stage", second)
        br(self.root, "sync", "--check")
        self.assertEqual(before, [(self.root / name).read_bytes() for name in (JSONL, HISTORY)])
        self.assertEqual(set(self.git("diff", "--name-only").splitlines()), {JSONL, HISTORY})
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "selected pair")
        br(self.root, "sync", "--check", "HEAD")

        clone = self.root / "clone"
        self.git("clone", "--quiet", "--no-hardlinks", str(self.root), str(clone))
        br(clone, "init", "--prefix", "fixture")
        br(clone, "sync", "--import-only")
        self.assertEqual(br(clone, "show", first)[0]["title"], "baseline-a")
        self.assertEqual(br(clone, "show", second)[0]["title"], "selected-native-session é 🦀")
        self.assertEqual(br(clone, "show", second)[0]["closed_by"], actor)
        self.assertNotIn("other-native-session", json.dumps(br(clone, "audit", "log", first)))
        self.assertIn("selected-native-session", json.dumps(br(clone, "audit", "log", second)))
        self.assertEqual(br(clone, "gate", "list", first)["history"], [])
        self.assertEqual(br(clone, "gate", "list", second)["history"], expected)


if __name__ == "__main__":
    unittest.main()
