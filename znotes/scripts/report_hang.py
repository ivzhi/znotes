#!/usr/bin/env python3
"""What an app that does not quit is doing: scripts/report_hang.py PID SCENARIO [LOG]

For scripts/check-bundle-*.sh, before they kill the app. Writes to stderr the scenario, the state of the process and of what it
has started, the stacks of its threads and the end of its log. The output of CI is public: names of the user and of the
computer and paths of their folders are replaced. Every step has a limit of time, and a step that fails does not stop the others.
"""
from __future__ import annotations

import contextlib
import os
import pathlib
import pwd
import re
import socket
import subprocess
import sys
import tempfile

PROJECT = pathlib.Path(__file__).resolve().parent.parent
APP = PROJECT / "build/znotes.app/Contents/MacOS/znotes"
# The app has no names of its functions, the executable it was copied from has them. The folders of SwiftPM: the new and the old ones.
WITH_NAMES = ("out/Products/Release/znotes", "*-apple-macosx/release/znotes")
LOG_LINES = 40
LIMIT = 30  # seconds for one program


def output(*command: str, limit: float = LIMIT) -> str:
    """Of both streams. A program that is stuck in the kernel together with the app is left behind: even SIGKILL may not end it."""
    with tempfile.TemporaryFile() as file:
        try:
            program = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=file, stderr=file)
        except OSError as error:
            return f"{command[0]}: {error.strerror}\n"
        late = ""
        try:
            program.wait(limit)
        except subprocess.TimeoutExpired:
            program.kill()
            with contextlib.suppress(subprocess.TimeoutExpired):
                program.wait(1)
            late = f"{command[0]}: no end in {limit:g} s\n"
        file.seek(0)
        return file.read().decode(errors="replace") + late


def private() -> list[tuple[str, str]]:
    """What must not get into the log, and what is written instead."""
    user = pwd.getpwuid(os.getuid())
    folders = [(tempfile.gettempdir(), "<tmp>"), (str(PROJECT.parent), "<repository>"), (user.pw_dir, "~"),
               (os.environ.get("HOME", ""), "~")]
    folders = [(form, new) for path, new in folders if len(path) > 1 for form in (os.path.realpath(path), path.rstrip("/"))]
    names = [(user.pw_name, "<user>"), (user.pw_gecos, "<user>"), (socket.gethostname(), "<computer>")]
    names += [(output("scutil", "--get", key, limit=5).strip(), "<computer>") for key in ("ComputerName", "LocalHostName")]
    names += [(name.removesuffix(".local"), new) for name, new in names]
    # The longest first: one may be a part of another.
    return [pair for group in (folders, names) for pair in sorted(set(group), key=lambda pair: -len(pair[0])) if pair[0]]


def redact(text: str, pairs: list[tuple[str, str]]) -> str:
    for old, new in pairs:
        text = re.sub(rf"(?<!\w){re.escape(old)}(?!\w)", lambda _: new, text, flags=re.IGNORECASE)
    return re.sub(r"/Users/(?!USER/)[^/\s]+", "/Users/<user>", text)


def uuid(path: pathlib.Path) -> str:
    found = re.search(r"UUID: (\S+)", output("xcrun", "dwarfdump", "--uuid", str(path)))
    return found[1] if found else ""


def with_names(stacks: str) -> str:
    """Names of the functions of znotes instead of `???`, if the build of this very app is still there."""
    unknown = re.compile(r"\?\?\?  \(in znotes\)  load address (0x[0-9a-f]+) \+ 0x[0-9a-f]+  \[(0x[0-9a-f]+)\]")
    addresses = sorted({match[2] for match in unknown.finditer(stacks)})
    builds = [path for folder in (".build", ".build/ci-release") for name in WITH_NAMES for path in (PROJECT / folder).glob(name)]
    if not addresses or not builds or not (wanted := uuid(APP)):
        return stacks
    build = next((path for path in builds if uuid(path) == wanted), None)
    if not build:
        return stacks
    load = unknown.search(stacks)[1]
    names = output("xcrun", "atos", "-o", str(build), "-l", load, *addresses).splitlines()
    if len(names) != len(addresses):
        return stacks
    found = dict(zip(addresses, names))
    return unknown.sub(lambda match: f"{found[match[2]]}  [{match[2]}]", stacks)


def stacks(pid: int) -> str:
    with tempfile.TemporaryDirectory() as folder:
        file = pathlib.Path(folder, "stacks")
        said = output("sample", str(pid), "1", "-mayDie", "-file", str(file))
        if not file.exists():
            return said
        # The list of the libraries is long and tells nothing about the app.
        return with_names(file.read_text(errors="replace").split("\nBinary Images:")[0])


def family(pid: int) -> list[int]:
    """The process and what it has started, directly or not. Only the process itself if `ps` gives no list in time."""
    rows = re.findall(r"(?m)^ *(\d+) +(\d+) *$", output("ps", "-axo", "pid=,ppid="))
    found = [pid]
    for parent in found:  # grows while it is read
        found += [int(child) for child, its_parent in rows if int(its_parent) == parent and int(child) not in found]
    return found


def state(pid: int) -> str:
    pids = ",".join(map(str, family(pid)))
    # `ucomm`: the name without the path and the arguments. `U` in `stat`: waits in the kernel, `wchan` tells for what.
    return output("ps", "-o", "pid,ppid,stat,etime,time,%cpu,wchan,ucomm", "-p", pids)


def end_of_log(path: str) -> str:
    lines = pathlib.Path(path).read_text(errors="replace").splitlines()[-LOG_LINES:]
    return "\n".join(lines) or "(empty)"


def report(pid: int, scenario: str, log: str | None) -> None:
    pairs = private()
    parts = [("state", lambda: state(pid)), ("stacks", lambda: stacks(pid))]
    if log:
        parts.append(("end of its log", lambda: end_of_log(log)))
    print(redact(f"=== the app hangs, scenario: {scenario}", pairs), file=sys.stderr)
    for title, make in parts:
        try:
            text = make()
        except Exception as error:  # noqa: BLE001 # the other parts are still useful
            text = f"none: {type(error).__name__}: {error}"
        # At once: the next part may take long.
        print(f"--- {title}\n{redact(text.rstrip(), pairs)}", file=sys.stderr, flush=True)
    print("=== end of the report", file=sys.stderr, flush=True)


if __name__ == "__main__":
    report(int(sys.argv[1]), sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
