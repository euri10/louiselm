#!/usr/bin/env python3
"""Offline Capture installer, package and immutable-upload boundary tests."""

import copy
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest
import sys

sys.dont_write_bytecode = True
import capture_release as release


class CaptureInstaller(unittest.TestCase):
    def test_locked_build_must_succeed_before_install_or_reload(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        installer = root / "scripts/install-capture-service"
        installer.parent.mkdir()
        shutil.copy(Path(__file__).with_name(installer.name), installer)
        manifest = root / "capture-service/Cargo.toml"
        binary = manifest.parent / "target/release/louiselm-capture"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"previous build")

        # Only the mock tools and dirname are on PATH.
        (root / "dirname").symlink_to(shutil.which("dirname"))
        for name, body in {
            "cargo": 'printf "%s\\n" "$@" >> "$LOG"\nexit "$BUILD_STATUS"',
            "install": 'echo install >> "$LOG"',
            "systemctl": 'echo "systemctl $*" >> "$LOG"',
        }.items():
            tool = root / name
            tool.write_text("#!/bin/sh\n" + body + "\n")
            tool.chmod(0o755)

        for status in (42, 0):
            with self.subTest(build_status=status):
                log = root / f"calls-{status}"
                home = root / f"home-{status}"
                home.mkdir()
                result = subprocess.run([installer], cwd=root, text=True, capture_output=True,
                                        env=dict(PATH=str(root), HOME=str(home), LOG=str(log),
                                                 BUILD_STATUS=str(status)))
                self.assertEqual(result.returncode, status, result.stderr)
                calls = log.read_text().splitlines()
                build = ["build", "--release", "--locked", "--manifest-path", str(manifest)]
                if status:
                    self.assertEqual(calls, build)
                    self.assertEqual(list(home.iterdir()), [])
                else:
                    self.assertEqual(calls[:len(build)], build)
                    self.assertIn("install", calls[len(build):])
                    self.assertEqual(calls[-1], "systemctl --user daemon-reload")


class CaptureAssets(unittest.TestCase):
    def test_archive_identity_integrity_and_retry_are_exact(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "binary"
            binary.write_bytes(b"fixture binary bytes")
            metadata = dict(component="capture", version="0.2.0", interfaces=dict(capture=1, run=1, attention=1, receiver=1))
            files = release.package(binary, root / "output", "a" * 40, "0.2.0", metadata, "1.97.1")
            original = {path.name: path.read_bytes() for path in files}
            release.package(binary, root / "output", "a" * 40, "0.2.0", metadata, "1.97.1")
            self.assertEqual(original, {path.name: path.read_bytes() for path in files})
            with tarfile.open(files[0]) as archive:
                self.assertEqual(archive.getnames(), ["louiselm-capture", "metadata.json"])
                self.assertEqual(archive.extractfile("louiselm-capture").read(), binary.read_bytes())
                record = json.load(archive.extractfile("metadata.json"))
                self.assertEqual(record["source_commit"], "a" * 40)
                self.assertEqual(record["rust"], "1.97.1")
                self.assertEqual(record["binary_sha256"], hashlib.sha256(binary.read_bytes()).hexdigest())
            draft = dict(id=7, tag_name="capture-v0.2.0", draft=True, assets=[])
            writes = []

            def upload(repo, tag, path):
                writes.append(path.name)
                draft["assets"].append(dict(name=path.name, state="uploaded", digest="sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()))

            release.upload_missing("fixture/repo", draft, files, lambda _: draft, upload)
            self.assertEqual(len(writes), 3)
            draft["draft"] = False
            release.upload_missing("fixture/repo", draft, files, lambda _: draft, upload)
            self.assertEqual(len(writes), 3)
            for mutation in ("digest", "extra", "missing", "state"):
                damaged = copy.deepcopy(draft)
                if mutation == "digest": damaged["assets"][0]["digest"] = "sha256:wrong"
                if mutation == "extra": damaged["assets"].append(dict(name="surprise"))
                if mutation == "missing": damaged["assets"].pop()
                if mutation == "state": damaged["assets"][0]["state"] = "starter"
                with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                    release.upload_missing("fixture/repo", damaged, files, lambda _: damaged, upload)
                self.assertEqual(len(writes), 3)
            with self.assertRaisesRegex(ValueError, "wrong identity"):
                release.package(binary, root / "rejected", "a" * 40, "0.3.0", metadata, "1.97.1")
            self.assertFalse((root / "rejected").exists())

    def test_toolchain_is_the_exact_release_pinned_by_the_source(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            pin = root / "rust-toolchain.toml"
            pin.write_text('[toolchain]\nchannel = "1.98.0"\n')
            self.assertEqual(release.pinned_toolchain(root), "1.98.0")
            for channel in ("stable", "1.98", "nightly-2026-10-01"):
                pin.write_text(f'[toolchain]\nchannel = "{channel}"\n')
                with self.subTest(channel=channel), self.assertRaisesRegex(ValueError, "exact stable release"):
                    release.pinned_toolchain(root)


if __name__ == "__main__":
    unittest.main()
