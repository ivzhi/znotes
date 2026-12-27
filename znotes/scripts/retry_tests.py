#!/usr/bin/env python3
"""Runs `swift test` and repeats every failed test once, alone: scripts/retry_tests.py REPORT swift test [options]

A run is repeated only if it is certain what failed: XCTest reached its end and every failure belongs to a test.
A failed build, a crash or a failure outside a test is an error at once. A repeated test has to pass: a skip is an error.
A test that does not end would take the whole time of the job: after ZNOTES_TEST_HANG_SECONDS without the start or the end
of a test, the stacks of the test processes are printed, the run is killed and nothing is repeated.
SwiftPM 6.3 runs a process for every test target and names the failed ones, so a process that fails after its tests passed
is an error too. No version prints the exit code: if a test failed in the same process, such an exit is not visible.
In SwiftPM 6.1 that is any failed test, because all targets run in one process.
The report (REPORT and the GitHub summary) names the repeated tests; it stays empty if nothing was repeated.
"""
from __future__ import annotations

import os
import re
import signal
import subprocess
import sys
import threading
import time

# Not anchored to the start of a line: the app under test writes to the same output.
STARTED = re.compile(r"Test Case '-\[(\S+) (\S+)\]' started\.")
FINISHED = re.compile(r"Test Case '-\[(\S+) (\S+)\]' (passed|failed|skipped) \(")
FAILURE = re.compile(r"error: -\[(\S+) (\S+)\] : ")
# One total from older versions of SwiftPM, one for every test target from newer ones.
TOTAL_STARTED = re.compile(r"Test Suite '(?:All|Selected) tests' started at ")
TOTAL_END = re.compile(r"Test Suite '(?:All|Selected) tests' (?:passed|failed) at ")
TOTAL = re.compile(r"Test Suite '(?:All|Selected) tests' (?:passed|failed) at .*\n"
                   r"\s*Executed (\d+) tests?, with (?:\d+ tests? skipped and )?(\d+) failures?")
CRASH = re.compile(r"unexpected signal code")
# The last lines of newer versions of SwiftPM: "  - AppTests (XCTest)" for every process with a non-zero exit code.
FAILED_TARGETS = re.compile(r"Some test targets reported failures:\n((?:[ \t]+- .+(?:\n|$))+)")
SWIFT_TESTING_FAILED = re.compile(r"Test run with \d+ tests?\b.* failed after")
# The longest test takes a bit over two minutes on Intel.
HANG_SECONDS = 600
# The processes whose stacks tell where a test waits: XCTest and the app of the E2E tests.
SAMPLED = ("xctest", "znotes")


class Progress:
    """Which test XCTest is in, and since when nothing has started or ended."""

    def __init__(self) -> None:
        self.since: float | None = None  # None: no tests are running, a build may take any time
        self.where = ""

    def read(self, line: str) -> None:
        if started := STARTED.search(line):
            self.where, self.since = f"in {started[1]}/{started[2]}", time.monotonic()
        elif finished := FINISHED.search(line):
            self.where, self.since = f"after {finished[1]}/{finished[2]}", time.monotonic()
        elif TOTAL_END.search(line):
            self.since = None


def descendants(parent: int) -> list[tuple[int, str]]:
    """Every process started by `parent`, directly or not, with the name of its program."""
    listing = subprocess.run(["ps", "-axo", "pid=,ppid=,comm="], capture_output=True, text=True, errors="replace").stdout
    children: dict[int, list[tuple[int, str]]] = {}
    for row in listing.splitlines():
        pid, ppid, program = row.split(None, 2)
        children.setdefault(int(ppid), []).append((int(pid), os.path.basename(program)))
    found = list(children.get(parent, []))
    for pid, _ in found:  # grows while it is read
        found += children.get(pid, [])
    return found


def stop_hung(process: subprocess.Popen) -> None:
    """Prints where the test processes wait and kills everything the command has started."""
    found = descendants(process.pid)
    for pid, program in found:
        if program in SAMPLED:
            print(f"=== stacks of {program} ({pid})", flush=True)
            try:
                # Through a pipe: writing to our output itself, sample would overwrite what is already in a file.
                stacks = subprocess.run(["/usr/bin/sample", str(pid), "5", "-mayDie", "-file", "/dev/stdout"],
                                        stdout=subprocess.PIPE, timeout=60).stdout
                sys.stdout.buffer.write(stacks)
                sys.stdout.buffer.flush()
            except (OSError, subprocess.TimeoutExpired) as error:
                print(f"retry_tests: no stacks: {error}", flush=True)
    for pid in [process.pid] + [pid for pid, _ in found]:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def run(command: list[str]) -> tuple[int, str]:
    """Shows the output while the command works and returns it with the exit code."""
    # Without it XCTest holds its lines back, and the last one in the log is not the test that hangs.
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               env=dict(os.environ, NSUnbufferedIO="YES"))
    lines: list[bytes] = []
    progress = Progress()

    def read() -> None:
        for line in process.stdout:
            lines.append(line)
            sys.stdout.buffer.write(line)
            sys.stdout.buffer.flush()
            progress.read(line.decode(errors="replace"))

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    limit = float(os.environ.get("ZNOTES_TEST_HANG_SECONDS", HANG_SECONDS))
    while True:
        try:
            code = process.wait(timeout=min(1, limit))
            break
        except subprocess.TimeoutExpired:
            since = progress.since
            if since is not None and time.monotonic() - since > limit:
                hung = f"the tests hang {progress.where}: no test has started or ended for {limit:g} seconds"
                print(f"retry_tests: {hung}", file=sys.stderr, flush=True)
                stop_hung(process)
                process.wait()
                reader.join(timeout=10)
                raise Hung(hung)
    # A process left by a test can keep the pipe open: do not wait for it forever.
    reader.join(timeout=10)
    return code, b"".join(list(lines)).decode(errors="replace")


class Hung(Exception):
    pass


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


def write_report(report_path: str, report: str) -> None:
    for path in (report_path, os.environ.get("GITHUB_STEP_SUMMARY")):
        if path:
            with open(path, "a") as file:
                file.write(report)


def repeated(passed: list[str], broken: list[str]) -> str:
    """The part of the report about the second tries."""
    report = ""
    if broken:
        report += "### Tests that failed twice\n\n" + "".join(f"- `{test}`\n" for test in broken) + "\n"
    if passed:
        report += ("### Tests that passed only on the second try\n\nEach one needs an issue.\n\n"
                   + "".join(f"- `{test}`\n" for test in passed) + "\n")
    return report


def main(report_path: str, command: list[str]) -> int:
    passed: list[str] = []
    broken: list[str] = []
    try:
        code = run_and_repeat(command, passed, broken)
    except Hung as hung:
        write_report(report_path, repeated(passed, broken) + f"### Tests hung\n\n{hung}. The stacks are in the log of the job.\n")
        return 1
    write_report(report_path, repeated(passed, broken))
    return code


def run_and_repeat(command: list[str], passed: list[str], broken: list[str]) -> int:
    """The exit code; `passed` and `broken` get the repeated tests as they end."""
    code, output = run(command)
    if code == 0:
        return 0
    tests = results(output)
    failed = [test for test, result in (tests or {}).items() if result == "failed"]
    if not failed or not failed_targets_match(output, failed):
        print("retry_tests: not a plain test failure (build, crash, exit code or a failure outside a test), nothing is repeated",
              file=sys.stderr)
        return code if code > 0 else 1

    for test in failed:
        print(f"=== second try: {test}", flush=True)
        code, output = run([*command, "--skip-build", "--filter", f"^{re.escape(test)}$"])
        (passed if code == 0 and results(output) == {test: "passed"} else broken).append(test)

    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2:]))
