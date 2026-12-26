"""Offline scratch lifecycle contract, always under a disposable HOME."""
import json
import os
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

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
                              capture_output=True, check=False, timeout=10)

    def remove(self, slot, *extra):
        return subprocess.run([sys.executable, SCRIPT, "--remove", slot, *extra],
                              env=self.env, text=True, capture_output=True, check=False, timeout=5)

    def running(self, source="""
import os, sys
print(os.environ["LOUISELM_SCRATCH"], flush=True)
sys.stdin.read()
"""):
        process = subprocess.Popen([*self.command, source], env=self.env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait, timeout=10)
        self.addCleanup(process.stdin.close)
        self.assertTrue(select.select([process.stdout], [], [], 10)[0])
        root = Path(process.stdout.readline().strip())
        self.assertEqual(root.parent, self.pool)
        return process, root

    def leftover(self):
        process, root = self.running()
        process.kill()
        process.wait(timeout=5)
        process.stdin.close()
        self.assertTrue(select.select([process.stdout], [], [], 10)[0])
        self.assertEqual(process.stdout.read(), "")
        return root

    def confirmation(self, root):
        result = self.remove(root.name)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("idle", result.stderr)
        self.assertIn(ACTOR, result.stderr)
        self.assertIn("target", result.stderr)
        self.assertIn(f"--remove {root.name} --confirm ", result.stderr)
        self.assertTrue(root.exists())
        return result.stderr.split("--confirm ")[1].split()[0]

    def test_capacity_reports_live_idle_and_legacy_without_eviction(self):
        idle = self.leftover()
        _, live = self.running()
        for index in range(2):
            legacy = self.pool / f"build-oldslot{index}"
            legacy.mkdir(mode=0o700)
            (legacy / "owner.json").write_text(json.dumps(
                {"issue": f"louiselm-old{index}", "session": f"codex/old{index}"}))
            then = time.time() - 2 * 86400
            os.utime(legacy / "owner.json", (then, then))
            (legacy / "output").write_bytes(bytes(16384))
        result = self.invoke("raise AssertionError")
        self.assertEqual(result.returncode, 1)
        self.assertIn("scratch limit", result.stderr)
        self.assertLessEqual(len(result.stderr.splitlines()), 7)
        for root, issue, session, state in (
            (idle, ISSUE, ACTOR, "idle"), (live, ISSUE, ACTOR, "in use"),
            (legacy, "louiselm-old1", "codex/old1", "unknown"),
            (self.pool / "build-oldslot0", "louiselm-old0", "codex/old0", "unknown"),
        ):
            line = next((s for s in result.stderr.splitlines() if root.name in s), "")
            for field in (issue, session, state, "age=", "size="):
                self.assertIn(field, line)
            if state == "unknown":
                self.assertIn("age=2d", line)
                self.assertRegex(line, r"size=[1-9][0-9]+KiB")
            self.assertTrue(root.exists())
        self.assertIn("--remove", result.stderr)
        self.assertIn("maintainer", result.stderr)
        self.assertIn("unknown", self.remove(legacy.name, "--confirm", "yes").stderr)
        self.assertTrue(legacy.exists())
        token = self.confirmation(idle)
        self.assertEqual(self.remove(idle.name, "--confirm", token).returncode, 0)
        self.assertEqual(self.invoke("pass").returncode, 0)
        self.assertEqual(len(list(self.pool.iterdir())), 3)

    def test_wrapper_kill_leaves_child_protected_then_one_idle_slot_removable(self):
        process, root = self.running()
        process.kill()
        process.wait(timeout=5)
        self.assertIn("in use", self.remove(root.name, "--confirm", "yes").stderr)
        self.assertTrue(root.exists())
        process.stdin.close()
        self.assertTrue(select.select([process.stdout], [], [], 10)[0])
        self.assertEqual(process.stdout.read(), "")
        sibling = self.leftover()
        proof = self.evidence / "proof"
        proof.chmod(0o400)
        os.link(proof, root / "target/hardlink")
        (root / "link").symlink_to(self.evidence)
        token = self.confirmation(root)
        for slot in ("..", ".", str(root), "../" + root.name, root.name + "/target", "*"):
            self.assertNotEqual(self.remove(slot, "--confirm", token).returncode, 0)
        self.assertNotEqual(self.remove(root.name, "--confirm", "yes").returncode, 0)
        self.assertTrue(root.exists())
        result = self.remove(root.name, "--confirm", token)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(ACTOR, result.stderr)
        self.assertFalse(root.exists())
        self.assertTrue(sibling.exists())
        self.assertEqual(proof.read_text(), "keep")
        self.assertEqual(proof.stat().st_mode & 0o777, 0o400)

    def test_detached_grandchild_closing_fds_keeps_slot(self):
        for kill in (False, True):
            with self.subTest(kill=kill):
                process, root = self.running("""
import os, subprocess, sys
subprocess.Popen([sys.executable, "-c",
    'import os,sys; print(os.environ["LOUISELM_SCRATCH"], flush=True); sys.stdin.read()'],
    start_new_session=True, close_fds=True)
""")
                if kill:
                    process.kill()
                    process.wait(timeout=5)
                try:
                    self.assertIn("in use", self.remove(root.name, "--confirm", "yes").stderr)
                    self.assertTrue(root.exists())
                finally:
                    process.stdin.close()
                process.wait(timeout=5)
                self.assertTrue(select.select([process.stdout], [], [], 10)[0])
                self.assertEqual(process.stdout.read(), "")
                self.assertEqual(root.exists(), kill)

    def test_names_children_it_still_waits_for(self):
        # No output for hours looked like a hung build when a daemon stayed.
        self.env["LOUISELM_SCRATCH_NOTICE_SECONDS"] = "0.2"
        result = self.invoke("""
import subprocess
subprocess.Popen(["sleep", "1"], start_new_session=True)
raise SystemExit(3)
""")
        self.assertEqual(result.returncode, 3)
        self.assertRegex(result.stderr, r"still waiting for .*sleep \(\d+\)")
        self.assertEqual(result.stderr.count("still waiting"), 1)
        self.assertEqual(list(self.pool.iterdir()), [])

    def test_gradle_starts_no_daemon_and_keeps_caller_options(self):
        self.env["GRADLE_OPTS"] = "-Dfixture=1"
        result = self.invoke('import os; print(os.environ["GRADLE_OPTS"])')
        self.assertEqual(result.stdout.split(), ["-Dfixture=1", "-Dorg.gradle.daemon=false"])

    def test_remove_requires_exactly_one_selection(self):
        first, second = self.leftover(), self.leftover()
        token = self.confirmation(second)
        result = self.remove(first.name, "--remove", second.name, "--confirm", token)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(first.exists() and second.exists())

    def test_remove_refuses_bind_mounts(self):
        if not shutil.which("unshare") or subprocess.run(
                ["unshare", "-Urm", "true"], capture_output=True, check=False).returncode:
            self.skipTest("private mount namespace unavailable")
        root = self.leftover()
        token = self.confirmation(root)
        owner = root / "owner.json"
        for source, target in ((root, root), (owner, owner), (self.evidence, root / "target")):
            with self.subTest(target=target):
                result = subprocess.run(
                    ["unshare", "-Urm", "sh", "-ec",
                     'mount --bind "$1" "$2"; shift 2; exec "$@"', "test", source, target,
                     sys.executable, SCRIPT, "--remove", root.name, "--confirm", token],
                    env=self.env, text=True, capture_output=True, check=False, timeout=10)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("unknown" if target == owner else "scratch mount", result.stderr)
                self.assertTrue((root / "owner.json").is_file())
                self.assertEqual((self.evidence / "proof").read_text(), "keep")

    def test_lost_supervisor_cannot_certify_idle(self):
        process, root = self.running("""
import os, sys
print(os.environ["LOUISELM_SCRATCH"], flush=True)
print(os.getppid(), flush=True)
sys.stdin.read()
""")
        supervisor = int(process.stdout.readline())
        self.assertNotEqual(supervisor, process.pid)
        os.kill(supervisor, signal.SIGKILL)
        self.assertEqual(process.wait(timeout=5), 1)
        self.assertIn("in use", self.remove(root.name, "--confirm", "yes").stderr)
        process.stdin.close()
        self.assertTrue(select.select([process.stdout], [], [], 10)[0])
        self.assertEqual(process.stdout.read(), "")
        self.assertIn("unknown", self.remove(root.name, "--confirm", "yes").stderr)
        self.assertTrue(root.exists())

    def test_owner_damage_does_not_hide_lock_or_hang_refusal(self):
        _, live = self.running()
        for index in range(3):
            (self.pool / str(index)).mkdir()
        owner = live / "owner.json"
        for kind in ("missing", "corrupt", "fifo", "symlink", "oversize"):
            owner.unlink(missing_ok=True)
            if kind == "corrupt":
                owner.write_text("{")
            elif kind == "fifo":
                os.mkfifo(owner)
            elif kind == "symlink":
                owner.symlink_to(self.evidence / "proof")
            elif kind == "oversize":
                owner.write_text("x" * 10000)
            result = self.invoke("raise AssertionError")
            line = next((s for s in result.stderr.splitlines() if live.name in s), "")
            self.assertIn("in use", line)
            self.assertIn("unknown", line)
            self.assertNotIn("idle", line)
            self.assertIn("in use", self.remove(live.name, "--confirm", "yes").stderr)
            self.assertTrue(live.exists())

    def test_large_tree_bounds_size_and_reports_partial_result(self):
        root = self.leftover()
        for index in range(2000):
            (root / "target" / str(index)).touch()
        for index in range(3):
            (self.pool / str(index)).mkdir()
        result = self.invoke("raise AssertionError")
        self.assertIn("size>=", result.stderr)
        self.assertEqual(len(list((root / "target").iterdir())), 2000)

    def test_remove_rejects_replaced_root_and_changed_confirmation(self):
        root = self.leftover()
        token = self.confirmation(root)
        moved = root.rename(self.home / "saved")
        root.symlink_to(moved)
        self.assertNotEqual(self.remove(root.name, "--confirm", token).returncode, 0)
        self.assertTrue(moved.exists())
        root.unlink()
        replacement = self.leftover().rename(root)
        self.assertNotEqual(self.remove(root.name, "--confirm", token).returncode, 0)
        self.assertTrue(replacement.exists())
        (root / "owner.json").write_text(json.dumps({"issue": "other", "session": "other"}))
        self.assertIn("unknown", self.remove(root.name).stderr)
        (root / "owner.json").unlink()
        self.assertIn("unknown", self.remove(root.name, "--confirm", token).stderr)
        self.assertTrue(root.exists())

    def test_repeat_success_and_failure_remove_only_this_build(self):
        for code in (0, 7, 0):
            result = self.invoke(f"""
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
sys.exit({code})
""")
            self.assertEqual(result.returncode, code, result.stderr)
            self.assertEqual(list(self.pool.iterdir()), [])
            self.assertEqual((self.evidence / "proof").read_text(), "keep")

    def test_read_only_views_preserve_exit_and_external_targets(self):
        proof = self.evidence / "proof"
        proof.chmod(0o400)
        self.evidence.chmod(0o500)
        for code in (0, 17):
            with self.subTest(code=code):
                result = self.invoke(f"""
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
code = {code}
if code:
    (root / "tmp").chmod(0)
    root.chmod(0o500)
sys.exit(code)
""")
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(list(self.pool.iterdir()), [])
                self.assertEqual(proof.read_text(), "keep")
                self.assertEqual(proof.stat().st_mode & 0o777, 0o400)
                self.assertEqual(self.evidence.stat().st_mode & 0o777, 0o500)

    def test_cleanup_does_not_follow_cache_links(self):
        external = self.evidence / "nested"
        external.mkdir()
        for name in ("cache", "cache/nested"):
            with self.subTest(name=name):
                result = self.invoke(f"""
from pathlib import Path
import os
link = Path(os.environ["LOUISELM_SCRATCH"]) / {name!r}
if link.exists():
    link.rmdir()
link.symlink_to(Path.home() / ".cache/louiselm-test.other")
""")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(list(self.pool.iterdir()), [])
                self.assertTrue(external.is_dir())

    def test_refuse_mounts(self):
        if not shutil.which("unshare") or subprocess.run(
                ["unshare", "-Urm", "true"], capture_output=True, check=False).returncode:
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
                    env=self.env, text=True, capture_output=True, check=False, timeout=10)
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
                                capture_output=True, text=True, check=False, timeout=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(str(self.home / "missing"), result.stderr)
        self.assertEqual(list(self.pool.iterdir()), [])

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
