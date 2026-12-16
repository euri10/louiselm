"""Offline recovery of generated script links with a disposable catalog."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


COMMAND = Path(__file__).with_name("restore-skill-source").resolve()
CHAT = "louiselm-verify-chat"
USAGE = "louiselm-usage-reflect"
REMOTE = "https://github.com/euri10/louiselm.git"


class SkillLinks(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        self.env = dict(os.environ, HOME=str(self.home), GIT_CONFIG_GLOBAL=os.devnull,
                        GIT_CONFIG_NOSYSTEM="1")
        self.catalog = self.home / ".config/agentskills"
        self.root = self.home / "custom/pinned source"
        self.upstream = self.home / "upstream"
        self.skills = []
        for name, files in [(CHAT, ["first-chat.lua"]), (USAGE, ["query.lua", "test_query.py"])]:
            subdir = f"skills/{name}"
            source = self.root / subdir
            installed = self.catalog / "generated" / name
            installed.mkdir(parents=True)
            (installed / "SKILL.md").write_text(name)
            (self.catalog / name).symlink_to(source)
            (installed / "scripts").symlink_to(os.path.relpath(source / "scripts", installed))
            scripts = self.upstream / subdir / "scripts"
            scripts.mkdir(parents=True)
            for file in files:
                (scripts / file).write_text(file)
            self.skills.append({"id": name, "directory": name, "source": {
                "remote": REMOTE, "subdirectory": subdir, "resolved_path": str(source)}})

        def git(*args):
            return subprocess.check_output(
                ["git", "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                 *args], env=self.env, cwd=self.upstream, text=True).strip()

        git("init", "-q")
        git("add", "skills")
        git("commit", "-qm", "pin")
        self.pin = git("rev-parse", "HEAD")
        for skill in self.skills:
            skill["source"]["commit"] = self.pin
        (self.upstream / "skills" / CHAT / "scripts/first-chat.lua").write_text("newer")
        git("commit", "-qam", "tip")
        self.skills.append({"id": "unrelated", "source": {"resolved_path": "/unrelated"}})
        self.other = self.catalog / "generated/unrelated"
        self.other.symlink_to("/unrelated")
        self.installer = self.home / "skill-sources.py"
        self.installer.write_text("""
import subprocess
from pathlib import Path

def restore(root, remote, commit):
    assert remote == "https://github.com/euri10/louiselm.git"
    if root.exists():
        return "existing checkout left untouched"
    upstream = Path(__file__).parent / "upstream"
    subprocess.run(["git", "clone", "-qn", upstream, root], check=True)
    subprocess.run(["git", "-C", root, "checkout", "-q", "--detach", commit], check=True)
""")

    def invoke(self, error=None):
        manifest = self.catalog / "catalog.json"
        original = json.dumps({"skills": self.skills})
        manifest.write_text(original)
        result = subprocess.run([sys.executable, COMMAND, self.installer], cwd=self.home,
                                env=self.env, capture_output=True, text=True)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(manifest.read_text(), original)
        self.assertEqual(os.readlink(self.other), "/unrelated")

    def test_missing_checkout_and_repeat(self):
        first = self.catalog / "generated" / CHAT / "scripts/first-chat.lua"
        self.assertFalse(first.exists())
        self.invoke()
        self.assertEqual(first.read_text(), "first-chat.lua")
        for file in ("query.lua", "test_query.py"):
            self.assertEqual((self.catalog / "generated" / USAGE / "scripts" / file).read_text(), file)
        self.invoke()

    def test_conflicting_pin_before_restore(self):
        self.skills.append({"id": "another", "directory": "another", "source": {
            "remote": REMOTE, "subdirectory": "skills/another", "commit": "0" * 40,
            "resolved_path": str(self.root / "skills/another")}})
        self.invoke("conflicting")
        self.assertFalse(self.root.exists())

    def test_refuse_redirected_checkout(self):
        self.root.parent.symlink_to(self.upstream)
        self.invoke("real checkout path")
        self.assertFalse(self.root.exists())

    def test_restore_failure_is_reported(self):
        self.installer.write_text("def restore(*args): return 'pin unavailable'\n")
        self.invoke("pin unavailable")
        self.assertFalse(self.root.exists())

    def test_missing_installed_helper_despite_clean_checkout(self):
        self.invoke()
        file = self.root / "skills" / USAGE / "scripts/query.lua"
        subprocess.run(["git", "-C", self.root, "update-index", "--skip-worktree",
                        "skills/" + USAGE + "/scripts/query.lua"], check=True, env=self.env)
        file.unlink()
        self.invoke("query.lua")

    def test_wrong_generated_target_before_restore(self):
        link = self.catalog / "generated" / USAGE / "scripts"
        link.unlink()
        link.symlink_to(self.upstream / "skills" / USAGE / "scripts")
        self.invoke("scripts")
        self.assertFalse(self.root.exists())

    def test_edited_checkout_is_preserved(self):
        self.invoke()
        file = self.root / "skills" / USAGE / "scripts/test_query.py"
        file.write_text("edit")
        self.invoke("dirty")
        self.assertEqual(file.read_text(), "edit")


if __name__ == "__main__":
    unittest.main()
