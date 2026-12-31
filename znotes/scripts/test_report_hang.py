#!/usr/bin/env python3
"""Tests of scripts/report_hang.py: python3 scripts/test_report_hang.py"""
import os
import pathlib
import pwd
import re
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import report_hang

SCRIPTS = pathlib.Path(__file__).resolve().parent
HOME = "/Us" + "ers/somebody"
PAIRS = [("/private/tmp/x", "<tmp>"), ("/tmp/x", "<tmp>"), (f"{HOME}/work", "<repository>"), (HOME, "~"),
         ("Some Body", "<user>"), ("somebody", "<user>"), ("Bodys-Mac", "<computer>")]


class Report(unittest.TestCase):
    def test_a_process_that_does_not_end(self):
        with tempfile.TemporaryDirectory() as folder:
            log = pathlib.Path(folder, "log")
            user = pwd.getpwuid(os.getuid())
            log.write_text("".join(f"line {i}\n" for i in range(100)) + f"{user.pw_dir}/a {folder}/b {socket.gethostname()}\n")
            ready = pathlib.Path(folder, "ready")
            code = "import subprocess, sys; child = subprocess.Popen(['sleep', '100']); open(sys.argv[1], 'w').close(); child.wait()"
            app = subprocess.Popen([sys.executable, "-c", code, str(ready)], start_new_session=True)
            try:
                end = time.monotonic() + 30
                while not ready.exists() and time.monotonic() < end:
                    time.sleep(0.05)
                run = subprocess.run([sys.executable, "-B", str(SCRIPTS / "report_hang.py"), str(app.pid), "wysiwyg", str(log)],
                                     capture_output=True, text=True)
                self.assertIsNone(app.poll(), "the report must not end the process")
            finally:
                os.killpg(app.pid, 9)
                app.wait()
        text = run.stderr
        self.assertEqual((run.returncode, run.stdout), (0, ""), text)
        self.assertIn("scenario: wysiwyg\n", text)
        self.assertRegex(text, rf"(?m)^ *{app.pid} +{os.getpid()} +S")
        self.assertRegex(text, r"(?m)^ *\d+ +%d .* sleep *$" % app.pid)
        self.assertRegex(text, r"\d+ Thread_\w+.*Main Thread|\d+ Thread_\w+.*com\.apple\.main-thread")
        self.assertIn("(in libsystem_kernel.dylib)", text)
        self.assertNotIn("Binary Images", text)
        self.assertIn("\nline 99\n~/a <tmp>/", text)
        self.assertNotIn("line 50\n", text)
        for secret in (user.pw_dir, str(SCRIPTS.parent), folder, socket.gethostname()):
            self.assertNotIn(secret, text)

    def test_a_process_that_has_ended(self):
        app = subprocess.Popen(["true"])
        app.wait()
        run = subprocess.run([sys.executable, "-B", str(SCRIPTS / "report_hang.py"), str(app.pid), "again", "/no/such/log"],
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("--- end of its log\nnone: FileNotFoundError", run.stderr)
        self.assertTrue(run.stderr.endswith("=== end of the report\n"))

    def test_private_names_and_paths(self):
        for text, expected in {
            f"{HOME}/work/znotes/build": "<repository>/znotes/build",
            f"{HOME}/Library {HOME}": "~/Library ~",
            "/private/tmp/x/log /tmp/x/log": "<tmp>/log <tmp>/log",
            "/tmp/xyz": "/tmp/xyz",
            "SomeBody on bodys-mac:1, some body": "<user> on <computer>:1, <user>",
            "somebodyElse()": "somebodyElse()",
            "/Us" + "ers/another/file": "/Us" + "ers/<user>/file",
            "/Us" + "ers/USER/*/znotes.app": "/Us" + "ers/USER/*/znotes.app",
        }.items():
            with self.subTest(text):
                self.assertEqual(report_hang.redact(text, PAIRS), expected)

    def test_a_program_that_does_not_end(self):
        start = time.monotonic()
        self.assertEqual(report_hang.output("sh", "-c", "echo begun; exec sleep 100", limit=1), "begun\nsh: no end in 1 s\n")
        self.assertLess(time.monotonic() - start, 20)
        self.assertIn("no-such-program", report_hang.output("no-such-program"))

    def test_ps_that_does_not_end(self):
        with tempfile.TemporaryDirectory() as folder:
            stub = pathlib.Path(folder, "ps")
            stub.write_text("#!/bin/sh\nexec sleep 100\n")
            stub.chmod(0o755)
            start = time.monotonic()
            with mock.patch.dict(os.environ, PATH=f"{folder}:{os.environ['PATH']}"), \
                    mock.patch.object(report_hang.output, "__kwdefaults__", {"limit": 1}):
                self.assertEqual(report_hang.family(7), [7])
                self.assertEqual(report_hang.state(7), "ps: no end in 1 s\n")
            self.assertLess(time.monotonic() - start, 20)

    def test_names_of_the_functions(self):
        def line(offset):
            return f"+ 7 ???  (in znotes)  load address 0x1000 + {offset:#x}  [{0x1000 + offset:#x}]"
        stacks = "\n".join([line(0x20), line(0x10), line(0x20), "+ 7 start  (in dyld) + 6  [0x5]"])
        with tempfile.TemporaryDirectory() as folder:
            build = pathlib.Path(folder, ".build/ci-release/arm64-apple-macosx/release/znotes")
            build.parent.mkdir(parents=True)
            build.touch()

            def names(of_app, of_build):
                def output(*command, **_):
                    if "atos" in command:
                        self.assertEqual(command[-4:], ("-l", "0x1000", "0x1010", "0x1020"))
                        return "a() (in znotes) (A.swift:1)\nb() (in znotes) (B.swift:2)\n"
                    return f"UUID: {of_build if command[-1] == str(build) else of_app} (arm64) x\n"
                with mock.patch.object(report_hang, "PROJECT", pathlib.Path(folder)), mock.patch.object(report_hang, "output", output):
                    return report_hang.with_names(stacks)
            named = names("A-1", "A-1")
            self.assertEqual(re.findall(r"7 (\w+)", named), ["b", "a", "b", "start"])
            self.assertIn("+ 7 b() (in znotes) (B.swift:2)  [0x1020]\n", named)
            self.assertEqual(names("A-1", "B-2"), stacks, "another build")


if __name__ == "__main__":
    unittest.main()
