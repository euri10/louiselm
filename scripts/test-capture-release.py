#!/usr/bin/env python3
"""Offline Capture installer, package and immutable-upload boundary tests."""

import copy
import hashlib
import io
import json
import os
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
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="capture test ")))
        self.installer = self.root / "scripts/install-capture-service"
        self.installer.parent.mkdir()
        shutil.copy(Path(__file__).with_name(self.installer.name), self.installer)
        self.contrib = self.root / "capture-service/contrib/systemd"
        shutil.copytree(Path(__file__).resolve().parents[1] / "capture-service/contrib/systemd",
                        self.contrib)
        self.home = self.root / "home"
        self.home.mkdir()
        self.program = self.home / ".local/bin/louiselm-capture"
        self.unit = self.home / ".config/systemd/user/louiselm-capture.service"
        self.settings = self.home / ".config/louiselm/capture.env"
        self.tools = self.root / "tools"
        self.tools.mkdir()
        self.log = self.root / "calls"
        self.log.touch()
        self.assets = self.root / "assets"
        self.temp = self.root / "tmp"
        self.temp.mkdir()
        # Isolate all commands, including Cargo, the network and the user manager.
        for tool in "dirname mkdir mktemp rm ln mv cp cmp sha256sum tar gzip jq chmod".split():
            (self.tools / tool).symlink_to(shutil.which(tool))
        self.stub("install", f'echo install >> "$LOG"\nexec {shutil.which("install")} "$@"')
        self.stub("systemctl", 'echo "systemctl $*" >> "$LOG"\nexit "${RELOAD_STATUS:-0}"')
        self.stub("uname", 'case $1 in -s) echo "${OS:-Linux}";; -m) echo "${ARCH:-x86_64}";; esac')
        self.stub("getconf", 'test "$1" = GNU_LIBC_VERSION && echo "${LIBC:-glibc 2.39}"')
        self.stub("curl", """echo "curl $*" >> "$LOG"
for url do :; done
cp "$ASSETS/${url##*/}" .
""")

    def stub(self, name, body):
        tool = self.tools / name
        tool.write_text("#!/bin/sh\n" + body + "\n")
        tool.chmod(0o755)

    def invoke(self, *args, stdout=subprocess.PIPE, **env):
        self.log.write_text("")
        result = subprocess.run([self.installer, *args], cwd=self.root, text=True,
                                stdout=stdout, stderr=subprocess.PIPE,
                                env=dict(PATH=str(self.tools), HOME=str(self.home), LOG=str(self.log),
                                         TMPDIR=str(self.temp), ASSETS=str(self.assets), **env))
        self.calls = self.log.read_text().splitlines()
        self.assertEqual(list(self.temp.iterdir()), [])
        return result

    def test_locked_build_must_succeed_before_install_or_reload(self):
        manifest = self.root / "capture-service/Cargo.toml"
        binary = manifest.parent / "target/release/louiselm-capture"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"previous build")
        self.stub("cargo", 'printf "%s\\n" "$@" >> "$LOG"\nexit "$BUILD_STATUS"')
        build = ["build", "--release", "--locked", "--manifest-path", str(manifest)]
        result = self.invoke(BUILD_STATUS="42")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.calls, build)
        self.assertEqual(list(self.home.iterdir()), [])

        binary.write_bytes(b"locked build")
        result = self.invoke(BUILD_STATUS="0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls[:len(build)], build)
        self.assertIn("install", self.calls[len(build):])
        self.assertEqual(self.calls[-1], "systemctl --user daemon-reload")
        self.assertEqual(self.program.read_bytes(), binary.read_bytes())

    def package(self, version="0.3.0", attention=3):
        identity = dict(component="capture", version="0.3.0",
                        interfaces=dict(capture=1, attention=3, receiver=2))
        runtime = copy.deepcopy(identity)
        runtime["interfaces"]["attention"] = attention
        binary = self.root / "fixture"
        binary.write_text(f"""#!/bin/sh
case "$1" in
    --version) echo 'louiselm-capture {version}' ;;
    metadata) echo '{json.dumps(runtime)}' ;;
    *) exit 1 ;;
esac
""")
        return release.package(binary, self.assets, "a" * 40, "0.3.0", identity, "1.97.1")

    def test_release_and_repeat_without_cargo(self):
        files = self.package()
        for attempt in range(2):
            result = self.invoke("--release", "0.3.0")
            self.assertEqual(result.returncode, 0, result.stderr)
            downloads = [call for call in self.calls if call.startswith("curl ")]
            url = "https://github.com/euri10/louiselm/releases/download/capture-v0.3.0"
            self.assertEqual([call.split()[-1] for call in downloads],
                             [f"{url}/{file.name}" for file in files])
            for call in downloads:
                self.assertIn("--proto =https", call)
                self.assertIn("--proto-redir =https", call)
            self.assertEqual([c for c in self.calls if c.startswith("systemctl")],
                             ["systemctl --user daemon-reload"])
            self.assertIn("enable --now", result.stdout)
            self.assertIn("restart", result.stdout)
            self.assertEqual(self.program.read_bytes(), (self.root / "fixture").read_bytes())
            self.assertEqual(self.unit.read_bytes(), (self.contrib / self.unit.name).read_bytes())
            example = (self.contrib / "capture.env.example").read_bytes()
            self.assertEqual(self.settings.read_bytes(), b"edited" if attempt else example)
            for path, mode in [(self.program, 0o755), (self.unit, 0o644), (self.settings, 0o600)]:
                self.assertEqual(path.stat().st_mode & 0o777, mode)
            self.settings.write_bytes(b"edited")

    def seed_install(self):
        for path in (self.program, self.unit, self.settings):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"old {path.name}")

    def refused(self, message, *args, **env):
        def snapshot():
            return {p: (p.stat().st_ino, p.stat().st_mode, p.read_bytes())
                    for p in self.home.rglob("*") if p.is_file()}

        before = snapshot()
        result = self.invoke(*(args or ("--release", "0.3.0")), **env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)
        self.assertEqual(snapshot(), before)
        if not env.get("RELOAD_STATUS"):
            self.assertFalse(any(c.startswith("systemctl") for c in self.calls))

    def test_invalid_requests_system_and_missing_tool(self):
        self.seed_install()
        for args in [("--release",), ("--release", "latest"), ("--release", "../0.3.0"),
                     ("--release", "0.3.0", "extra"), ("--other", "0.3.0")]:
            with self.subTest(args=args):
                self.refused("Usage", *args)
                self.assertEqual(self.calls, [])
        for env in [dict(OS="Darwin"), dict(ARCH="aarch64"), dict(LIBC="glibc 2.38"),
                    dict(LIBC="musl 1.2")]:
            with self.subTest(env=env):
                self.refused("Linux x86-64" if "LIBC" not in env else "glibc 2.39", **env)
                self.assertEqual(self.calls, [])
        (self.tools / "curl").unlink()
        self.refused("curl")

    def test_incomplete_or_corrupt_release(self):
        self.seed_install()
        for path in self.package():
            self.package()
            path.unlink()
            self.refused(path.name)
        archive, record, sums = self.package()
        archive.write_bytes(b"damaged")
        self.refused("checksum")
        self.package()
        record.write_bytes(b"damaged")
        self.refused("checksum")
        self.package()
        sums.write_bytes(sums.read_bytes().splitlines(keepends=True)[0])
        self.refused("checksum")

    def test_wrong_version_and_runtime_metadata(self):
        self.seed_install()
        self.package(version="0.2.1")
        self.refused("version")
        self.package(attention=2)
        self.refused("metadata")

    def test_inconsistent_archive_with_valid_checksums(self):
        self.seed_install()
        for damage in ("archive", "metadata", "target", "digest"):
            with self.subTest(damage=damage):
                archive, record, sums = self.package()
                identity = json.loads(record.read_bytes())
                if damage == "target":
                    identity["target"] = "aarch64-unknown-linux-gnu"
                if damage == "digest":
                    identity["binary_sha256"] = "0" * 64
                record.write_text(json.dumps(identity))
                with tarfile.open(archive, "w:gz") as bundle:
                    bundle.add(self.root / "fixture", "louiselm-capture")
                    data = b"{}" if damage == "metadata" else record.read_bytes()
                    info = tarfile.TarInfo("metadata.json")
                    info.size = len(data)
                    bundle.addfile(info, io.BytesIO(data))
                    if damage == "archive":
                        bundle.add(self.root / "fixture", "../unexpected")
                sums.write_text("".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n"
                                        for p in (archive, record)))
                self.refused("archive" if damage == "archive" else "metadata")
                self.assertFalse((self.temp / "unexpected").exists())

    def test_interrupted_after_program_replacement(self):
        self.seed_install()
        self.settings.unlink()
        self.package()
        (self.tools / "mv").unlink()
        self.stub("mv", f"""{shutil.which("mv")} "$@" || exit 1
case "$2" in
    */new) echo 'interrupted' >&2; kill -TERM "$PPID" ;;
esac
""")
        self.refused("interrupted")

    def test_closed_output_pipe_after_reload(self):
        self.seed_install()
        self.package()
        reader, writer = os.pipe()
        os.close(reader)
        with os.fdopen(writer, "wb") as output:
            result = self.invoke("--release", "0.3.0", stdout=output)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls[-1], "systemctl --user daemon-reload")
        for path in (self.program, self.unit, self.settings):
            self.assertEqual(path.read_text(), f"old {path.name}")

    def test_source_reload_failure_keeps_the_old_install(self):
        self.seed_install()
        binary = self.root / "capture-service/target/release/louiselm-capture"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"new build")
        self.stub("cargo", "exit 0")
        result = self.invoke(RELOAD_STATUS="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.program.read_text(), f"old {self.program.name}")
        self.assertIn("daemon-reload", result.stderr)

    def test_install_or_reload_failure_rolls_back(self):
        self.package()
        self.refused("daemon-reload", RELOAD_STATUS="1")
        self.seed_install()
        self.settings.parent.chmod(0o700)
        self.refused("daemon-reload", RELOAD_STATUS="1")
        self.assertEqual(self.settings.parent.stat().st_mode & 0o777, 0o700)
        (self.contrib / self.unit.name).unlink()
        self.refused(self.unit.name)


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
