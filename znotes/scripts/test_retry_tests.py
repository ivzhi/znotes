#!/usr/bin/env python3
"""Tests of retry_tests.py with a stub of swift: python3 scripts/test_retry_tests.py"""
import contextlib
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import retry_tests

SCRIPT = pathlib.Path(__file__).resolve().parent / "retry_tests.py"
# Call N prints the output N and exits with the code N.
STUB = """import json, os, pathlib, sys
root = pathlib.Path(__file__).parent
calls = json.loads((root / "calls").read_text())
(root / "calls").write_text(json.dumps(calls + [sys.argv[1:]]))
with (root / "seeds").open("a") as file:
    print(os.environ["ZNOTES_SEED"], file=file)
output, code = json.loads((root / "runs").read_text())[len(calls)]
print(output, end="")
sys.exit(code)
"""


def log(results: dict[str, str], suite: str = "All", outside: int = 0) -> str:
    """The output of XCTest; `outside`: failures that belong to no test."""
    lines = [f"Test Suite '{suite} tests' started at 2026-01-01 00:00:00.000."]
    for test, result in results.items():
        name = "-[" + test.replace("/", " ") + "]"
        lines.append(f"Test Case '{name}' started.")
        if result == "failed":
            lines.append(f"/x/a.swift:1: error: {name} : XCTAssertTrue failed")
        lines.append(f"Test Case '{name}' {result} (0.001 seconds).")
    lines += ["/x/a.swift:2: error: BTests : failed - class"] * outside
    failures = list(results.values()).count("failed") + outside
    skipped = list(results.values()).count("skipped")
    lines.append(f"Test Suite '{suite} tests' {'failed' if failures else 'passed'} at 2026-01-01 00:00:00.000.")
    lines.append(f"\t Executed {len(results)} test{'s' * (len(results) != 1)}, with "
                 + (f"{skipped} test{'s' * (skipped != 1)} skipped and " if skipped else "")
                 + f"{failures} failure{'s' * (failures != 1)} (0 unexpected) in 0.1 (0.1) seconds")
    return "\n".join(lines) + "\n"


def note(*targets: str) -> str:
    """The last lines of SwiftPM 6.3 after a failed run."""
    return "Note: Some test targets reported failures:\n" + "".join(f"  - {target}\n" for target in targets)


def again(test: str, result: str) -> tuple[str, int]:
    return log({test: result}, "Selected"), int(result == "failed")


A, B, C = "M.ATests/testA", "M.ATests/testB", "M.BTests/testC"
ONE_FAILED = log({A: "passed", B: "failed", C: "skipped"})


def choice(*classes: str, repeat: bool = False, full: bool = False) -> dict:
    """What select_tests.py writes."""
    return {"classes": list(classes), "filter": None if full else "F", "repeat": repeat, "by_files": None}


class Retry(unittest.TestCase):
    def run_script(self, *runs: tuple[str, int], selection: dict | None = None,
                   seed: str = "") -> tuple[int, list[list[str]], str]:
        """Returns the exit code, the calls of swift and the report; `self.seeds` gets ZNOTES_SEED of every call."""
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            (root / "swift.py").write_text(STUB)
            (root / "runs").write_text(json.dumps(runs))
            (root / "calls").write_text("[]")
            report, summary = root / "report", root / "summary"
            report.touch()
            summary.touch()
            options = []
            if selection:
                (root / "selection").write_text(json.dumps(selection))
                options = ["--selection", str(root / "selection")]
            result = subprocess.run([sys.executable, str(SCRIPT), *options, str(report), sys.executable, str(root / "swift.py"), "test"],
                                    env=dict(os.environ, GITHUB_STEP_SUMMARY=str(summary), ZNOTES_SEED=seed),
                                    capture_output=True, text=True)
            self.assertEqual(report.read_text(), summary.read_text())
            self.seeds = (root / "seeds").read_text().split()
            return result.returncode, json.loads((root / "calls").read_text()), report.read_text()

    def run_hanging(self, output: str, limit: float = 1) -> tuple[int, str, str]:
        """A stub that prints `output`, leaves a child process and waits. Returns the code, the output and the report."""
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            (root / "swift.py").write_text(
                "import os, subprocess, sys, time\n"
                "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])\n"
                "print('child', child.pid)\n"
                "print('unbuffered', os.environ.get('NSUnbufferedIO'))\n"
                f"print({output!r}, end='', flush=True)\n"
                "time.sleep(float(sys.argv[1]))\n")
            report = root / "report"
            report.touch()
            started = time.monotonic()
            env = dict(os.environ, ZNOTES_TEST_HANG_SECONDS=str(limit), GITHUB_STEP_SUMMARY="")
            result = subprocess.run([sys.executable, str(SCRIPT), str(report), sys.executable, str(root / "swift.py"),
                                     "60" if "Executed" not in output else "3"],
                                    env=env, capture_output=True, text=True, timeout=50)
            self.assertLess(time.monotonic() - started, 40)
            return result.returncode, result.stdout + result.stderr, report.read_text()

    def assert_killed(self, output: str) -> None:
        pid = int(output.split("child ")[1].split()[0])
        for _ in range(50):
            state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
            if not state or state.startswith("Z"):
                return
            time.sleep(0.1)
        self.fail(f"process {pid} is alive")

    def test_hung_test(self):
        start = "Test Suite 'All tests' started at 2026-01-01 00:00:00.000.\n"
        code, output, report = self.run_hanging(start + "Test Case '-[M.ATests testA]' started.\n")
        self.assertEqual(code, 1)
        self.assertIn("unbuffered YES", output)
        self.assertIn("hang in M.ATests/testA", report)
        self.assertNotIn("second try", output)
        self.assert_killed(output)

    def test_hang_between_tests(self):
        code, _, report = self.run_hanging(log({A: "passed"}).split("Test Suite 'All tests' passed")[0])
        self.assertEqual(code, 1)
        self.assertIn(f"hang after {A}", report)

    def test_hang_in_a_second_try_keeps_the_earlier_ones(self):
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            first = log({A: "failed", B: "failed"})
            hanging = f"Test Case '-[{B.replace('/', ' ')}]' started.\n"
            (root / "swift.py").write_text(
                "import sys, time\n"
                "if '--filter' not in sys.argv:\n"
                f"    print({first!r}, end=''); sys.exit(1)\n"
                "if 'testA' in sys.argv[-1]:\n"
                f"    print({log({A: 'passed'}, 'Selected')!r}, end=''); sys.exit(0)\n"
                f"print({hanging!r}, end='', flush=True)\n"
                "time.sleep(60)\n")
            report = root / "report"
            report.touch()
            result = subprocess.run([sys.executable, str(SCRIPT), str(report), sys.executable, str(root / "swift.py"), "test"],
                                    env=dict(os.environ, ZNOTES_TEST_HANG_SECONDS="1", GITHUB_STEP_SUMMARY=""),
                                    capture_output=True, text=True, timeout=50)
            text = report.read_text()
            self.assertEqual(result.returncode, 1)
            self.assertIn("passed only on the second try", text)
            self.assertIn(A, text)
            self.assertIn(f"hang in {B}", text)

    def test_silence_outside_the_tests(self):
        """The end of a run takes its time (the stub sleeps longer than the limit), and so does a build."""
        self.assertEqual(self.run_hanging(log({A: "passed"}))[0::2], (0, ""))

    def assert_not_repeated(self, output: str, code: int = 1) -> None:
        returned, calls, report = self.run_script((output, code))
        self.assertNotEqual(returned, 0)
        self.assertEqual(calls, [["test"]])
        self.assertEqual(report, "")

    def test_green_run(self):
        self.assertEqual(self.run_script((log({A: "passed"}), 0)), (0, [["test"]], ""))

    def test_second_try_passes(self):
        code, calls, report = self.run_script((ONE_FAILED, 1), again(B, "passed"))
        self.assertEqual(code, 0)
        self.assertEqual(calls, [["test"], ["test", "--skip-build", "--filter", r"^M\.ATests/testB$"]])
        self.assertIn("second try", report)
        self.assertIn(B, report)
        self.assertNotIn(A, report)

    def test_second_try_fails(self):
        code, calls, report = self.run_script((ONE_FAILED, 1), again(B, "failed"))
        self.assertEqual((code, len(calls)), (1, 2))
        self.assertIn("failed twice", report)
        self.assertNotIn("second try", report)

    def test_every_failed_test_is_repeated_once(self):
        first = log({A: "failed", B: "passed", C: "failed"})
        code, calls, report = self.run_script((first, 1), again(A, "failed"), again(C, "passed"))
        self.assertEqual((code, len(calls)), (1, 3))
        self.assertLess(report.index(A), report.index("second try"))
        self.assertLess(report.index("second try"), report.index(C))

    def test_second_try_has_to_run_the_test(self):
        crash = f"Test Case '-[{B.replace('/', ' ')}]' started.\nerror: Exited with unexpected signal code 5\n"
        for second in [again(B, "skipped"), ("warning: No matching test cases were run\n", 0), again(A, "passed"),
                       (crash, 1)]:
            with self.subTest(second):
                self.assertEqual(self.run_script((ONE_FAILED, 1), second)[0], 1)

    def test_a_total_for_every_test_target(self):
        """SwiftPM of Xcode 26 runs the targets one by one, also those without the repeated test."""
        first = log({A: "passed"}) + log({B: "failed"}) + log({C: "passed"}) + note("M (XCTest)")
        empty = log({}, "Selected")
        second = empty + log({B: "passed"}, "Selected") + empty
        self.assertEqual(self.run_script((first, 1), (second, 0))[0], 0)
        self.assert_not_repeated(first + "Test Suite 'All tests' started at 2026-01-01 00:00:00.000.\n")

    def test_failed_targets(self):
        """A process can fail after its tests passed, for example with _exit(3): only the list of SwiftPM shows it."""
        d, e = "my_tests.DTests/testD", "N.ETests/testE"
        first = log({d: "failed"}) + log({e: "passed"})
        self.assertEqual(self.run_script((first + note("my-tests (XCTest)"), 1), again(d, "passed"))[0], 0)
        both = log({d: "failed"}) + log({e: "failed"}) + note("my-tests (XCTest)", "N (XCTest)")
        self.assertEqual(self.run_script((both, 1), again(d, "passed"), again(e, "passed"))[0], 0)
        self.assert_not_repeated(first + note("my-tests (XCTest)", "N (XCTest)"))
        self.assert_not_repeated(first + note("N (XCTest)"))
        self.assert_not_repeated(first + note("my-tests (XCTest)", "my-tests (Swift Testing)"))
        self.assert_not_repeated(first)

    def test_started_test_without_an_end(self):
        """The totals agree with the finished tests, only the line of the start is left over."""
        self.assert_not_repeated(ONE_FAILED.replace("Test Suite 'All tests' failed",
                                                    "Test Case '-[M.CTests testD]' started.\nTest Suite 'All tests' failed"))

    def test_output_of_the_app_before_a_line(self):
        output = ONE_FAILED.replace("Test Case", "app: textTest Case")
        self.assertEqual(self.run_script((output, 1), again(B, "passed"))[0], 0)

    def test_failed_build(self):
        self.assert_not_repeated("/x/a.swift:1:1: error: cannot find 'x' in scope\nerror: fatalError\n")

    def test_crash_in_a_test(self):
        unfinished = ONE_FAILED.split("Test Suite 'All tests' failed")[0] + "Test Case '-[M.CTests testD]' started.\n"
        self.assert_not_repeated(unfinished + "error: Exited with unexpected signal code 11\n")
        self.assert_not_repeated(unfinished)

    def test_crash_after_the_tests(self):
        self.assert_not_repeated(ONE_FAILED + "error: Process 'xctest' exited with unexpected signal code 6\n")

    def test_failure_outside_a_test(self):
        self.assert_not_repeated(log({A: "passed"}, outside=1))
        self.assert_not_repeated(log({A: "passed", B: "failed"}, outside=1))

    def test_failure_of_swift_testing(self):
        self.assert_not_repeated(ONE_FAILED + "✘ Test run with 1 test in 0 suites failed after 0.001 seconds with 1 issue.\n")

    def test_error_without_failed_tests(self):
        self.assert_not_repeated(log({A: "passed"}))

    def test_second_try_gets_the_same_random_data(self):
        first = log({A: "failed", B: "failed"})
        _, _, report = self.run_script((first, 1), again(A, "passed"), again(B, "failed"))
        self.assertEqual(len(self.seeds), 3)
        self.assertEqual(len(set(self.seeds)), 1)
        self.assertIn(f"`ZNOTES_SEED={self.seeds[0]}`", report)

    def test_every_run_has_other_random_data(self):
        green = (log({A: "passed"}), 0)
        self.run_script(green)
        earlier = self.seeds
        self.run_script(green)
        self.assertNotEqual(self.seeds, earlier)
        _, _, report = self.run_script(green, (log({A: "failed"}), 1), selection=choice("M.ATests", repeat=True))
        self.assertNotEqual(self.seeds[0], self.seeds[1])
        self.assertIn(f"`ZNOTES_SEED={self.seeds[1]}`", report)

    def test_random_data_that_is_asked_for(self):
        self.run_script((ONE_FAILED, 1), again(B, "passed"), seed="7")
        self.assertEqual(self.seeds, ["7", "7"])
        self.run_script(*[(log({A: "passed"}), 0)] * 5, selection=choice("M.ATests", repeat=True), seed="7")
        self.assertEqual(self.seeds, ["7"] * 5)

    def test_filter_is_only_in_the_first_run(self):
        code, calls, _ = self.run_script((ONE_FAILED, 1), again(B, "passed"), selection=choice("M.ATests", "M.BTests"))
        self.assertEqual(code, 0)
        self.assertEqual(calls, [["test", "--filter", "F"], ["test", "--skip-build", "--filter", r"^M\.ATests/testB$"]])

    def test_other_classes_than_chosen(self):
        nothing = "warning: No matching test cases were run\n"
        for output, chosen, text in ((nothing, ["M.ATests"], "did not run: `M.ATests`"),
                                     (log({A: "passed"}), ["M.ATests", "M.BTests"], "did not run: `M.BTests`"),
                                     (log({A: "passed", C: "passed"}), ["M.ATests"], "not chosen: `M.BTests`")):
            for repeat in (False, True):
                with self.subTest(text, repeat=repeat):
                    code, calls, report = self.run_script((output, 0), selection=choice(*chosen, repeat=repeat))
                    self.assertEqual((code, len(calls)), (1, 1))
                    self.assertIn(text, report)
        code, _, report = self.run_script((log({A: "failed"}), 1), again(A, "passed"), selection=choice("M.ATests", "M.BTests"))
        self.assertEqual(code, 1)
        self.assertIn("did not run: `M.BTests`", report)

    def test_full_run_shows_a_class_that_the_choice_does_not_see(self):
        code, calls, report = self.run_script((log({A: "passed", C: "passed"}), 0), selection=choice("M.ATests", full=True))
        self.assertEqual((code, calls), (0, [["test"]]))
        self.assertIn("select_tests.py sees other classes", report)

    def test_full_run_marks_what_the_files_would_miss(self):
        first = log({A: "failed", C: "failed"})
        selection = dict(choice("M.ATests", "M.BTests", full=True), by_files=["M.ATests"])
        _, _, report = self.run_script((first, 1), again(A, "failed"), again(C, "passed"), selection=selection)
        missed = report.split("would not have run")[1]
        self.assertIn(C, missed)
        self.assertNotIn(A, missed)
        _, _, report = self.run_script((first, 1), again(A, "failed"), again(C, "passed"), selection=dict(selection, by_files=None))
        self.assertNotIn("would not have run", report)

    def test_changed_tests_run_many_times(self):
        green = (log({A: "passed"}), 0)
        code, calls, report = self.run_script(*[green] * 5, selection=choice("M.ATests", repeat=True))
        self.assertEqual(code, 0)
        self.assertEqual(calls, [["test", "--filter", "F"]] + [["test", "--filter", "F", "--skip-build"]] * 4)
        self.assertIn("5 times in a row", report)

    def test_changed_tests_get_no_second_try(self):
        green = (log({A: "passed", B: "passed"}), 0)
        code, calls, report = self.run_script(green, green, (log({A: "passed", B: "failed"}), 1),
                                              selection=choice("M.ATests", repeat=True))
        self.assertEqual((code, len(calls)), (1, 3))
        self.assertIn("Failed in pass 3", report)
        self.assertIn(B, report)
        self.assertNotIn(A, report)

    def test_passes_end_after_ten_minutes(self):
        for seconds, passes in ((100, 5), (250, 3), (900, 2)):
            clock = [0]

            def run(*_):
                clock[0] += seconds
                return 0, log({A: "passed"})
            with self.subTest(seconds), mock.patch.object(retry_tests, "run", side_effect=run) as runs, \
                    mock.patch.object(retry_tests.time, "monotonic", lambda: clock[0]), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(retry_tests.run_many_times(["swift"], choice("M.ATests", repeat=True), []), 0)
                self.assertEqual(runs.call_count, passes)

    def test_killed_by_a_signal(self):
        self.assert_not_repeated("", 137)


if __name__ == "__main__":
    unittest.main()
