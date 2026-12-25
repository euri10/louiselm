#!/usr/bin/env python3
"""Unprivileged regressions for Admission setup and bounded diagnostics."""

from contextlib import nullcontext
import os
from pathlib import Path
import runpy
import selectors
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest import mock


SCRIPT = Path(__file__).with_name("test-broker-admission.py")
FIXTURE = runpy.run_path(str(SCRIPT))
INSTALLER = runpy.run_path(str(Path(__file__).with_name("install-broker-admission.py")))


class AdmissionDiagnostics(unittest.TestCase):
    def diagnostics_setup(self):
        return ("import runpy, time\n"
                f"diagnostics = runpy.run_path({str(SCRIPT)!r})['diagnostics']\n")

    def probe(self, body):
        result = subprocess.run([sys.executable, "-c", self.diagnostics_setup() + textwrap.dedent(body)],
                                text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def test_phase_flushes_before_waiting_for_input(self):
        script = (self.diagnostics_setup() + "import sys\n"
                  "sys.stderr.reconfigure(line_buffering=False, write_through=False)\n"
                  "with diagnostics() as phase:\n"
                  "    phase('waiting-for-input')\n"
                  "    input()\n")
        child = subprocess.Popen([sys.executable, "-c", script], text=True,
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(child.stderr, selectors.EVENT_READ)
                self.assertTrue(ready.select(timeout=3), "phase buffered until process exit")
            self.assertRegex(child.stderr.readline(), r"\[broker-admission\] \d+\.\d{3}s waiting-for-input")
            stdout, stderr = child.communicate("\n", timeout=3)
            self.assertEqual(child.returncode, 0, stderr)
            self.assertEqual((stdout, stderr), ("", ""))
        finally:
            if child.poll() is None:
                child.kill()
            child.communicate(timeout=3)

    def test_stall_dumps_once_without_payload_or_process_exit(self):
        result = self.probe('''
            with diagnostics(timeout=0.05) as phase:
                secret = "synthetic-private-capability"
                phase("synthetic-wait")
                def stalled():
                    time.sleep(0.2)
                stalled()
            print("still-running")
        ''')
        self.assertRegex(result.stderr, r"\[broker-admission\] \d+\.\d{3}s synthetic-wait")
        self.assertEqual(result.stderr.count("Timeout ("), 1)
        self.assertIn("in stalled", result.stderr)
        self.assertNotIn("synthetic-private-capability", result.stderr + result.stdout)
        self.assertEqual(result.stdout, "still-running\n")

    def test_normal_and_exception_exit_cancel_the_dump(self):
        result = self.probe('''
            for fail in (False, True):
                try:
                    with diagnostics(timeout=0.05) as phase:
                        phase("synthetic-exit")
                        if fail:
                            raise RuntimeError("synthetic-private-error")
                except RuntimeError:
                    pass
                time.sleep(0.1)
        ''')
        self.assertEqual(result.stderr.count("synthetic-exit"), 2)
        self.assertNotIn("Timeout (", result.stderr)
        self.assertNotIn("synthetic-private-error", result.stderr)
        self.assertEqual(result.stdout, "")


class AdmissionSetup(unittest.TestCase):
    def test_setup_enters_component_diagnostics(self):
        case = FIXTURE["LinkedAdmission"]("test_cli_outage_restart_and_read_only_evidence")
        diagnostics = mock.MagicMock()
        with mock.patch.dict(case.setUp.__globals__, {"diagnostics": diagnostics}):
            try:
                case.setUp()
                diagnostics.assert_called_once_with()
                self.assertIs(case.phase, diagnostics.return_value.__enter__.return_value)
            finally:
                case.doCleanups()
        diagnostics.return_value.__exit__.assert_called_once()

    def test_actual_setup_uses_private_mount_without_copying_etc(self):
        case = FIXTURE["LinkedAdmission"]("test_cli_outage_restart_and_read_only_evidence")

        class MountBoundary(Exception):
            pass

        mount = mock.Mock(side_effect=MountBoundary)
        diagnostics = mock.MagicMock()
        forbidden = mock.Mock(side_effect=AssertionError("privileged commands must not run"))
        with tempfile.TemporaryDirectory(prefix="admission-diagnostics-") as temporary:
            with (mock.patch.dict(case.setUp.__globals__, mount_private_etc=mount,
                                  diagnostics=diagnostics, command=forbidden),
                  mock.patch.dict(os.environ, {"LOUISELM_TEST_ADMISSION_BROKER": "/fixture/broker",
                                               "LOUISELM_TEST_SKILLS": "/fixture/skills"}),
                  mock.patch.object(os, "geteuid", return_value=0),
                  mock.patch.object(os, "readlink", side_effect=["private-mount", "host-mount"]),
                  mock.patch.object(tempfile, "TemporaryDirectory", return_value=nullcontext(temporary)),
                  mock.patch.object(shutil, "copytree", side_effect=AssertionError("Admission must not copy /etc"))):
                try:
                    case.setUp()
                    with self.assertRaises(MountBoundary):
                        case.test_cli_outage_restart_and_read_only_evidence()
                finally:
                    case.doCleanups()
            mount.assert_called_once_with(Path(temporary))
            diagnostics.return_value.__enter__.return_value.assert_any_call("mount private /etc")
            forbidden.assert_not_called()


class AdmissionEvidencePlan(unittest.TestCase):
    def setUp(self):
        # The production plan rejects world-writable ancestors such as /tmp.
        temporary = self.enterContext(tempfile.TemporaryDirectory(
            prefix=".admission-plan-", dir=Path.home()))
        self.store = Path(temporary)
        for directory in ("packages", "staging", "trust", "generations", "endorsements", "endorsers"):
            (self.store / directory).mkdir()
        for name in ("provenance.json", "trust/roles.json", "trust/roles.lock", "endorsers/local.json",
                     "endorsers/local.lock", "endorsements/sha256-record.json", "quarantine.json", "private-key"):
            (self.store / name).write_text("fixture")

    def test_withdrawal_evidence_is_shared_but_private_lock_and_keys_are_not(self):
        targets = dict(INSTALLER["plan"](self.store, os.geteuid()))
        for name in ("endorsements", "endorsers"):
            self.assertTrue(targets.get(self.store / name), f"{name} must be shared read-only")
        for name in ("endorsements/sha256-record.json", "endorsers/local.json", "quarantine.json"):
            self.assertIn(self.store / name, targets)
            self.assertFalse(targets[self.store / name])
        self.assertNotIn(self.store / "endorsers/local.lock", targets)
        self.assertNotIn(self.store / "private-key", targets)

    def test_withdrawal_evidence_refuses_symlinks(self):
        record = self.store / "endorsements/sha256-record.json"
        record.unlink()
        record.symlink_to(self.store / "private-key")
        with self.assertRaisesRegex(ValueError, "unexpected evidence inode"):
            INSTALLER["plan"](self.store, os.geteuid())


if __name__ == "__main__":
    unittest.main()
