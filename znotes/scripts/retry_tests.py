#!/usr/bin/env python3
"""Runs `swift test` and repeats every failed test once, alone: scripts/retry_tests.py REPORT swift test [options]

A run is repeated only if it is certain what failed: XCTest reached its end and every failure belongs to a test.
A failed build, a crash or a failure outside a test is an error at once. A repeated test has to pass: a skip is an error.
SwiftPM 6.3 runs a process for every test target and names the failed ones, so a process that fails after its tests passed
is an error too. No version prints the exit code: if a test failed in the same process, such an exit is not visible.
In SwiftPM 6.1 that is any failed test, because all targets run in one process.
The report (REPORT and the GitHub summary) names the repeated tests; it stays empty if nothing was repeated.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import threading

# Not anchored to the start of a line: the app under test writes to the same output.
STARTED = re.compile(r"Test Case '-\[(\S+) (\S+)\]' started\.")
FINISHED = re.compile(r"Test Case '-\[(\S+) (\S+)\]' (passed|failed|skipped) \(")
FAILURE = re.compile(r"error: -\[(\S+) (\S+)\] : ")
# One total from older versions of SwiftPM, one for every test target from newer ones.
TOTAL_STARTED = re.compile(r"Test Suite '(?:All|Selected) tests' started at ")
TOTAL = re.compile(r"Test Suite '(?:All|Selected) tests' (?:passed|failed) at .*\n"
                   r"\s*Executed (\d+) tests?, with (?:\d+ tests? skipped and )?(\d+) failures?")
CRASH = re.compile(r"unexpected signal code")
# The last lines of newer versions of SwiftPM: "  - AppTests (XCTest)" for every process with a non-zero exit code.
FAILED_TARGETS = re.compile(r"Some test targets reported failures:\n((?:[ \t]+- .+(?:\n|$))+)")
SWIFT_TESTING_FAILED = re.compile(r"Test run with \d+ tests?\b.* failed after")


def run(command: list[str]) -> tuple[int, str]:
    """Shows the output while the command works and returns it with the exit code."""
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    lines: list[bytes] = []

    def read() -> None:
        for line in process.stdout:
            lines.append(line)
            sys.stdout.buffer.write(line)
            sys.stdout.buffer.flush()

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    code = process.wait()
    # A process left by a test can keep the pipe open: do not wait for it forever.
    reader.join(timeout=10)
    return code, b"".join(list(lines)).decode(errors="replace")


def results(output: str) -> dict[str, str] | None:
    """Module.Class/test -> passed, failed or skipped. None if it is not certain what happened."""
    finished = {f"{suite}/{test}": result for suite, test, result in FINISHED.findall(output)}
    started = {f"{suite}/{test}" for suite, test in STARTED.findall(output)}
    failures = [f"{suite}/{test}" for suite, test in FAILURE.findall(output)]
    failed = {test for test, result in finished.items() if result == "failed"}
    totals = TOTAL.findall(output)
    if CRASH.search(output) or SWIFT_TESTING_FAILED.search(output) or not totals \
            or len(totals) != len(TOTAL_STARTED.findall(output)):
        return None
    executed = sum(int(tests) for tests, _ in totals)
    failure_count = sum(int(failures) for _, failures in totals)
    # The numbers differ if a failure is outside a test (class setUp or tearDown) or a line of the output is damaged.
    if started != set(finished) or executed != len(finished) or failure_count != len(failures) or failed != set(failures):
        return None
    return finished


def failed_targets_match(output: str, failed: list[str]) -> bool:
    """False if a test process failed for another reason than its failed tests, or if that is not certain."""
    notes = FAILED_TARGETS.findall(output)
    if not notes:
        # One process: its failed tests explain the exit code. Several without the list: any of them could have failed.
        return len(TOTAL.findall(output)) == 1
    targets = {line.strip().removeprefix("- ") for line in notes[-1].splitlines()}
    # The module of the target "my-tests" is my_tests.
    return {re.sub(r"\W", "_", target.removesuffix(" (XCTest)")) for target in targets} \
        == {test.split(".")[0] for test in failed}


def main(report_path: str, command: list[str]) -> int:
    code, output = run(command)
    if code == 0:
        return 0
    tests = results(output)
    failed = [test for test, result in (tests or {}).items() if result == "failed"]
    if not failed or not failed_targets_match(output, failed):
        print("retry_tests: not a plain test failure (build, crash, exit code or a failure outside a test), nothing is repeated",
              file=sys.stderr)
        return code if code > 0 else 1

    passed, broken = [], []
    for test in failed:
        print(f"=== second try: {test}", flush=True)
        code, output = run([*command, "--skip-build", "--filter", f"^{re.escape(test)}$"])
        (passed if code == 0 and results(output) == {test: "passed"} else broken).append(test)

    report = ""
    if broken:
        report += "### Tests that failed twice\n\n" + "".join(f"- `{test}`\n" for test in broken) + "\n"
    if passed:
        report += ("### Tests that passed only on the second try\n\nEach one needs an issue.\n\n"
                   + "".join(f"- `{test}`\n" for test in passed) + "\n")
    for path in (report_path, os.environ.get("GITHUB_STEP_SUMMARY")):
        if path:
            with open(path, "a") as file:
                file.write(report)
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2:]))
