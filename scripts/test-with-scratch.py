"""Offline scratch lifecycle contract, always under a disposable HOME."""
import json
import os
from pathlib import Path
import select
import shutil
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

    def test_read_only_views_preserve_exit_and_external_targets(self):
        proof = self.evidence / "proof"
        proof.chmod(0o400)
        self.evidence.chmod(0o500)
        for code in (0, 17):
            with self.subTest(code=code):
                result = self.invoke("""
from pathlib import Path
import os, sys
root = Path(os.environ["LOUISELM_SCRATCH"])
view = root / "tmp/store/views/sha256-test"
view.mkdir(parents=True)
external = Path.home() / ".cache/louiselm-test.other"
os.link(external / "proof", view / "hardlink")
(view / "link").symlink_to(external)
(view / "file").touch(mode=0o444)
view.chmod(0o555)
view.parent.chmod(0o500)
code = %d
if code:
    (root / "tmp").chmod(0)
    root.chmod(0o500)
sys.exit(code)
""" % code)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(list(self.pool.iterdir()), [])
                self.assertEqual(proof.read_text(), "keep")
                self.assertEqual(proof.stat().st_mode & 0o777, 0o400)
                self.assertEqual(self.evidence.stat().st_mode & 0o777, 0o500)

    def test_vm_check_does_not_follow_links(self):
        vm = self.evidence / "louiselm-launcher-vm"
        vm.mkdir()
        for name in ("cache", "cache/louiselm-launcher-vm"):
            with self.subTest(name=name):
                result = self.invoke("""
from pathlib import Path
import os
link = Path(os.environ["LOUISELM_SCRATCH"]) / %r
if link.exists():
    link.rmdir()
link.symlink_to(Path.home() / ".cache/louiselm-test.other")
""" % name)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(list(self.pool.iterdir()), [])
                self.assertTrue(vm.is_dir())

    def test_refuse_mounts(self):
        if not shutil.which("unshare") or subprocess.run(
                ["unshare", "-Urm", "true"], capture_output=True).returncode:
            self.skipTest("private mount namespace unavailable")
        mounts = (["--bind", str(self.evidence)], ["-t", "tmpfs", "tmpfs"], [])
        for count, options in enumerate(mounts, 1):
            with self.subTest(options=options):
                source = """
from pathlib import Path
import os, subprocess, sys
if sys.argv[1:]:
    target = Path(os.environ["TMPDIR"]) / "mounted"
    target.mkdir()
    subprocess.run(["mount", *sys.argv[1:], target], check=True)
else:
    # Same inode and device, different mount.
    root = os.environ["LOUISELM_SCRATCH"]
    subprocess.run(["mount", "--bind", root, root], check=True)
"""
                result = subprocess.run(
                    ["unshare", "-Urm", *self.command, source, *options],
                    env=self.env, text=True, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual((self.evidence / "proof").read_text(), "keep")
                self.assertIn("scratch mount", result.stderr)
                self.assertEqual(len(list(self.pool.glob("*/owner.json"))), count)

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
(vm.parent / "other").touch()
vm.mkdir()
(vm / "run.qcow2").touch()
vm.parent.chmod(0o500)
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("VM state retained", result.stderr)
        self.assertEqual(len(list(self.pool.glob("*/cache/louiselm-launcher-vm/run.qcow2"))), 1)
        self.assertEqual(len(list(self.pool.glob("*/cache/other"))), 1)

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
        self.assertEqual(len(list(self.pool.glob("*.original/owner.json"))), 1)

    def test_root_swapped_for_symlink_is_refused(self):
        result = self.invoke("""
from pathlib import Path
import os
root = Path(os.environ["LOUISELM_SCRATCH"])
root.rename(root.with_suffix(".original"))
root.symlink_to(Path.home() / ".cache/louiselm-test.other")
""")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("scratch directory changed", result.stderr)
        self.assertEqual((self.evidence / "proof").read_text(), "keep")
        self.assertEqual(len(list(self.pool.glob("*.original/owner.json"))), 1)


if __name__ == "__main__":
    unittest.main()
