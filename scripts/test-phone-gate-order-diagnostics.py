"""Offline failures of the native phone ordering harness."""

import os
import runpy
import select
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("test-phone-gate-order.py")
GATE = runpy.run_path(str(SCRIPT))


class GateDiagnostics(unittest.TestCase):
    def test_missing_verifier_fails_before_startup(self):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                [sys.executable, SCRIPT],
                env={"PATH": os.environ["PATH"], "LOUISELM_TEST_CAPTURE": directory + "/absent"},
                capture_output=True, timeout=5, text=True, check=False,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("louiselm-capture is required", result.stderr)

    def test_owner_exit_and_stalled_receiver_are_distinct(self):
        # Keep a partial reply open even after the owner has exited.
        with subprocess.Popen(["cat"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as server:
            server.stdin.write(b"GATE ")
            server.stdin.flush()
            self.assertTrue(select.select([server.stdout], [], [], 5)[0])
            with subprocess.Popen(["false"]) as owner:
                self.assertEqual(owner.wait(timeout=5), 1)
                with self.assertRaisesRegex(RuntimeError, "owner exited before GATE"):
                    GATE["line"](server, "GATE", 1, owner)
            with subprocess.Popen(["cat"], stdin=subprocess.PIPE) as owner, self.assertRaisesRegex(
                RuntimeError, "timed out waiting for GATE"
            ):
                GATE["line"](server, "GATE", 0.1, owner)

    def test_evidence_keeps_only_bounded_locations_and_milestones(self):
        with tempfile.TemporaryDirectory() as directory, subprocess.Popen(["false"]) as owner:
            owner.wait(timeout=5)
            Path(directory, "owner.log").write_text("private phone_gate_process.lua:47\n" * 1000)
            Path(directory, "trace.log").write_text("private (DELAYED)\n")
            Path(directory, "result.json").write_text("private")
            evidence = GATE["evidence"](directory, None, owner)
            self.assertIn("owner=exit 1", evidence)
            self.assertIn("47", evidence)
            self.assertIn("delayed=True, result=True", evidence)
            self.assertNotIn("private", evidence)
            self.assertLess(len(evidence), 256)


if __name__ == "__main__":
    unittest.main()
