"""Offline invocation regressions. Real Cargo, disposable local stand-ins for Capture and Gradle."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import phone_run_gate as gate


CLASS = "dev.louiselm.capture.PhoneRunLiveEndToEndTest"
REPORT = f"""<testsuite name="{CLASS}" tests="2" failures="0" errors="0" skipped="0">
<testcase classname="{CLASS}" name="opensARealRunAndItsExactHeadlessSessionOverPinnedHttps"/>
<testcase classname="{CLASS}" name="opensAndPagesSavedAttentionOverPinnedHttps"/>
</testsuite>"""

# Both executables embed the revision. The same test name succeeds on either revision.
LIB = r"""
mod phone_control { mod http { mod run_e2e {
    #[test]
    #[ignore]
    fn real_run_owner_and_session_reach_phone() {
        use std::{env, fs, path::PathBuf, process::Command};
        let root = PathBuf::from(env::var_os("LOUISELM_TEST_REPO").unwrap());
        assert_eq!(root.join("capture-service"), env::current_dir().unwrap());
        assert_eq!(env::var("LOUISELM_TEST_ANDROID").unwrap(), "1");
        let cli = Command::new(env::var_os("LOUISELM_TEST_CAPTURE").unwrap()).output().unwrap();
        assert!(cli.status.success());
        fs::write(root.join("ran"), [include_bytes!("tag").as_slice(), &cli.stdout].concat()).unwrap();
        let out = root.join("android/app/build/test-results/testDebugUnitTest");
        fs::create_dir_all(&out).unwrap();
        fs::copy(root.join("report"), out.join("TEST-dev.louiselm.capture.PhoneRunLiveEndToEndTest.xml")).unwrap();
    }
}}}
"""


class PhoneRunGate(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name).resolve()
        target = str(self.work / "ambient")
        self.env = dict(os.environ, CARGO_TARGET_DIR=target, CARGO_BUILD_BUILD_DIR=target,
                        LOUISELM_TEST_REPO="wrong", LOUISELM_TEST_CAPTURE="wrong",
                        LOUISELM_TEST_ANDROID="0")

    def snapshot(self, name, tag):
        root = self.work / name
        src = root / "capture-service/src"
        src.mkdir(parents=True)
        (src.parent / "Cargo.toml").write_text(
            '[package]\nname="louiselm-capture"\nversion="0.1.0"\nedition="2024"\n')
        (src / "main.rs").write_text('fn main() { print!("{}", include_str!("tag")); }')
        (src / "lib.rs").write_text(LIB)
        (src / "tag").write_text(tag)
        (root / "report").write_text(REPORT)
        subprocess.run(["cargo", "generate-lockfile", "--offline"], cwd=src.parent,
                       env=self.env, check=True)
        for path in root.rglob("*"):
            os.utime(path, (1600000000, 1600000000))
        return root

    def invoke(self, root):
        return subprocess.run([sys.executable, gate.__file__, root], env=self.env,
                              text=True, capture_output=True)

    def test_same_name_across_roots_and_in_place(self):
        for name, tag in [("a", "old"), ("b", "new"), ("a", "now")]:
            with self.subTest(root=name, tag=tag):
                root = self.snapshot(name, tag)
                result = self.invoke(root)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((root / "ran").read_text(), tag * 2)
                root.rename(self.work / tag)
        self.assertFalse((self.work / "ambient").exists())

    def test_missing_exact_test(self):
        root = self.snapshot("missing", "new")
        (root / "capture-service/src/lib.rs").write_text("")
        result = self.invoke(root)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("listing", result.stderr)
        self.assertFalse((root / "ran").exists())

    def test_zero_executed(self):
        with self.assertRaisesRegex(ValueError, "result"):
            gate.check_result(
                "running 0 tests\n\ntest result: ok. 0 passed; 0 failed; 0 ignored; "
                "0 measured; 284 filtered out; finished in 0.00s\n")

    def test_wrong_name_or_count(self):
        for name, count in [("other", 1), (gate.TEST, 0), (gate.TEST, 2)]:
            with self.subTest(name=name, count=count), self.assertRaisesRegex(ValueError, "result"):
                gate.check_result(
                    f"running 1 test\ntest {name} ... ok\n\ntest result: ok. {count} passed; "
                    "0 failed; 0 ignored; 0 measured; 284 filtered out; finished in 0.00s\n")

    def test_previous_report(self):
        root = self.snapshot("dirty", "new")
        out = root / "android/app/build/test-results/testDebugUnitTest"
        out.mkdir(parents=True)
        (out / f"TEST-{CLASS}.xml").write_text(REPORT)
        result = self.invoke(root)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("app/build", result.stderr)
        self.assertFalse((root / "ran").exists())

    def test_wrong_methods_or_hidden_skip(self):
        for xml in (REPORT.replace("opensARealRun", "other"), REPORT.replace("/>", "><skipped/></testcase>")):
            with self.subTest(xml=xml), self.assertRaisesRegex(ValueError, "JVM"):
                gate.check_xml(xml)


if __name__ == "__main__":
    unittest.main()
