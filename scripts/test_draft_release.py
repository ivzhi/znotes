"""Tests of scripts/draft_release.py and of .github/workflows/release.yml that uses it."""
import hashlib
import json
import pathlib
import plistlib
import re
import tempfile
import unittest
import zipfile

import draft_release
from draft_release import Failed

WORKFLOW = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows/release.yml"
VERSION = plistlib.loads(draft_release.INFO.read_bytes())["CFBundleShortVersionString"]
TAG = f"v{VERSION}"
IMAGE = f"znotes-{VERSION}-arm64.dmg"
ARCHIVE = "dev.znotes.csv-1.2.3-arm64.zip"


class DraftReleaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.folder = pathlib.Path(temporary.name)
        (self.folder / IMAGE).write_bytes(b"image")
        self.archive(ARCHIVE, "dev.znotes.csv", {"ru": "Таблица.", "en": "A table."})
        self.sums()
        self.releases = [{"tag_name": "v0.0.1", "draft": False, "assets": []}]
        self.calls = []
        self.text = None

    def archive(self, name, plugin, description):
        with zipfile.ZipFile(self.folder / name, "w") as opened:
            opened.writestr(f"{plugin}/plugin.json", json.dumps(
                {"id": plugin, "name": "CSV", "version": "1.2.3", "description": description}))

    def sums(self):
        files = [path for path in sorted(self.folder.iterdir()) if path.name != draft_release.SUMS]
        (self.folder / draft_release.SUMS).write_text(
            "".join(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n" for path in files))

    def gh(self, *arguments):
        if arguments[0] == "api":
            return json.dumps([self.releases[:1], self.releases[1:]])  # two pages
        self.calls.append(arguments)
        if "--notes-file" in arguments:
            self.text = pathlib.Path(arguments[arguments.index("--notes-file") + 1]).read_text(encoding="utf-8")
        return ""

    def draft(self):
        return draft_release.draft(TAG, "owner/repository", self.folder, self.gh)

    def test_tag(self):
        self.assertEqual(draft_release.check_tag(TAG), VERSION)
        for tag in (VERSION, TAG + ".1", "v", "v99.0.0"):
            with self.assertRaises(Failed):
                draft_release.check_tag(tag)

    def test_first_run_creates_a_draft(self):
        self.draft()
        (call,) = self.calls
        self.assertEqual(call[:3], ("release", "create", TAG))
        self.assertIn("--draft", call)
        self.assertIn("--verify-tag", call)
        self.assertEqual({pathlib.Path(path).name for path in call[3:6]}, {IMAGE, ARCHIVE, draft_release.SUMS})

    def test_text(self):
        self.draft()
        self.assertNotRegex(self.text, r"\{\w*\}")
        self.assertIn(f"  - **CSV 1.2.3:** `{ARCHIVE}`. Таблица.", self.text)
        self.assertIn(f"  - **CSV 1.2.3:** `{ARCHIVE}`. A table.", self.text)
        self.assertEqual(self.text.count(IMAGE), 4)

    def test_every_archive_is_in_the_text(self):
        self.archive("dev.znotes.new-1.2.3-arm64.zip", "dev.znotes.new", "New.")
        self.sums()
        self.draft()
        self.assertEqual(self.text.count("`dev.znotes.new-1.2.3-arm64.zip`. New."), 2)

    def test_another_run_replaces_the_files_of_the_draft(self):
        self.releases.append({"tag_name": TAG, "draft": True, "assets": [{"name": IMAGE}, {"name": "old.zip"}]})
        self.draft()
        self.assertEqual([call[:3] for call in self.calls], [("release", "upload", TAG), ("release", "delete-asset", TAG)])
        self.assertIn("--clobber", self.calls[0])
        self.assertEqual(self.calls[1][3], "old.zip")

    def test_published_release_is_not_changed(self):
        self.releases.append({"tag_name": TAG, "draft": False, "assets": []})
        with self.assertRaisesRegex(Failed, "already published"):
            self.draft()
        self.releases.append({"tag_name": TAG, "draft": True, "assets": []})
        with self.assertRaisesRegex(Failed, "already published"):
            self.draft()
        self.assertEqual(self.calls, [])

    def test_two_drafts(self):
        self.releases += [{"tag_name": TAG, "draft": True, "assets": []}] * 2
        with self.assertRaisesRegex(Failed, "2 drafts"):
            self.draft()
        self.assertEqual(self.calls, [])

    def test_wrong_files(self):
        (self.folder / IMAGE).write_bytes(b"cut")
        with self.assertRaisesRegex(Failed, re.escape(IMAGE)):
            self.draft()
        (self.folder / IMAGE).rename(self.folder / "znotes-0.0.0-arm64.dmg")
        self.sums()
        with self.assertRaisesRegex(Failed, "one image"):
            self.draft()
        self.assertEqual(self.calls, [])


class WorkflowTests(unittest.TestCase):
    def test_only_the_draft_can_write(self):
        text = WORKFLOW.read_text()
        self.assertEqual(len(re.findall(r"\bwrite\b", re.sub(r"#.*", "", text))), 1)
        self.assertIn("contents: write", text[text.index("\n  draft:"):])
        self.assertIn("\npermissions:\n  contents: read\n", text[:text.index("\njobs:")])


if __name__ == "__main__":
    unittest.main()
