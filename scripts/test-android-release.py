#!/usr/bin/env python3
"""Offline Android identity, exposure and key-handling tests.

With --apk, also check that real release build and sign it with throwaway keys.
"""

import base64
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
import android_release as release

ROOT = Path(__file__).resolve().parent.parent
REAL_APK = None


def manifest(version="0.2.0", application='android:allowBackup="false" android:usesCleartextTraffic="false"', extra="",
             root="", package=release.PACKAGE):
    items = []
    for name, (kind, *guards) in release.EXPORTED.items():
        guard = f' android:permission="{guards[0]}"' if guards else ""
        items.append(f'<{kind} android:name="{name}" android:exported="true"{guard}/>')
    items.append('<activity android:name="private.Screen" android:exported="false"/>')
    return (f'<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{package}" {root} '
            f'android:versionName="{version}" android:versionCode="{release.version_code(version)}">'
            f'<uses-sdk android:minSdkVersion="30" android:targetSdkVersion="37"/>'
            f'<application {application}>{"".join(items)}{extra}</application></manifest>')


class Identity(unittest.TestCase):
    def test_version_codes_always_rise(self):
        versions = ["0.0.0", "0.0.1", "0.0.999", "0.1.0", "0.1.1", "0.2.0", "0.10.0", "0.999.999", "1.0.0", "1.0.1", "2.0.0", "999.999.999"]
        codes = [release.version_code(version) for version in versions]
        self.assertEqual(codes, sorted(set(codes)))
        self.assertGreaterEqual(codes[0], 1)
        self.assertLess(codes[-1], 2_100_000_000)  # Android's documented limit.
        for bad in ("0.1", "0.1.1000", "01.1.1", "0.1.0-qa", "v0.1.0", ""):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                release.version_code(bad)

    def test_gradle_reads_the_same_version_file(self):
        gradle = (ROOT / "android/app/build.gradle.kts").read_text()
        self.assertIn('file("VERSION")', gradle)
        self.assertIn("(major.toInt() * 1000 + minor.toInt()) * 1000 + patch.toInt() + 1", gradle)
        manifest_version = json.loads((ROOT / ".release-please-manifest.json").read_text())["android"]
        self.assertEqual((ROOT / "android/VERSION").read_text().strip(), manifest_version)

    def test_app_and_receiver_in_one_commit_speak_the_same_interface(self):
        app = (ROOT / "android/app/src/main/java/dev/louiselm/capture/PinnedHttps.kt").read_text()
        receiver = (ROOT / "capture-service/src/compatibility.rs").read_text()
        self.assertEqual(re.findall(r"RECEIVER_INTERFACE = (\d+)$", app, re.M), re.findall(r"^ +receiver: (\d+),$", receiver, re.M))

    def test_only_the_reviewed_release_identity_and_components_pass(self):
        self.assertEqual(release.check_manifest(manifest(), "0.2.0"), 30)
        safe = 'android:allowBackup="false" android:usesCleartextTraffic="false"'
        cases = {
            "version": [dict(version="0.2.1")],
            "package ID": [dict(package="dev.louiselm.capture.qa")],
            "shares": [dict(root='android:sharedUserId="x"')],
            "debug or test": [dict(application=safe + ' android:debuggable="true"'),
                              dict(application=safe + ' android:testOnly="true"')],
            "backup and cleartext": [dict(application='android:usesCleartextTraffic="false"'),
                                     dict(application='android:allowBackup="false"')],
            "unreviewed.*new.Thing": [
                dict(extra='<provider android:name="new.Thing" android:exported="true"/>'),
                dict(extra='<service android:name="new.Thing"><intent-filter/></service>'),
                dict(extra='<activity-alias android:name="new.Thing" android:exported="true" android:permission="x"/>'),
            ],
        }
        for message, changes in cases.items():
            for change in changes:
                with self.subTest(change=change), self.assertRaisesRegex(ValueError, message):
                    release.check_manifest(manifest(**change), "0.2.0")
        guard = 'android:permission="android.permission.BIND_JOB_SERVICE"'
        self.assertIn(guard, manifest())
        with self.assertRaisesRegex(ValueError, "SystemJobService"):
            release.check_manifest(manifest().replace(guard, ""), "0.2.0")


class Key(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_missing_certificate_or_key_stops_with_the_next_step(self):
        with self.assertRaisesRegex(ValueError, "run scripts/android-signing-key"):
            release.certificate(self.root)
        (self.root / "android").mkdir()
        (self.root / release.CERTIFICATE).write_text("AB\n")
        with self.assertRaisesRegex(ValueError, "one SHA-256"):
            release.certificate(self.root)
        for key in ({}, dict(ANDROID_KEYSTORE_BASE64="eA==", ANDROID_KEYSTORE_PASSWORD="")):
            with patch.object(release.subprocess, "run") as run, self.assertRaisesRegex(ValueError, "run scripts/android-signing-key"):
                release.sign("in.apk", "out.apk", "a" * 64, key)
            run.assert_not_called()

    def test_key_leaves_the_environment_before_any_command(self):
        environment = dict(PATH="x", ANDROID_KEYSTORE_BASE64="eA==", ANDROID_KEYSTORE_PASSWORD="fixture")
        self.assertEqual(release.take_key(environment), dict(ANDROID_KEYSTORE_BASE64="eA==", ANDROID_KEYSTORE_PASSWORD="fixture"))
        self.assertEqual(environment, dict(PATH="x"))

    def test_package_records_the_exact_file(self):
        apk = self.root / "signed.apk"
        apk.write_bytes(b"fixture")
        files = release.package(apk, self.root, "a" * 40, "0.2.0", 30, "b" * 64)
        self.assertEqual([path.name for path in files], ["louiselm-android-0.2.0" + suffix for suffix in (".apk", ".json", ".sha256")])
        record = json.loads(files[1].read_text())
        self.assertEqual((record["version"], record["version_code"], record["source_commit"], record["certificate_sha256"]),
                         ("0.2.0", 2001, "a" * 40, "b" * 64))
        subprocess.run(["sha256sum", "--check", "--quiet", files[2].name], cwd=self.root, check=True)
        before = [path.read_bytes() for path in files]
        self.assertEqual([path.read_bytes() for path in release.package(files[0], self.root, "a" * 40, "0.2.0", 30, "b" * 64)], before)


@unittest.skipUnless(shutil.which("keytool") and shutil.which("jq"), "needs keytool and jq")
class KeyScript(unittest.TestCase):
    """Run the maintainer's script with a fake gh. No request leaves this machine."""

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        project = self.root / "project"
        (project / "scripts").mkdir(parents=True)
        (project / "android").mkdir()
        self.script = shutil.copy(ROOT / "scripts/android-signing-key", project / "scripts")
        self.certificate = project / release.CERTIFICATE
        self.folder = self.root / "key"
        (self.root / "bin").mkdir()
        (self.root / "secrets").mkdir()
        fake = self.root / "bin/gh"
        fake.write_text('''#!/bin/sh
echo "$*" >> "$FAKE/calls"
case "$*" in
  "auth status") ;;
  *permissions.admin*) echo true ;;
  "api user "*) echo 7 ;;
  "secret set "*) [ -z "$FAIL_SECRET" ] || exit 1; cat > "$FAKE/secrets/$3" ;;
  *"--method PUT"*) cat > "$FAKE/environment" ;;
esac
''')
        fake.chmod(0o755)

    def run_script(self, **extra):
        return subprocess.run([self.script, str(self.folder)], text=True, capture_output=True, stdin=subprocess.DEVNULL,
                              env=dict(PATH=f"{self.root / 'bin'}:{os.environ['PATH']}", HOME=str(self.root), FAKE=str(self.root), **extra))

    def test_one_key_survives_a_failed_upload_and_a_restore(self):
        failed = self.run_script(FAIL_SECRET="1")
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse(self.certificate.exists())
        key = (self.folder / "key.p12").read_bytes()
        password = (self.folder / "password.txt").read_text()

        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((self.folder / "key.p12").read_bytes(), key)
        self.assertEqual(base64.b64decode((self.root / "secrets/ANDROID_KEYSTORE_BASE64").read_text(), validate=True), key)
        self.assertEqual((self.root / "secrets/ANDROID_KEYSTORE_PASSWORD").read_text(), password)
        self.assertRegex(self.certificate.read_text(), r"^[0-9a-f]{64}\n$")
        self.assertEqual(json.loads((self.root / "environment").read_text())["reviewers"], [dict(type="User", id=7)])
        for path in self.folder.iterdir():
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.folder.stat().st_mode & 0o777, 0o700)
        for text in (failed.stdout, failed.stderr, done.stdout, done.stderr, (self.root / "calls").read_text()):
            self.assertNotIn(password, text)

        # The folder was deleted after saving. A new key must be refused, the saved one accepted.
        self.folder.rename(self.root / "saved")
        calls = (self.root / "calls").read_text().count("secret set")
        lost = self.run_script()
        self.assertNotEqual(lost.returncode, 0)
        self.assertIn("already has a release key", lost.stderr)
        (self.root / "saved").rename(self.folder)
        self.certificate.write_text("0" * 64 + "\n")
        wrong = self.run_script()
        self.assertNotEqual(wrong.returncode, 0)
        self.assertIn("not the release key", wrong.stderr)
        self.assertEqual((self.root / "calls").read_text().count("secret set"), calls)


class RealApk(unittest.TestCase):
    def setUp(self):
        if REAL_APK is None:
            self.skipTest("pass --apk to check a real release build")
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.version = (ROOT / "android/VERSION").read_text().strip()

    def key(self, name):
        store = self.root / (name + ".p12")
        subprocess.run(["keytool", "-genkeypair", "-alias", "louiselm", "-keyalg", "RSA", "-keysize", "2048", "-storetype", "PKCS12",
                        "-dname", "CN=Fixture", "-keystore", str(store), "-storepass", "fixture"], check=True, capture_output=True)
        certificate = subprocess.check_output(["keytool", "-exportcert", "-alias", "louiselm", "-keystore", str(store),
                                               "-storepass", "fixture"], stderr=subprocess.DEVNULL)
        return (release.hashlib.sha256(certificate).hexdigest(),
                dict(ANDROID_KEYSTORE_BASE64=base64.b64encode(store.read_bytes()).decode(), ANDROID_KEYSTORE_PASSWORD="fixture"))

    def test_real_build_is_checked_signed_and_repeatable(self):
        self.assertEqual(release.check_apk(REAL_APK, self.version), 30)
        with self.assertRaisesRegex(ValueError, "version disagrees"):
            release.check_apk(REAL_APK, "9.9.9")
        digest, key = self.key("release")
        with self.assertRaisesRegex(ValueError, "no valid signature"):
            release.check_signature(REAL_APK, digest)
        signed = [self.root / name for name in ("one.apk", "two.apk")]
        for path in signed:
            release.sign(REAL_APK, path, digest, key)
        self.assertEqual(signed[0].read_bytes(), signed[1].read_bytes())
        self.assertEqual(release.check_apk(signed[0], self.version), 30)
        other, _ = self.key("other")
        with self.assertRaisesRegex(ValueError, "not signed with the LouiseLM release key"):
            release.check_signature(signed[0], other)
        with self.assertRaisesRegex(ValueError, "could not sign"):
            release.sign(REAL_APK, self.root / "three.apk", digest, dict(key, ANDROID_KEYSTORE_PASSWORD="wrong"))


if __name__ == "__main__":
    if "--apk" in sys.argv:
        index = sys.argv.index("--apk")
        REAL_APK = Path(sys.argv[index + 1])
        del sys.argv[index:index + 2]
    unittest.main()
