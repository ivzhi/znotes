#!/usr/bin/env python3
"""Runs `swift test` and repeats every failed test once, alone:
scripts/retry_tests.py [--selection FILE] REPORT swift test [options]

A run is repeated only if it is certain what failed: XCTest reached its end and every failure belongs to a test.
A failed build, a crash or a failure outside a test is an error at once. A repeated test has to pass: a skip is an error.
A test that does not end would take the whole time of the job: after ZNOTES_TEST_HANG_SECONDS without the start or the end
of a test, the stacks of the test processes are printed, the run is killed and nothing is repeated.
SwiftPM 6.3 runs a process for every test target and names the failed ones, so a process that fails after its tests passed
is an error too. No version prints the exit code: if a test failed in the same process, such an exit is not visible.
In SwiftPM 6.1 that is any failed test, because all targets run in one process.
The report (REPORT and the GitHub summary) names the repeated tests; it stays empty if nothing was repeated.

FILE is the choice of select_tests.py. Its filter is not a part of the command: several --filter add up, and the second try
of one test would run the whole set. If other classes ran than the chosen ones, that is an error: with a filter that fits
nothing `swift test` ends with 0. In a full run the report marks the failed tests that the choice by files would have missed.
Chosen classes of a change that has only tests run up to PASSES times, and there is no second try: any failure is an error.

Tests with random data take it from ZNOTES_SEED. A run and its second tries get one value, every pass of PASSES gets its
own, so the data differ from run to run. A ZNOTES_SEED that is already set is used everywhere.
"""
from __future__ import annotations

import json
import os
import random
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
PASSES, MIN_PASSES = 5, 2
PASSES_SECONDS = 600  # no new pass after this time, except the MIN_PASSES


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


def new_seed() -> str:
    """The random data of a run of the tests."""
    seed = os.environ.get("ZNOTES_SEED") or str(random.randrange(1 << 40))
    print(f"retry_tests: ZNOTES_SEED={seed}", flush=True)
    return seed


def run(command: list[str], seed: str) -> tuple[int, str]:
    """Shows the output while the command works and returns it with the exit code."""
    # Without it XCTest holds its lines back, and the last one in the log is not the test that hangs.
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               env=dict(os.environ, NSUnbufferedIO="YES", ZNOTES_SEED=seed))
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


def wrong_classes(output: str, chosen: list[str]) -> str:
    """What differs between the classes that ran and the chosen ones, or an empty string."""
    ran = {suite for suite, _ in STARTED.findall(output)} | {found[0] for found in FINISHED.findall(output)}
    parts = [f"{title}: " + ", ".join(f"`{name}`" for name in sorted(names))
             for title, names in (("chosen but did not run", set(chosen) - ran), ("ran but not chosen", ran - set(chosen))) if names]
    return "; ".join(parts)


def missed_by_files(failed: list[str], selection: dict) -> str:
    """The part of the report of a full run about the holes of the map."""
    by_files = selection.get("by_files")
    missed = [] if by_files is None else [test for test in failed if test.split("/")[0] not in by_files]
    if not missed:
        return ""
    return ("### Failed tests that the choice by files would not have run\n\n"
            "Either the test is unstable, or `scripts/test-map.ini` misses a link.\n\n"
            + "".join(f"- `{test}`\n" for test in missed) + "\n")


def main(report_path: str, command: list[str], selection: dict | None = None) -> int:
    selection = selection or {}
    passed: list[str] = []
    broken: list[str] = []
    notes: list[str] = []
    try:
        if selection.get("repeat"):
            code = run_many_times(command, selection, notes)
        else:
            code = run_and_repeat(command, passed, broken, selection, notes)
    except Hung as hung:
        notes.append(f"### Tests hung\n\n{hung}. The stacks are in the log of the job.\n")
        code = 1
    write_report(report_path, repeated(passed, broken) + missed_by_files(broken + passed, selection) + "".join(notes))
    return code


def filtered(command: list[str], selection: dict) -> list[str]:
    return [*command, "--filter", selection["filter"]] if selection.get("filter") else command


def check_classes(output: str, selection: dict, notes: list[str]) -> bool:
    """False if a part of the tests did not run, or others did."""
    if not selection:
        return True
    wrong = wrong_classes(output, selection["classes"])
    if not wrong:
        return True
    print(f"retry_tests: not the chosen classes: {wrong}", file=sys.stderr)
    # A full run has run everything: it only shows that select_tests.py does not see a class.
    full = not selection.get("filter")
    notes.append(f"### {'select_tests.py sees other classes' if full else 'Not the chosen tests'}\n\n{wrong}\n\n")
    return full


def run_many_times(command: list[str], selection: dict, notes: list[str]) -> int:
    started = time.monotonic()
    command = filtered(command, selection)
    for number in range(1, PASSES + 1):
        if number > MIN_PASSES and time.monotonic() - started > PASSES_SECONDS:
            break
        print(f"=== pass {number} of up to {PASSES}", flush=True)
        seed = new_seed()
        code, output = run(command if number == 1 else [*command, "--skip-build"], seed)
        if code != 0:
            failed = [test for test, result in (results(output) or {}).items() if result == "failed"]
            notes.append(f"### Failed in pass {number}\n\nChanged tests get no second try. Random data: `ZNOTES_SEED={seed}`.\n\n"
                         + "".join(f"- `{test}`\n" for test in failed) + "\n")
            return code if code > 0 else 1
        if not check_classes(output, selection, notes):
            return 1
        done = number
    notes.append(f"### Changed tests passed {done} times in a row\n\n")
    return 0


def run_and_repeat(command: list[str], passed: list[str], broken: list[str], selection: dict, notes: list[str]) -> int:
    """The exit code; `passed` and `broken` get the repeated tests as they end."""
    seed = new_seed()
    code, output = run(filtered(command, selection), seed)
    if code == 0:
        return 0 if check_classes(output, selection, notes) else 1
    tests = results(output)
    failed = [test for test, result in (tests or {}).items() if result == "failed"]
    if not failed or not failed_targets_match(output, failed):
        print("retry_tests: not a plain test failure (build, crash, exit code or a failure outside a test), nothing is repeated",
              file=sys.stderr)
        return code if code > 0 else 1
    complete = check_classes(output, selection, notes)
    notes.append(f"Random data, the same in both tries: `ZNOTES_SEED={seed}`.\n\n")

    for test in failed:
        print(f"=== second try: {test}", flush=True)
        code, output = run([*command, "--skip-build", "--filter", f"^{re.escape(test)}$"], seed)
        (passed if code == 0 and results(output) == {test: "passed"} else broken).append(test)

    return 0 if complete and not broken else 1


if __name__ == "__main__":
    arguments = sys.argv[1:]
    chosen = None
    if arguments[:1] == ["--selection"]:
        with open(arguments[1]) as file:
            chosen = json.load(file)
        arguments = arguments[2:]
    sys.exit(main(arguments[0], arguments[1:], chosen))
