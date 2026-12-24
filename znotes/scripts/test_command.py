#!/usr/bin/env python3
"""Tests of bin/znotes: python3 scripts/test_command.py"""
import os
import pathlib
import subprocess
import tempfile
import unittest

COMMAND = pathlib.Path(__file__).resolve().parent.parent / "bin" / "znotes"
BY_ID = ["-b", "com.ivzhi.znotes"]
# Names that look like options or a URL, or that a shell could split or expand.
NAMES = ["-a", "--args", "--stdout", "-n", "--", "mailto:x", "a b", "*", "two\nlines", "notes.md"]


class Command(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = pathlib.Path(temp.name)
        self.log = root / "open.log"
        self.files = root / "files"
        self.files.mkdir()
        stub = root / "stub" / "open"
        stub.parent.mkdir()
        stub.write_text('#!/bin/sh\n: > "$OPEN_LOG"\nfor a in "$@"; do printf \'%s\\0\' "$a" >> "$OPEN_LOG"; done\n')
        stub.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{stub.parent}{os.pathsep}{os.environ['PATH']}",
                        OPEN_LOG=str(self.log), LC_ALL="C")
        self.env.pop("ZNOTES_APP", None)

    def create(self, *names: str) -> None:
        for name in names:
            (self.files / name).write_text("text")

    def run_command(self, *args: str, **env: str) -> subprocess.CompletedProcess:
        return subprocess.run([str(COMMAND), *args], cwd=self.files, env=dict(self.env, **env),
                              capture_output=True, text=True)

    def open_args(self, *args: str, **env: str) -> list[str]:
        result = self.run_command(*args, **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.log.read_text().split("\0")[:-1]

    def test_all_files_of_a_folder(self):
        self.create(*NAMES)
        result = subprocess.run(["/bin/sh", "-c", '"$0" *', str(COMMAND)], cwd=self.files, env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log.read_text().split("\0")[:-1],
                         [*BY_ID, "--", *(f"./{name}" for name in sorted(NAMES))])

    def test_app_from_the_environment(self):
        self.create(*NAMES)
        self.assertEqual(self.open_args(*NAMES, ZNOTES_APP="/x/znotes.app"),
                         ["-a", "/x/znotes.app", "--", *(f"./{name}" for name in NAMES)])

    def test_absolute_and_relative_paths(self):
        self.create("-a", "b")
        absolute = str(self.files / "b")
        self.assertEqual(self.open_args(absolute, "./-a", "../files/b"),
                         [*BY_ID, "--", absolute, "././-a", "./../files/b"])

    def test_no_files(self):
        self.assertEqual(self.open_args(), BY_ID)
        self.assertEqual(self.open_args(ZNOTES_APP="/x/znotes.app"), ["-a", "/x/znotes.app"])

    def test_help(self):
        for option in ("-h", "--help"):
            result = self.run_command(option)
            self.assertEqual(result.returncode, 2)
            self.assertIn("usage: znotes", result.stderr)
            self.assertFalse(self.log.exists())

    def test_not_a_file(self):
        (self.files / "-d").mkdir()
        for name, message in (("-missing", "no such file"), ("-d", "is a directory")):
            result = self.run_command(name)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stderr, f"znotes: {name}: {message}\n")
            self.assertFalse(self.log.exists())


if __name__ == "__main__":
    unittest.main()
