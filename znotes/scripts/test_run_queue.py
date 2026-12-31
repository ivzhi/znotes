#!/usr/bin/env python3
"""Tests of scripts/run_queue.py: python3 scripts/test_run_queue.py"""
import os
import pathlib
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = pathlib.Path(__file__).resolve().parent
QUEUE = f"'{sys.executable}' -B '{SCRIPTS / 'run_queue.py'}' --owner $$"
LIMIT = 30  # seconds; only a failure takes that long


class Queue(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = pathlib.Path(temp.name)
        self.lock = self.folder / "lock"
        self.environment = {name: value for name, value in os.environ.items() if name not in ("CI", "ZNOTES_NO_QUEUE")}
        self.environment.update(ZNOTES_QUEUE_FILE=str(self.lock), ZNOTES_QUEUE_REPORT_SECONDS="1")

    def start(self, name, then="", **environment):
        """A run: takes the queue, makes the file `name`, does `then`. Every run has its own process group, as in a terminal."""
        log = open(self.folder / f"{name}.log", "wb")
        self.addCleanup(log.close)
        run = subprocess.Popen(["/bin/sh", "-c", f"set -e; {QUEUE} 'make {name}'; : >'{self.folder / name}'; {then}"],
                               stdout=log, stderr=log, env={**self.environment, **environment}, start_new_session=True,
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

    def output(self, name):
        return (self.folder / f"{name}.log").read_text()

    def until(self, condition, what):
        end = time.monotonic() + LIMIT
        while not condition():
            self.assertLess(time.monotonic(), end, what)
            time.sleep(0.05)

    def until_runs(self, name):
        self.until((self.folder / name).exists, f"{name} did not get the queue")

    def until_waits(self, name):
        self.until(lambda: "waiting for" in self.output(name), f"{name} does not wait")
        self.assertFalse((self.folder / name).exists())

    def pair(self, then="sleep 100"):
        """The first run has the queue, the second one waits."""
        first = self.start("first", then)
        self.until_runs("first")
        second = self.start("second")
        self.until_waits("second")
        return first, second

    def assert_second_runs(self, second):
        self.until_runs("second")
        self.assertEqual(second.wait(LIMIT), 0)

    def test_the_second_run_waits_and_says_for_whom_and_how_long(self):
        first, second = self.pair(f"while [ ! -e '{self.folder / 'end'}' ]; do sleep 0.1; done")
        self.until(lambda: self.output("second").count("waiting for") > 1, "the message is not repeated")
        self.assertRegex(self.output("second"), rf"waiting for make first of another run, process {first.pid}, "
                                                r"it started \d+ s ago; waited [1-9]\d* s\.")
        self.assertFalse((self.folder / "second").exists())
        (self.folder / "end").touch()
        self.assertEqual(first.wait(LIMIT), 0)
        self.assert_second_runs(second)
        self.assertRegex(self.output("second"), r"the queue is free, waited \d+ s")

    def test_a_failed_run_frees_the_queue(self):
        first, second = self.pair("sleep 2; exit 3")
        self.assertEqual(first.wait(LIMIT), 3)
        self.assert_second_runs(second)

    def test_ctrl_c_frees_the_queue(self):
        first, second = self.pair()
        os.killpg(first.pid, signal.SIGINT)
        self.assertNotEqual(first.wait(LIMIT), 0)
        self.assert_second_runs(second)

    def test_kill_9_frees_the_queue(self):
        first, second = self.pair()
        first.kill()  # only the run: what it has started goes on
        first.wait()
        self.assert_second_runs(second)

    def test_ctrl_c_ends_the_wait(self):
        first, second = self.pair()
        os.killpg(second.pid, signal.SIGINT)
        self.assertNotEqual(second.wait(LIMIT), 0)
        self.assertFalse((self.folder / "second").exists())
        self.stop(first)
        third = self.start("third")
        self.until_runs("third")
        self.assertEqual(third.wait(LIMIT), 0)

    def test_a_killed_run_does_not_take_the_queue_later(self):
        first, second = self.pair()
        second.kill()
        second.wait()
        third = self.start("third")
        self.until_waits("third")
        self.stop(first)
        self.until_runs("third")

    def test_the_order_of_the_runs_is_kept(self):
        order = self.folder / "order"
        first = self.start("first", "sleep 100")
        self.until_runs("first")
        names = ["second", "third", "fourth"]
        runs = []
        for name in names:
            runs.append(self.start(name, f"echo {name} >>'{order}'"))
            self.until_waits(name)
        self.stop(first)
        for run in runs:
            self.assertEqual(run.wait(LIMIT), 0)
        self.assertEqual(order.read_text().split(), names)

    def inner(self):
        script = self.folder / "inner.sh"
        script.write_text(f"{QUEUE} 'make inner' || exit 1\necho inner done\n")
        return f"/bin/sh '{script}'"

    def test_a_run_inside_a_run_does_not_wait(self):
        run = self.start("outer", self.inner())
        self.assertEqual(run.wait(LIMIT), 0, self.output("outer"))
        self.assertEqual(self.output("outer"), "inner done\n")

    def test_the_inner_run_does_not_free_the_queue(self):
        self.start("first", f"{self.inner()}; sleep 100")
        self.until(lambda: "inner done" in self.output("first"), "the inner run waits")
        self.start("second")
        self.until_waits("second")

    def test_make_has_the_queue_until_it_ends(self):
        makefile = self.folder / "Makefile"
        # As in the target `test`: the next line is another shell.
        makefile.write_text(f"all:\n\t@{QUEUE.replace('$$', '$$PPID')} 'make first'\n\t@: >first\n\t@sleep 100\n")
        run = subprocess.Popen(["make", "-C", str(self.folder)], env=self.environment, start_new_session=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(self.stop, run)
        self.until_runs("first")
        second = self.start("second")
        self.until_waits("second")
        self.assertIn(f"process {run.pid},", self.output("second"))
        self.stop(run)
        self.assert_second_runs(second)

    def test_nobody_waits_without_the_queue_and_in_ci(self):
        self.start("first", "sleep 100")
        self.until_runs("first")
        for name, variable in (("bypass", "ZNOTES_NO_QUEUE"), ("ci", "CI")):
            run = self.start(name, **{variable: "1"})
            self.assertEqual(run.wait(LIMIT), 0)
            self.assertEqual(self.output(name), "")

    def test_a_file_that_is_left_behind_blocks_nobody(self):
        self.lock.write_text(f'{{"pid": {os.getpid()}, "name": "make old", "started": 0}}')
        run = self.start("first")
        self.assertEqual(run.wait(LIMIT), 0)
        self.assertEqual(self.output("first"), "")

    def test_the_output_ends_with_the_run(self):
        # `make check | tee log` would hang if the process that holds the lock kept the pipe.
        run = subprocess.run(["/bin/sh", "-c", f"{QUEUE} 'make first'; (sleep 0.1; echo end)"], env=self.environment,
                             capture_output=True, text=True, timeout=LIMIT)
        self.assertEqual(run.stdout, "end\n")

    def test_the_runs_of_the_project_use_the_queue(self):
        self.assertRegex((SCRIPTS / "ci.sh").read_text(), r"(?m)^python3 -B scripts/run_queue\.py --owner \$\$ ")
        makefile = (SCRIPTS.parent / "Makefile").read_text()
        self.assertRegex(makefile, r"(?m)^test: l10n-check queue build$")
        self.assertTrue(re.search(r"(?m)^queue:\n\t@python3 -B scripts/run_queue\.py --owner \$\$PPID ", makefile))


if __name__ == "__main__":
    unittest.main()
