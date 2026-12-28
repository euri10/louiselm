#!/usr/bin/env python3
"""Check, sign and package the Android release. Gradle never sees the signing key."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ElementTree

from capture_release import require, upload_missing

ROOT = Path(__file__).resolve().parent.parent
PACKAGE = "dev.louiselm.capture"
CERTIFICATE = "android/release-certificate.sha256"
BUILD_TOOLS = "36.0.0"
KEY_VARIABLES = ("ANDROID_KEYSTORE_BASE64", "ANDROID_KEYSTORE_PASSWORD")
NAMESPACE = "{http://schemas.android.com/apk/res/android}"
# Other apps can reach only these. Android or Google Play services hold the
# listed permissions, so an ordinary app can open only the launcher.
EXPORTED = {
    "dev.louiselm.capture.MainActivity": ["activity"],
    "androidx.work.impl.background.systemjob.SystemJobService": ["service", "android.permission.BIND_JOB_SERVICE"],
    "androidx.work.impl.diagnostics.DiagnosticsReceiver": ["receiver", "android.permission.DUMP"],
    "androidx.profileinstaller.ProfileInstallReceiver": ["receiver", "android.permission.DUMP"],
    "com.google.firebase.iid.FirebaseInstanceIdReceiver": ["receiver", "com.google.android.c2dm.permission.SEND"],
}


def version_code(version):
    """Match android/app/build.gradle.kts: a later version always has a higher code."""
    require(re.fullmatch(r"(?:(?:0|[1-9][0-9]{0,2})\.){2}(?:0|[1-9][0-9]{0,2})", version),
            "android/VERSION must be x.y.z with numbers up to 999")
    major, minor, patch = map(int, version.split("."))
    return (major * 1000 + minor) * 1000 + patch + 1


def tool(name):
    home = os.environ.get("ANDROID_HOME")
    require(home, "ANDROID_HOME must name the Android SDK")
    path = Path(home) / ("cmdline-tools/latest/bin" if name == "apkanalyzer" else f"build-tools/{BUILD_TOOLS}") / name
    require(path.is_file(), f"missing Android SDK tool: {path}")
    return str(path)


def check_manifest(text, version):
    """Check the final merged manifest, including what libraries add."""
    root = ElementTree.fromstring(text)
    app = root.find("application")
    sdk = root.find("uses-sdk")
    require(app is not None and sdk is not None, "incomplete Android manifest")

    def flag(element, name, default):
        return element.get(NAMESPACE + name, default)

    require(root.get("package") == PACKAGE, "release APK has the wrong package ID")
    require(root.get(NAMESPACE + "versionName") == version
            and root.get(NAMESPACE + "versionCode") == str(version_code(version)),
            "release APK version disagrees with android/VERSION")
    require(root.get(NAMESPACE + "sharedUserId") is None, "release APK shares its identity with other apps")
    require(flag(app, "debuggable", "false") == "false" and flag(app, "testOnly", "false") == "false",
            "release APK is a debug or test build")
    require(flag(app, "allowBackup", "true") == "false" and flag(app, "usesCleartextTraffic", "true") == "false",
            "release APK must keep backup and cleartext traffic off")
    exposed = {}
    for kind in ("activity", "activity-alias", "service", "receiver", "provider"):
        for item in app.iter(kind):
            # Without the attribute, an intent filter used to export a component.
            default = "true" if item.find("intent-filter") is not None else "false"
            if flag(item, "exported", default) != "false":
                guards = {flag(item, name, None) for name in ("permission", "readPermission", "writePermission")}
                exposed[item.get(NAMESPACE + "name")] = [kind, *sorted(guards - {None})]
    require(exposed == EXPORTED, "release APK exposes unreviewed components: "
            + json.dumps({name: value for name, value in exposed.items() if EXPORTED.get(name) != value}
                         or {"missing": sorted(EXPORTED.keys() - exposed.keys())}, sort_keys=True))
    return int(sdk.get(NAMESPACE + "minSdkVersion"))


def check_apk(apk, version):
    return check_manifest(subprocess.check_output([tool("apkanalyzer"), "manifest", "print", str(apk)], text=True), version)


def certificate(root=ROOT):
    path = Path(root) / CERTIFICATE
    require(path.is_file(), f"Android signing is not set up: run scripts/android-signing-key and commit {CERTIFICATE}")
    value = path.read_text().strip()
    require(re.fullmatch(r"[0-9a-f]{64}", value), f"{CERTIFICATE} must hold one SHA-256 certificate digest")
    return value


def check_signature(apk, expected):
    result = subprocess.run([tool("apksigner"), "verify", "--verbose", "--print-certs", str(apk)], text=True, capture_output=True)
    require(result.returncode == 0, "the APK has no valid signature")
    signers = re.findall(r"^Signer #\d+ certificate SHA-256 digest: ([0-9a-f]{64})$", result.stdout, re.M)
    require(signers == [expected], "the APK is not signed with the LouiseLM release key")


def sign(unsigned, signed, expected, key):
    """Sign with the maintainer's key. Only this step reads it, from a private temporary file."""
    require(all(key.get(name) for name in KEY_VARIABLES),
            "Android signing key is missing: run scripts/android-signing-key, then approve the android-release step again")
    with tempfile.TemporaryDirectory(prefix="android-signing-") as directory:
        store = Path(directory) / "key.p12"
        store.touch(mode=0o600)
        store.write_bytes(base64.b64decode(key["ANDROID_KEYSTORE_BASE64"], validate=True))
        result = subprocess.run(
            [tool("apksigner"), "sign", "--ks", str(store), "--ks-type", "PKCS12", "--ks-key-alias", "louiselm",
             "--ks-pass", "env:ANDROID_KEYSTORE_PASSWORD", "--v4-signing-enabled", "false", "--out", str(signed), str(unsigned)],
            text=True, capture_output=True, env=dict(os.environ, ANDROID_KEYSTORE_PASSWORD=key["ANDROID_KEYSTORE_PASSWORD"]))
    # The tool's output can name the key file. Report only the outcome.
    require(result.returncode == 0, "apksigner could not sign with this key and password")
    check_signature(signed, expected)


def package(apk, output, sha, version, min_sdk, expected):
    name = f"louiselm-android-{version}"
    target = Path(output) / (name + ".apk")
    if target != Path(apk):
        target.write_bytes(Path(apk).read_bytes())
    record = dict(component="android", version=version, version_code=version_code(version), package=PACKAGE,
                  source_commit=sha, min_sdk=min_sdk, certificate_sha256=expected, firebase=False,
                  apk_sha256=hashlib.sha256(target.read_bytes()).hexdigest())
    metadata = Path(output) / (name + ".json")
    metadata.write_text(json.dumps(record, sort_keys=True, indent=2) + "\n")
    checksum = Path(output) / (name + ".sha256")
    checksum.write_text("".join(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n" for path in (target, metadata)))
    return [target, metadata, checksum]


def take_key(environment=os.environ):
    """Remove the key from the environment, so no other command inherits it."""
    return {name: environment.pop(name, "") for name in KEY_VARIABLES}


def assets(unsigned, key):
    """Return the publisher's asset step for one checked, unsigned APK."""
    def prepare(repository, release, sha, version):
        def api(path):
            return json.loads(subprocess.check_output(["gh", "api", path], text=True))

        def upload(repo, tag, path):
            subprocess.run(["gh", "release", "upload", tag, str(path), "--repo", repo], check=True)

        expected = certificate()
        min_sdk = check_apk(unsigned, version)
        with tempfile.TemporaryDirectory(prefix="android-release-assets-") as output:
            signed = Path(output) / f"louiselm-android-{version}.apk"
            sign(unsigned, signed, expected, key)
            require(check_apk(signed, version) == min_sdk, "signing changed the APK identity")
            upload_missing(repository, release, package(signed, output, sha, version, min_sdk, expected), api, upload)
    return prepare


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", type=Path, metavar="APK", required=True, help="check an APK against android/VERSION")
    parser.add_argument("--signed", action="store_true", help="also check the signing certificate")
    args = parser.parse_args()
    version = (ROOT / "android/VERSION").read_text().strip()
    try:
        check_apk(args.check, version)
        if args.signed:
            check_signature(args.check, certificate())
    except ValueError as error:
        sys.exit(str(error))
    print(f"Android {version} ({version_code(version)}): APK checks passed")


if __name__ == "__main__":
    main()
