#!/usr/bin/env python3
"""Tests of scripts/ci.sh and of `make test` with stubs instead of the builds and the checks: python3 scripts/test_ci.py"""
import fcntl
import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = pathlib.Path(__file__).resolve().parent
REAL = ("ci.sh", "env.sh", "run_queue.py", "stop_tree.py")
PARTS = ("rust", "tests", "release")
LIMIT = 30  # seconds; only a failure takes that long

# A build: a compiler in its own process group, as SwiftPM starts it, that ignores SIGTERM. Both write their numbers.
BUILD = """
import os, signal, subprocess, sys, time
part, folder = sys.argv[1:]
if part == "compiler":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    open(os.path.join(folder, f"pid-{os.getpid()}"), "w").close()
    time.sleep(100)
print("log of", part, flush=True)
mode = os.environ["STUB_MODE"]
if mode == "hang":
    open(os.path.join(folder, f"pid-{os.getpid()}"), "w").close()
    compiler = subprocess.Popen([sys.executable, __file__, "compiler", folder], start_new_session=True)
    while not os.path.exists(os.path.join(folder, f"pid-{compiler.pid}")):
        time.sleep(0.01)
    open(os.path.join(folder, f"started-{part}"), "w").close()
    time.sleep(100)
open(os.path.join(folder, f"started-{part}"), "w").close()
sys.exit(mode == part)
"""

SWIFT = """#!/bin/sh
case "$*" in
  --version) exit 0 ;;
  *release*) part=release ;;
  build*) part=tests ;;
  *) exit 0 ;;
esac
exec python3 "$STUB_FOLDER/build.py" $part "$STUB_FOLDER"
"""


class Runs(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = pathlib.Path(temp.name)
        self.project = self.folder / "project"
        scripts = self.project / "scripts"
        scripts.mkdir(parents=True)
        shutil.copy(SCRIPTS.parent / "Makefile", self.project)
        for name in REAL:
            shutil.copy(SCRIPTS / name, scripts)
        # Every other script does nothing.
        used = (SCRIPTS / "ci.sh").read_text() + (SCRIPTS.parent / "Makefile").read_text()
        for name in set(re.findall(r"scripts/(\w+\.py)", used)) - set(REAL):
            (scripts / name).write_text("")
        steps = "SELECTED=full RUN_TESTS=1 RUN_SDK=0 RUN_MARKDOWN=0 RUN_CSV=0 RUN_BUNDLE=1"
        (scripts / "select_tests.py").write_text(f"import sys\nif '--steps' in sys.argv: print('{steps}')\n")
        (self.folder / "build.py").write_text(BUILD)
        self.program(self.folder / "bin" / "swift", SWIFT)
        self.program(self.project / "sdk/rust/examples/uppercase/build.sh",
                     '#!/bin/sh\npython3 "$STUB_FOLDER/build.py" rust "$STUB_FOLDER"\n')
        for name in ("markdown", "csv"):
            self.program(self.project / "plugins" / name / "build.sh", "#!/bin/sh\n")
        self.lock = self.folder / "lock"
        # MAKE*: these tests are themselves a part of `make test`.
        dropped = ("CI", "ZNOTES_NO_QUEUE", "ZNOTES_OPTIMIZED_TESTS", "GITHUB_STEP_SUMMARY", "MAKEFLAGS", "MAKELEVEL", "MFLAGS")
        self.environment = {name: value for name, value in os.environ.items() if name not in dropped}
        self.environment.update(PATH=f"{self.folder / 'bin'}:{os.environ['PATH']}", STUB_FOLDER=str(self.folder),
                                STUB_MODE="pass", ZNOTES_QUEUE_FILE=str(self.lock), ZNOTES_TEST_SELECTION="unused",
                                TMPDIR=str(self.folder / "tmp"))
        (self.folder / "tmp").mkdir()
        self.addCleanup(self.kill_stubs)

    def program(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(0o755)

    def start(self, *command, mode="pass"):
        """A run in its own process group, as in a terminal."""
        with open(self.folder / "log", "wb") as log:
            run = subprocess.Popen(command, cwd=self.project, env={**self.environment, "STUB_MODE": mode}, stdout=log, stderr=log,
                                   start_new_session=True,
                                   # Ctrl+C is ignored in what `make check &` starts, and so it would be in our runs.
                                   preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
        self.addCleanup(self.stop, run)
        return run

    def stop(self, run):
        try:
            os.killpg(run.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        run.wait()

    def stubs(self):
        """The processes of the builds that are still there."""
        listing = subprocess.run(["ps", "-axo", "pid=,stat=,command="], capture_output=True, text=True, errors="replace").stdout
        rows = [row.split(None, 2) for row in listing.splitlines()]
        return [int(row[0]) for row in rows if not row[1].startswith("Z") and str(self.folder / "build.py") in row[-1]]

    def kill_stubs(self):
        for pid in self.stubs():
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def log(self):
        return (self.folder / "log").read_text()

    def started(self, part):
        return (self.folder / f"started-{part}").exists()

    def until(self, condition, what):
        end = time.monotonic() + LIMIT
        while not condition():
            self.assertLess(time.monotonic(), end, f"{what}\n{self.log()}")
            time.sleep(0.05)

    def interrupt(self, send, *command):
        run = self.start(*command, mode="hang")
        self.until(lambda: all(map(self.started, PARTS)), "the builds did not start")
        self.assertEqual(len(self.stubs()), 2 * len(PARTS))
        send(run)
        code = run.wait(LIMIT)
        # At once: the end of the run frees the queue.
        self.assertEqual(self.stubs(), [])
        self.assertNotEqual(code, 0)
        self.assertEqual(list((self.folder / "tmp").iterdir()), [], "temporary files are left")

    def test_ctrl_c_ends_the_builds(self):
        self.interrupt(lambda run: os.killpg(run.pid, signal.SIGINT), "make", "check")

    def test_sigterm_ends_the_builds(self):
        self.interrupt(lambda run: run.terminate(), "make", "check")

    def test_sigterm_to_the_script_ends_the_builds(self):
        self.interrupt(lambda run: run.terminate(), "scripts/ci.sh", "--changed")

    def test_a_failed_build_shows_all_the_logs(self):
        for failed in PARTS:
            with self.subTest(failed):
                run = self.start("scripts/ci.sh", mode=failed)
                self.assertEqual(run.wait(LIMIT), 1)
                for part in PARTS:
                    self.assertIn(f"=== build: {part}\nlog of {part}\n", self.log())
                self.assertIn(f"ci.sh: build failed: {failed}\n", self.log())

    def test_make_j_test_builds_only_with_the_queue(self):
        with open(self.lock, "w") as other:
            fcntl.flock(other, fcntl.LOCK_EX)
            json.dump({"pid": os.getpid() + 1, "name": "make other", "started": time.time()}, other)
            other.flush()
            run = self.start("make", "-j8", "test")
            self.until(lambda: "waiting for make other" in self.log(), "make test does not wait")
            time.sleep(0.5)
            self.assertFalse(self.started("tests"), "the build did not wait for the queue")
        self.assertEqual(run.wait(LIMIT), 0, self.log())
        self.assertTrue(self.started("tests"))

    def test_make_build_does_not_wait(self):
        with open(self.lock, "w") as other:
            fcntl.flock(other, fcntl.LOCK_EX)
            self.assertEqual(self.start("make", "build").wait(LIMIT), 0, self.log())
        self.assertTrue(self.started("tests"))


if __name__ == "__main__":
    unittest.main()
