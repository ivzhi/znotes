#!/usr/bin/env python3
"""One run of the tests at a time on a Mac: scripts/run_queue.py --owner PID NAME

make check, make ci and make test of all working copies wait here for each other: some tests measure delays and memory and
fail next to another run. Returns when it is the turn of the caller. The queue is then taken until the process PID, an
ancestor of this one, ends in any way: a background process holds the lock and watches it.
A run inside a run that has the queue does not wait. Nobody waits in CI or with ZNOTES_NO_QUEUE=1.

The lock is flock(2): the system removes it together with its process, so a file that is left behind blocks nobody.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import select
import subprocess
import sys
import threading
import time

REPORT_SECONDS = 60


def lock_path() -> str:
    """The same for every working copy of the user, whatever TMPDIR says. ZNOTES_QUEUE_FILE is for the tests."""
    if path := os.environ.get("ZNOTES_QUEUE_FILE"):
        return path
    folder = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True, check=True).stdout.strip()
    return os.path.join(folder, "znotes-run-queue.lock")


def ancestors() -> set[int]:
    listing = subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True, check=True).stdout
    parents = {int(pid): int(parent) for pid, parent in (line.split() for line in listing.splitlines())}
    found: set[int] = set()
    pid = os.getppid()
    while pid > 1 and pid not in found:
        found.add(pid)
        pid = parents.get(pid, 0)
    return found


class Exit:
    """Tells when a process ends. Unlike a check of the number, it cannot take a new process for the old one."""

    def __init__(self, pid: int) -> None:
        self.queue = select.kqueue()
        self.gone = False
        event = select.kevent(pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT, select.KQ_NOTE_EXIT)
        self.check([event], 0)

    def check(self, changes: list | None = None, timeout: float | None = 0) -> bool:
        try:
            # An event is the end of the process, or the error "no such process".
            self.gone = self.gone or bool(self.queue.control(changes, 1, timeout))
        except ProcessLookupError:
            self.gone = True
        return self.gone


class Lock:
    def __init__(self, path: str) -> None:
        self.path = path
        self.fd = -1

    def take(self, wait: bool) -> bool:
        while True:
            self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
            try:
                fcntl.flock(self.fd, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
            except BlockingIOError:
                os.close(self.fd)
                return False
            # macOS cleans the temporary folder: a lock on a removed file is worth nothing.
            try:
                if os.path.samestat(os.fstat(self.fd), os.stat(self.path)):
                    return True
            except FileNotFoundError:
                pass
            os.close(self.fd)

    def write(self, owner: dict | None) -> None:
        os.ftruncate(self.fd, 0)
        if owner:
            os.pwrite(self.fd, json.dumps(owner).encode(), 0)

    def owner(self) -> dict:
        """Who has the queue; empty if it is changing hands."""
        try:
            with open(self.path) as file:
                return json.load(file)
        except (OSError, ValueError):
            return {}


def duration(seconds: float) -> str:
    minutes, seconds = divmod(max(0, int(seconds)), 60)
    return f"{minutes} min {seconds} s" if minutes else f"{seconds} s"


def say(text: str) -> None:
    print(f"run_queue: {text}", flush=True)


def wait(lock: Lock, owner_exit: Exit) -> bool:
    """False if the caller has ended meanwhile."""
    started = time.monotonic()
    taken = threading.Event()

    def take() -> None:
        lock.take(wait=True)  # the system wakes those who wait in the order they came
        taken.set()

    threading.Thread(target=take, daemon=True).start()
    every = float(os.environ.get("ZNOTES_QUEUE_REPORT_SECONDS", REPORT_SECONDS))
    report = 0.0
    while not taken.wait(0.5):
        if owner_exit.check():
            return False
        if time.monotonic() >= report:
            other = lock.owner()
            if not other:
                continue
            say(f"waiting for {other['name']} of another run, process {other['pid']}, "
                f"it started {duration(time.time() - other['started'])} ago; "
                f"waited {duration(time.monotonic() - started)}. Without the queue: ZNOTES_NO_QUEUE=1")
            report = time.monotonic() + every
    say(f"the queue is free, waited {duration(time.monotonic() - started)}")
    return True


def hold(lock: Lock, owner: int) -> None:
    """Leaves a process that keeps the lock until the owner ends."""
    if os.fork():
        return
    try:
        # Ctrl+C is for the run: the queue is free when the run has really ended. Nobody waits for the end of our output.
        os.setsid()
        null = os.open(os.devnull, os.O_RDWR)
        for stream in range(3):
            os.dup2(null, stream)
        for fd in range(3, 256):
            if fd != lock.fd:
                try:
                    os.close(fd)
                except OSError:
                    pass
        Exit(owner).check(timeout=None)
        lock.write(None)
    finally:
        os._exit(0)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--owner", type=int, required=True)
    parser.add_argument("name")
    options = parser.parse_args()
    if os.environ.get("CI") or os.environ.get("ZNOTES_NO_QUEUE", "0") not in ("", "0"):
        return 0
    owner_exit = Exit(options.owner)
    above = ancestors()
    if options.owner not in above:
        parser.error("the owner has to be a process that started this one")
    lock = Lock(lock_path())
    if not lock.take(wait=False):
        if lock.owner().get("pid") in above:
            return 0
        if not wait(lock, owner_exit):
            return 1
    lock.write({"pid": options.owner, "name": options.name, "started": time.time()})
    hold(lock, options.owner)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        # Not sys.exit: the thread that waits for the lock would not let Python end.
        os._exit(130)
