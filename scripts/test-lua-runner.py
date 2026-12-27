#!/usr/bin/env python3
"""Exercise the real Lua test entrypoint with isolated MiniTest fixtures."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts/test-lua"
PASS = '''local T = MiniTest.new_set()
T["waits for a scheduled result"] = function()
  local done = false
  vim.defer_fn(function() done = true end, 25)
  assert(vim.wait(2000, function() return done end, 5), "timer did not fire")
end
T["finishes the next case"] = function()
  vim.fn.writefile({ "completed" }, "completed")
end
return T
'''
FAIL = '''local T = MiniTest.new_set()
T["fails"] = function() MiniTest.expect.equality(4, 5) end
return T
'''


class TestLuaEnvironment(unittest.TestCase):
    def test_long_paths_and_private_umask(self):
        # A long folder wraps in the picker. "new" used to be mistaken for
        # private queue text when it occurred in the checkout path.
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            root = Path(directory) / ("new workspace " + "nested-" * 8) / "plugin"
            root.mkdir(parents=True)
            for name in ("lua", "tests", "scripts", ".deps"):
                (root / name).symlink_to(ROOT / name, target_is_directory=True)

            # A silently truncated Linux socket path must collide with a
            # directory, or two equally truncated endpoints can still connect.
            long_tmp = Path(directory) / ("t" * (106 - len(directory))) / "temp"
            long_tmp.mkdir(parents=True)
            for spec in ("session/recording_store", "phone_control/queue_action",
                         "phone_setup", "ui/attention_exit_command"):
                with self.subTest(spec=spec):
                    # The queue fixture binds a real socket under TMPDIR.
                    temporary = long_tmp if spec == "ui/attention_exit_command" else directory
                    subprocess.run(
                        [RUNNER, f"tests/{spec}_spec.lua"], cwd=root, umask=0o077,
                        env=dict(os.environ, TMPDIR=str(temporary), LOUISELM_TEST_NO_NOTES="1"),
                        stdin=subprocess.DEVNULL, timeout=90, check=True,
                    )


class TestLuaRunner(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="louiselm-test-lua-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "tests").mkdir()
        for name in ("minimal_init.lua", "run.lua"):
            shutil.copyfile(ROOT / "tests" / name, self.root / "tests" / name)
        (self.root / "lua").symlink_to(ROOT / "lua", target_is_directory=True)
        self.env = os.environ.copy()
        self.env["MINI_NVIM_PATH"] = str(Path(self.env.get("MINI_NVIM_PATH", ROOT / ".deps/mini.nvim")).resolve())

    def run_fixture(self, file=None):
        args = [str(RUNNER)]
        if file is not None:
            args.append(file)
        result = subprocess.run(args, cwd=self.root, env=self.env, text=True, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
        output = re.sub(r"\x1b\[[0-9;]*m", "", result.stdout)
        return result.returncode, output

    def test_passing_sibling_cannot_hide_missing_or_broken_cases(self):
        (self.root / "tests/z_spec.lua").write_text(PASS)
        first = self.root / "tests/a_spec.lua"
        for body, diagnostic in (
            ("return MiniTest.new_set()", "Empty spec: tests/a_spec.lua"),
            ("MiniTest.stop()", "Incomplete test: tests/z_spec.lua"),
            ('vim.cmd("qa!")', "exited before the test report"),
            ('vim.schedule(function() error("dropped callback") end)', "dropped callback"),
            ('local done = false; vim.schedule(function() done = true; error("before exit") end)\n'
             'assert(vim.wait(1000, function() return done end)); vim.cmd("qa!")', "before exit"),
        ):
            with self.subTest(body=body):
                first.write_text(body if body.startswith("return") else
                                 f'local T = MiniTest.new_set()\nT.first = function() {body} end\nreturn T\n')
                status, output = self.run_fixture()
                self.assertEqual(status, 1, output)
                self.assertIn(diagnostic, output)

    def test_native_job_refuses_skips_but_ordinary_notes_are_allowed(self):
        name = "tests/fixture_spec.lua"
        path = self.root / name
        path.write_text('local T = MiniTest.new_set()\nT.native = function() MiniTest.skip("missing binary") end\nreturn T')
        self.env.pop("LOUISELM_TEST_NO_NOTES", None)
        self.assertEqual(self.run_fixture(name)[0], 0)
        self.env["LOUISELM_TEST_NO_NOTES"] = "1"
        status, output = self.run_fixture(name)
        self.assertEqual(status, 1, output)
        self.assertIn("missing binary", output)
        path.write_text(PASS)
        self.assertEqual(self.run_fixture(name)[0], 0)

    def test_suite_and_file_report_collection_execution_and_empty_results(self):
        fixture = self.root / "tests/fixture_spec.lua"
        for file in (None, "tests/fixture_spec.lua"):
            for source, expected, diagnostic in (
                ('error("synthetic collection failure")\n', 1, "synthetic collection failure"),
                (FAIL, 1, "Failed expectation for equality"),
                ("return MiniTest.new_set()\n", 1, "No cases to execute"),
                (PASS, 0, "Fails (0) and Notes (0)"),
            ):
                with self.subTest(file=file, diagnostic=diagnostic):
                    fixture.write_text(source)
                    (self.root / "completed").unlink(missing_ok=True)
                    status, output = self.run_fixture(file)
                    self.assertEqual(status, expected, output)
                    self.assertIn(diagnostic, output)
                    if source == PASS:
                        self.assertIn("Total number of cases: 2", output)
                        self.assertEqual((self.root / "completed").read_text(), "completed\n")

    def test_focused_file_ignores_other_files_and_preserves_path(self):
        (self.root / "tests/broken_spec.lua").write_text('error("must not be collected")\n')
        focused = "tests/focus 'quoted'_spec.lua"
        (self.root / focused).write_text(PASS)
        status, output = self.run_fixture(focused)
        self.assertEqual(status, 0, output)
        self.assertIn("Total number of cases: 2", output)
        self.assertIn("Fails (0) and Notes (0)", output)
        self.assertNotIn("must not be collected", output)
        self.assertTrue((self.root / "completed").is_file())

    def test_empty_argument_cannot_run_the_whole_suite(self):
        (self.root / "tests/fixture_spec.lua").write_text(PASS)
        status, output = self.run_fixture("")
        self.assertEqual(status, 2, output)
        self.assertFalse((self.root / "completed").exists())


if __name__ == "__main__":
    unittest.main()
