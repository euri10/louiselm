"""Offline contracts for the fresh signed guest builder."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent


def sha(data):
    return hashlib.sha256(data).hexdigest()


class Build(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.inputs = self.root / "inputs"
        self.dest = self.root / "guest"
        self.bundle = self.inputs / "bundle"
        self.base = self.root / "prepared-1234567890abcdef.qcow2"
        self.release = "sha256:" + "1" * 64
        self.review = {"release_id": self.release, "conformance": "enforced"}
        for name in ("bin/louiselm-skills", "bin/louiselm-launch", "bin/louiselm-control",
                     "bin/louiselm-tool-test-agent", "schemas/schemas.json", "policy/endorsers.json",
                     "policy/policy.json", "manifest.sig", "do-not-transfer"):
            path = self.bundle / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        (self.bundle / "manifest.json").write_text(json.dumps({"release_id": self.release}))
        self.review["skills"] = sha(b"bin/louiselm-skills")
        for role in ("primary", "release"):
            key = self.inputs / (role + ".pub")
            key.write_text(f"ssh-ed25519 AAAA {role}\n")
            self.review[role] = sha(key.read_bytes())
        for field, disk in (("base", self.base), ("firmware", Path(str(self.base) + ".vars.fd"))):
            disk.write_text(field)
            disk.chmod(0o400)
            self.review[field] = sha(disk.read_bytes())
        for name in ("build-launcher-guest", "launcher-guest-install", "launcher-guest-updates"):
            shutil.copy(SCRIPTS / name, self.root)
        wrapper = self.root / "launcher-vm"
        wrapper.write_text("""#!/bin/bash
set -eu
cd "$(dirname "$0")"
echo "$*" >>calls
[[ $1 != --slot ]] || shift
case $1 in
 plan) printf '{"base_image":"%s/prepared-1234567890abcdef.qcow2","network":"restricted"}' "$PWD";;
 prepare) mkdir "$XDG_CACHE_HOME/louiselm-launcher-vm"
          touch "$XDG_CACHE_HOME/louiselm-launcher-vm/.slot.json";;
 start) touch "$XDG_CACHE_HOME/louiselm-launcher-vm/run.qcow2"
        if [[ -e replace ]]; then mv replace inputs/primary.pub; fi;;
 exec) if [[ $2 == tar ]]; then cat >transfer.tar
       elif [[ -e fail ]]; then exit 7
       else echo verified; fi;;
esac
""")
        wrapper.chmod(0o700)

    def build(self, *args, error=None):
        (self.inputs / "review.json").write_text(json.dumps(self.review))
        result = subprocess.run([self.root / "build-launcher-guest", *args, self.release,
                                 self.inputs, self.dest], capture_output=True, text=True)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)
        return (self.root / "calls").read_text().splitlines() if (self.root / "calls").exists() else []

    def test_existing_destination_is_untouched(self):
        self.dest.mkdir()
        (self.dest / "evidence").write_text("keep")
        self.assertEqual(self.build("--slot", error="new destination"), [])
        self.assertEqual((self.dest / "evidence").read_text(), "keep")

    def test_disposable_gate_cleans_signing_inputs_but_keeps_slot_evidence(self):
        gate = self.root / "test-launcher-guest-vm"
        shutil.copy(SCRIPTS / gate.name, gate)
        tool = self.bundle / "bin/louiselm-skills"
        tool.write_text('#!/bin/bash\nif [[ $1 == release ]]; then touch "$8/manifest.sig"; fi\n')
        tool.chmod(0o700)
        (self.bundle / "manifest.sig").unlink()
        for outcome in ("pass", "fail"):
            work = self.root / ("work-" + outcome)
            if outcome == "fail":
                (self.root / "fail").touch()
            result = subprocess.run([gate, self.bundle, work], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, int(outcome == "fail"), result.stderr)
            self.assertEqual((self.root / "calls").read_text().splitlines()[-1], "--slot cleanup")
            self.assertTrue((work / "cache/review.json").is_file())
            self.assertEqual(list(work.iterdir()), [work / "cache"])
            self.assertFalse((self.bundle / "manifest.sig").exists())

    def test_signing_refusal_leaves_no_copy_or_slot(self):
        gate = self.root / "test-launcher-guest-vm"
        shutil.copy(SCRIPTS / gate.name, gate)
        result = subprocess.run([gate, self.bundle, self.dest], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 1)
        self.assertFalse((self.root / "calls").exists())
        self.assertFalse(self.dest.exists())

    def test_signing_cleanup_refuses_replaced_directory(self):
        gate = self.root / "test-launcher-guest-vm"
        shutil.copy(SCRIPTS / gate.name, gate)
        tool = self.bundle / "bin/louiselm-skills"
        tool.write_text("""#!/bin/bash
set -eu
signing=$(dirname "$4")
mv "$signing" "$signing.old"
mkdir "$signing"
touch "$signing/other"
exit 7
""")
        tool.chmod(0o700)
        (self.bundle / "manifest.sig").unlink()
        result = subprocess.run([gate, self.bundle, self.dest], capture_output=True, text=True, timeout=10)
        self.assertIn("signing directory changed", result.stderr)
        self.assertEqual(len(list(self.dest.glob("*/other"))), 1)

    def test_wrong_release_and_bootstrap_fail_before_boot(self):
        self.review["release_id"] = "sha256:" + "0" * 64
        self.build("--slot", error="release ID")
        self.review["release_id"] = self.release
        (self.bundle / "bin/louiselm-skills").write_text("changed")
        calls = self.build("--slot", error="skills digest")
        self.assertFalse(any("start" in call for call in calls))

    def test_software_keys_never_build_a_real_guest(self):
        self.build(error="hardware")

    def test_unreviewed_base_and_firmware_refuse(self):
        for name in ("base", "firmware"):
            old = self.review[name]
            self.review[name] = "2" * 64
            calls = self.build("--slot", error=name + " digest")
            self.assertFalse(any("start" in call for call in calls))
            self.review[name] = old

    def test_no_private_key_or_link_transfer(self):
        private = self.inputs / "primary.pub"
        private.write_text("-----BEGIN OPENSSH PRIVATE KEY-----")
        self.review["primary"] = sha(private.read_bytes())
        self.build("--slot", error="public key")
        self.assertFalse((self.root / "transfer.tar").exists())

    def test_public_key_pin_and_component_links(self):
        (self.inputs / "primary.pub").write_text("ssh-ed25519 BBBB changed\n")
        self.build("--slot", error="primary digest")
        component = self.bundle / "bin/louiselm-control"
        component.unlink()
        component.symlink_to(self.bundle / "do-not-transfer")
        self.build("--slot", error="regular")
        self.assertFalse((self.root / "transfer.tar").exists())

    def test_review_is_closed_and_enforcement_explicit(self):
        self.review["conformance"] = "pre_cutover"
        self.build("--slot", error="enforced")
        self.review["conformance"] = "enforced"
        self.review["egress"] = True
        self.build("--slot", error="exact digest pins")
        self.assertFalse(self.dest.exists())

    def test_missing_signature_stops_before_boot(self):
        (self.bundle / "manifest.sig").unlink()
        self.assertEqual(self.build("--slot", error="manifest.sig"), [])

    def test_only_reviewed_key_bytes_cross_during_boot(self):
        (self.root / "replace").write_text("different bytes")
        self.build("--slot")
        with tarfile.open(self.root / "transfer.tar") as archive:
            self.assertEqual(archive.extractfile("primary.pub").read(), b"ssh-ed25519 AAAA primary\n")

    def test_signed_inputs_only_and_owned_slot_commands(self):
        calls = self.build("--slot")
        self.assertTrue(all(call.startswith("--slot ") for call in calls))
        self.assertIn("--slot start", calls)
        self.assertIn("--slot prepare", calls)
        with tarfile.open(self.root / "transfer.tar") as archive:
            self.assertEqual(len(archive.getnames()), 13)
            self.assertIn("bundle/manifest.sig", archive.getnames())
            self.assertNotIn("bundle/do-not-transfer", archive.getnames())
        self.assertIn("launcher-guest-install", calls[-1])

    def test_real_guest_keeps_disk_on_install_failure(self):
        for key in ("primary", "release"):
            data = b"sk-ssh-ed25519@openssh.com AAAA\n"
            (self.inputs / (key + ".pub")).write_bytes(data)
            self.review[key] = sha(data)
        (self.root / "fail").touch()
        calls = self.build(error="first boot")
        self.assertIn("start", calls)
        self.assertIn("launcher-guest-install hardware", calls[-2])
        kept = self.dest / "louiselm-launcher-vm" / self.base.name
        self.assertTrue(kept.samefile(self.base))
        self.base.unlink()
        self.assertEqual(kept.read_bytes(), b"base")
        self.assertEqual(calls[-1], "stop")
        self.assertTrue((self.dest / "louiselm-launcher-vm/run.qcow2").exists())


if __name__ == "__main__":
    unittest.main()
