"""Offline scratch lifecycle contract, always under a disposable HOME."""
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).with_name("with-scratch").resolve()
ISSUE = "louiselm-test"
ACTOR = "codex/fixture"


class Scratch(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.pool = self.home / ".cache/louiselm-scratch"
        self.evidence = self.home / ".cache/louiselm-test.other"
        self.evidence.mkdir(parents=True)
        (self.evidence / "proof").write_text("keep")
        self.env = dict(os.environ, HOME=temp.name, XDG_CACHE_HOME=str(self.evidence),
                        CARGO_BUILD_BUILD_DIR=str(self.evidence), CARGO_INCREMENTAL="1")
        self.command = [sys.executable, SCRIPT, ISSUE, ACTOR, sys.executable, "-c"]

    def invoke(self, source):
        return subprocess.run([*self.command, source], env=self.env, text=True,
                              capture_output=True, timeout=10)

    def test_repeat_success_and_failure_remove_only_this_build(self):
        for code in (0, 7, 0):
            result = self.invoke("""
from pathlib import Path
import os, sys
root = Path(os.environ["LOUISELM_SCRATCH"])
assert root.stat().st_mode & 0o777 == 0o700
assert os.environ["CARGO_INCREMENTAL"] == "0"
for name in ("TMPDIR", "XDG_CACHE_HOME", "CARGO_TARGET_DIR", "CARGO_BUILD_BUILD_DIR"):
    path = Path(os.environ[name])
    assert path.is_relative_to(root)
    (path / name).write_bytes(bytes(1024 * 1024))
(root / "foreign").symlink_to(Path.home() / ".cache/louiselm-test.other")
sys.exit(%d)
""" % code)
            self.assertEqual(result.returncode, code, result.stderr)
            self.assertEqual(list(self.pool.iterdir()), [])
            self.assertEqual((self.evidence / "proof").read_text(), "keep")

    def test_capacity_includes_abandoned_roots_and_never_evicts(self):
        self.pool.mkdir(mode=0o700)
        for index in range(4):
            (self.pool / str(index)).mkdir()
        result = self.invoke("raise AssertionError")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("scratch limit", result.stderr)
        self.assertEqual(len(list(self.pool.iterdir())), 4)

    def test_concurrent_owner_survives_and_term_reaps_child(self):
        source = """
from pathlib import Path
import os, signal
print(os.environ["LOUISELM_SCRATCH"], flush=True)
signal.pause()
"""
        with subprocess.Popen([*self.command, source], env=self.env, stdout=subprocess.PIPE,
                              text=True) as process:
            try:
                self.assertTrue(select.select([process.stdout], [], [], 10)[0])
                root = Path(process.stdout.readline().strip())
                self.assertEqual(root.parent, self.pool)
                self.assertEqual(json.loads((root / "owner.json").read_text()),
                                 {"issue": ISSUE, "session": ACTOR})
                result = self.invoke("pass")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(root.exists())
            finally:
                process.terminate()
                process.wait(timeout=10)
        self.assertEqual(process.returncode, 128 + signal.SIGTERM)
        self.assertFalse(root.exists())

    def test_missing_command_does_not_consume_capacity(self):
        result = subprocess.run([*self.command[:4], self.home / "missing"], env=self.env,
                                capture_output=True, text=True, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(str(self.home / "missing"), result.stderr)
        self.assertEqual(list(self.pool.iterdir()), [])

    def test_accidental_vm_state_requires_review(self):
        result = self.invoke("""
from pathlib import Path
import os
vm = Path(os.environ["XDG_CACHE_HOME"]) / "louiselm-launcher-vm"
vm.mkdir()
(vm / "run.qcow2").touch()
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("VM state retained", result.stderr)
        self.assertEqual(len(list(self.pool.glob("*/cache/louiselm-launcher-vm/run.qcow2"))), 1)

    def test_refuse_redirected_pool(self):
        self.pool.symlink_to(self.evidence)
        result = self.invoke("raise AssertionError")
        self.assertIn("private directory", result.stderr)
        self.assertEqual(list(self.evidence.iterdir()), [self.evidence / "proof"])

    def test_replaced_root_is_never_cleaned(self):
        result = self.invoke("""
from pathlib import Path
import os
root = Path(os.environ["LOUISELM_SCRATCH"])
root.rename(root.with_suffix(".original"))
root.mkdir()
(root / "other").touch()
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("changed", result.stderr)
        self.assertEqual(len(list(self.pool.glob("*/other"))), 1)


if __name__ == "__main__":
    unittest.main()
