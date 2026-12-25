#!/usr/bin/env python3
"""Tests of bench-actions.py with a stub of the app: python3 scripts/test_bench_actions.py"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "bench-actions.py"
# Writes what the step "perf" of the app writes. SLOW: this action takes a second. BROKEN: the app ends at this action.
STUB = """#!{python}
import json, os, sys
log = open(os.environ["STUB_LOG"], "a")
log.write(json.dumps([os.environ["ZNOTES_SUPPORT_DIR"], os.environ["HOME"]]) + "\\n")
for step in json.load(open(os.environ["ZNOTES_TEST_SCRIPT"])):
    if step["op"] == "open" and not os.path.exists(step["path"]):
        sys.exit(4)
    if step["op"] != "perf":
        continue
    if step["name"] == os.environ.get("BROKEN"):
        sys.exit(3)
    ms = 1000 if step["name"] == os.environ.get("SLOW") else 1
    samples = {{k: [ms] * step["count"] for k in ("action", "drawn", "settled", "cpu", "paragraphs")}}
    json.dump({{"samples": samples, "load": 2.5, "textLength": 3}}, open(step["path"], "w"))
"""


class BenchActions(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        self.app = self.root / "app"
        self.app.write_text(STUB.format(python=sys.executable))
        self.app.chmod(0o755)

    def run_script(self, **env):
        env = dict(os.environ, ZNOTES_BENCH_APP=str(self.app), STUB_LOG=str(self.root / "log"),
                   GITHUB_STEP_SUMMARY=str(self.root / "summary"), **env)
        return subprocess.run([sys.executable, "-B", str(SCRIPT)], env=env, capture_output=True, text=True)

    def rows(self, output):
        """Title → the other cells."""
        cells = [[c.strip() for c in line.strip("| ").split(" | ")] for line in output.splitlines() if line.startswith("| ")]
        return {row[0]: row[1:] for row in cells[2:]}

    def test_every_action_has_a_row_with_the_load(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.rows(result.stdout)
        for mode in ("HTML", "HTML, no wrap", "50 MB", "50 MB, no wrap"):
            for action in ("font size", "invisibles", "typing", "scrolling"):
                self.assertIn(f"{mode}: {action}", rows)
        for kind in ("LF", "CRLF", "CR", "mixed"):
            for action in ("open the file", "typing"):
                self.assertIn(f"50 MB, {kind}: {action}", rows)
        for title, row in rows.items():
            self.assertEqual((row[3], row[5]), ("ok", "2.5"), title)
        self.assertIn("Load average:", result.stdout)
        self.assertIn(result.stdout.strip(), (self.root / "summary").read_text())

    def test_the_app_has_its_own_folders(self):
        self.run_script()
        launches = [json.loads(line) for line in (self.root / "log").read_text().splitlines()]
        folders = [folder for launch in launches for folder in launch]
        self.assertEqual(len(set(folders)), len(folders))
        for folder in folders:
            self.assertIn("znotes-bench-", folder)
            self.assertFalse(os.path.exists(folder), "not removed")

    def test_a_slow_action_is_marked_and_does_not_fail(self):
        result = self.run_script(SLOW="font")
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = self.rows(result.stdout)
        self.assertEqual({title for title, row in rows.items() if row[3] == "over"},
                         {f"{mode}: font size" for mode in ("HTML", "HTML, no wrap", "50 MB", "50 MB, no wrap")})

    def test_an_action_that_was_not_measured_fails(self):
        result = self.run_script(BROKEN="theme")
        self.assertEqual(result.returncode, 1)
        rows = self.rows(result.stdout)
        self.assertEqual(rows["HTML: invisibles"][3], "ok")
        self.assertEqual(rows["HTML: theme"][3], "not measured")
        self.assertEqual(rows["50 MB: typing"][3], "ok", "the other launches go on")


if __name__ == "__main__":
    unittest.main()
