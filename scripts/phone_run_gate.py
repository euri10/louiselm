#!/usr/bin/env python3
"""Run the local mock phone Run gate on one disposable source snapshot.

From a clean private git archive with the candidate patch applied, run
    python3 scripts/phone_run_gate.py .
Use a short private TMPDIR, isolated loopback and HOME, the pinned Rust
toolchain, Neovim on PATH, cached Cargo registry, JDK 25, ANDROID_HOME and
a private GRADLE_USER_HOME prepared for offline phone cases as in CI
(wrapper, modules, offline init script and Robolectric jars). The ignored
test invokes gradlew directly. Keep the snapshot exclusive and unchanged
and discard it after inspecting the Android outputs. No device is needed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET


TEST = "phone_control::http::run_e2e::real_run_owner_and_session_reach_phone"
CLASS = "dev.louiselm.capture.PhoneRunLiveEndToEndTest"
METHODS = {
    "opensARealRunAndItsExactHeadlessSessionOverPinnedHttps",
    "opensAndPagesSavedAttentionOverPinnedHttps",
}


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def build(crate, env, kind):
    test = kind == "lib"
    name = "louiselm_capture" if test else "louiselm-capture"
    source = crate / "src" / ("lib.rs" if test else "main.rs")
    args = ["test", "--lib", "--no-run"] if test else ["build", "--bin", name]
    command = ["cargo", *args, "--frozen", "--all-features", "-j1", "--message-format=json"]
    result = subprocess.run(command, cwd=crate, env=env, stdout=subprocess.PIPE, text=True)
    matches = []
    for line in result.stdout.splitlines():
        item = json.loads(line)
        if item["reason"] == "compiler-message":
            print(item["message"]["rendered"], file=sys.stderr)
        if item["reason"] != "compiler-artifact" or not item["executable"]:
            continue
        target = item["target"]
        if (item["manifest_path"] == str(crate / "Cargo.toml")
                and item["package_id"].startswith(f"path+{crate.as_uri()}#louiselm-capture@")
                and target["kind"] == [kind] and target["name"] == name
                and target["src_path"] == str(source) and item["profile"]["test"] is test):
            matches.append(item)
    result.check_returncode()
    if len(matches) != 1 or matches[0]["fresh"] is not False:
        raise ValueError(f"expected exactly one newly compiled {name} executable")
    path = Path(matches[0]["executable"]).resolve(strict=True)
    if not path.is_relative_to(env["CARGO_TARGET_DIR"]):
        raise ValueError(f"unexpected executable outside private target: {path}")
    return path


def check_result(output):
    # The JVM child inherits stdout and can print progress between libtest lines.
    lines = output.splitlines()
    results = [line for line in lines if line.startswith("test result:")]
    if (lines.count("running 1 test") != 1 or lines.count(f"test {TEST} ... ok") != 1
            or len(results) != 1 or not re.fullmatch(
                r"test result: ok\. 1 passed; 0 failed; 0 ignored; 0 measured; "
                r"\d+ filtered out; finished in [\d.]+s", results[0])):
        raise ValueError(f"unexpected exact test result for {TEST}")


def check_xml(xml):
    suite = ET.fromstring(xml)
    counts = {"name": CLASS, "tests": "2", "skipped": "0", "failures": "0", "errors": "0"}
    cases = suite.findall("testcase")
    if (suite.tag != "testsuite" or any(suite.get(k) != v for k, v in counts.items())
            or len(cases) != 2 or {case.get("name") for case in cases} != METHODS
            or any(case.get("classname") != CLASS for case in cases)
            or any(suite.find(".//" + tag) is not None for tag in ("failure", "error", "skipped"))):
        raise ValueError(f"unexpected JVM results for {CLASS}")


def run(root):
    crate = root / "capture-service"
    android = root / "android"
    for folder in ("app/build", "build", ".gradle", ".kotlin"):
        if (android / folder).exists():
            raise ValueError(f"use a clean private archive, found android/{folder}")
    nvim = shutil.which("nvim")
    if not nvim:
        raise ValueError("nvim required on PATH")
    with tempfile.TemporaryDirectory(prefix="phone-") as directory:
        # Cargo can return a different checkout's bytes even with the right manifest
        # and a passing exact test. Isolate intermediates as well as final outputs.
        target = str(Path(directory).resolve())
        env = dict(os.environ, CARGO_TARGET_DIR=target, CARGO_BUILD_BUILD_DIR=target,
                   CARGO_INCREMENTAL="0", CARGO_PROFILE_DEV_DEBUG="line-tables-only",
                   RUSTC_WRAPPER="", RUSTC_WORKSPACE_WRAPPER="")
        cli = build(crate, env, "bin")
        lib = build(crate, env, "lib")
        hashes = {path: digest(path) for path in (cli, lib)}
        for path, sha in hashes.items():
            print(sha, path, flush=True)
        env.update(LOUISELM_TEST_ANDROID="1", LOUISELM_TEST_CAPTURE=str(cli),
                   LOUISELM_TEST_REPO=str(root), LOUISELM_TEST_NVIM=str(Path(nvim).resolve()))
        command = [lib, TEST, "--exact", "--ignored"]
        listing = subprocess.check_output([*command, "--list"], cwd=crate, env=env, text=True)
        if listing.strip().splitlines() != [f"{TEST}: test", "", "1 test, 0 benchmarks"]:
            raise ValueError(f"unexpected exact test listing for {TEST}")
        print(listing, flush=True)
        output = subprocess.run(command, cwd=crate, env=env, text=True, stdout=subprocess.PIPE)
        print(output.stdout, flush=True)
        output.check_returncode()
        check_result(output.stdout)
        for path, sha in hashes.items():
            if digest(path) != sha:
                raise ValueError(f"executable changed during test: {path}")
        reports = android / "app/build/test-results/testDebugUnitTest"
        xml = reports / f"TEST-{CLASS}.xml"
        if list(reports.glob("*.xml")) != [xml]:
            raise ValueError(f"expected only {xml}")
        check_xml(xml.read_bytes())
        print(digest(xml), xml, *sorted(METHODS))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("snapshot", type=Path)
    try:
        run(parser.parse_args().snapshot.resolve(strict=True))
    except (ValueError, OSError, subprocess.CalledProcessError, ET.ParseError) as error:
        sys.exit(str(error))
