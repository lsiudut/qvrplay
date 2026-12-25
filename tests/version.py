"""Integration tests in disposable Git repositories, independent of the checkout."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


class Versions(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "tools").mkdir()
        shutil.copy(Path(__file__).resolve().parents[1] / "tools/version.py", self.root / "tools")
        self.manifest = self.root / "Cargo.toml"
        self.manifest.write_text('[package]\nname = "test"\nversion = "0.2.0"\n')

    def git(self, *args):
        return subprocess.check_output(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                        "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false",
                                        *args], cwd=self.root, text=True, stderr=subprocess.PIPE).strip()

    def init(self):
        self.git("init", "-b", "main")
        self.git("add", ".")
        self.commit()

    def commit(self):
        self.git("commit", "--allow-empty", "-am", "test")

    def get(self, *args):
        return json.loads(subprocess.check_output([sys.executable, "tools/version.py", "--json", *args],
                         cwd=self.root, text=True, stderr=subprocess.PIPE))

    def test_archive_and_dirty(self):
        self.assertEqual(self.get()["version"], "0.2.0-dev.0+unknown")
        self.init()
        clean = self.get()
        self.assertEqual(clean["version"], "0.2.0-dev.1+" + self.git("rev-parse", "HEAD")[:10])
        self.manifest.write_text(self.manifest.read_text() + "\n")
        self.assertEqual(self.get()["version"], clean["version"] + ".dirty")
        self.assertEqual(self.get("--committed"), clean)
        self.git("add", ".")
        self.assertTrue(self.get()["dirty"])

    def test_tags_and_order(self):
        self.init()
        builds = [self.get()]
        for tag in ("v0.2.0-rc.1", "v0.2.0-rc.2", "v0.2.0"):
            self.commit()
            self.git("tag", "-a", tag, "-m", tag)
            builds.append(self.get("--check-tag", tag))
            self.assertEqual(builds[-1]["version"], tag[1:])
            self.commit()
            builds.append(self.get())
        self.assertTrue(builds[-2]["release"])
        self.assertTrue(builds[-1]["version"].startswith("0.2.1-dev.1+"))
        for first, second in zip(builds, builds[1:]):
            self.assertLess(first["android_code"], second["android_code"])
            if shutil.which("vercmp"):
                self.assertEqual(subprocess.check_output(["vercmp", first["arch"], second["arch"]]).strip(), b"-1")
            if shutil.which("dpkg"):
                subprocess.check_call(["dpkg", "--compare-versions", first["deb"], "lt", second["deb"]])

    def test_tag_advances_without_manifest_edits(self):
        self.init()
        self.git("tag", "v0.2.0")
        for version in ("0.2.1", "0.2.2", "0.3.0-rc.1", "0.3.0-rc.2", "0.3.0", "1.0.0"):
            self.commit()
            tag = "v" + version
            self.git("tag", tag)
            release = self.get("--check-tag", tag)
            self.assertEqual(release["version"], version)
            self.assertEqual(self.get("--committed"), release)
            if version == "0.2.1":
                self.assertEqual(release["android_code"], 201999)
                self.assertEqual(release["arch"], version)
                self.assertEqual(release["deb"], version)
        self.commit()
        self.assertTrue(self.get()["version"].startswith("1.0.1-dev.1+"))

    def test_reject_regressions_and_dirty_releases(self):
        self.init()
        self.git("tag", "v0.3.0")
        self.manifest.write_text(self.manifest.read_text() + "\n")
        with self.assertRaises(subprocess.CalledProcessError):
            self.get("--check-tag", "v0.3.0")
        self.commit()
        for tag in ("v0.2.9", "v0.3.0-rc.1"):
            self.git("tag", tag)
            with self.assertRaises(subprocess.CalledProcessError):
                self.get("--check-tag", tag)
            self.git("tag", "-d", tag)

    def test_first_parent_and_validation(self):
        self.init()
        self.git("tag", "v0.2.0")
        self.git("switch", "-c", "side")
        self.commit()
        self.git("tag", "v5.0.0")
        self.git("switch", "main")
        self.git("merge", "--no-ff", "-m", "merge", "side")
        self.assertEqual(self.get()["distance"], 1)
        self.assertEqual(self.get()["tag"], "v0.2.0")
        with self.assertRaises(subprocess.CalledProcessError):
            self.get("--check-tag", "v0.2.0")
        self.git("tag", "v0.3.0")
        self.assertEqual(self.get()["version"], "0.3.0")
        self.git("tag", "v0.3.1")
        with self.assertRaises(subprocess.CalledProcessError):
            self.get()
        self.commit()
        self.assertTrue(self.get()["version"].startswith("0.3.2-dev.1+"))


if __name__ == "__main__":
    unittest.main()
