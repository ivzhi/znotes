#!/usr/bin/env python3
"""Ends everything that a process has started, directly or not: scripts/stop_tree.py PID

The process itself and this script stay. Everything is stopped first (SIGSTOP), so that nothing starts a new process or loses
its parent while the list is made. Then SIGTERM, to let the scripts remove their temporary files, and SIGKILL to the rest.
"""
from __future__ import annotations

import os
import signal
import subprocess
import sys
import time

GRACE_SECONDS = 2


def children_of_all() -> dict[int, list[int]]:
    """Without zombies: they have ended, only their parent has not asked about it yet."""
    listing = subprocess.run(["ps", "-axo", "pid=,ppid=,stat="], capture_output=True, text=True, check=True).stdout
    children: dict[int, list[int]] = {}
    for pid, parent, state in (row.split() for row in listing.splitlines()):
        if not state.startswith("Z"):
            children.setdefault(int(parent), []).append(int(pid))
    return children


def descendants(root: int) -> list[int]:
    children = children_of_all()
    found = [pid for pid in children.get(root, []) if pid != os.getpid()]
    for pid in found:  # grows while it is read
        found += children.get(pid, [])
    return found


def send(pids: list[int], number: int) -> None:
    for pid in pids:
        try:
            os.kill(pid, number)
        except (ProcessLookupError, PermissionError):
            pass


def alive(pids: list[int]) -> list[int]:
    running = {pid for children in children_of_all().values() for pid in children}
    return [pid for pid in pids if pid in running]


def stop(root: int) -> None:
    stopped: list[int] = []
    while new := [pid for pid in descendants(root) if pid not in stopped]:
        send(new, signal.SIGSTOP)
        stopped += new
    if not stopped:
        return
    # SIGTERM waits until the process goes on: one that does not handle it does nothing more.
    send(stopped, signal.SIGTERM)
    send(stopped, signal.SIGCONT)
    end = time.monotonic() + GRACE_SECONDS
    while (rest := alive(stopped)) and time.monotonic() < end:
        time.sleep(0.05)
    # With what the rest has started since then.
    send(rest + [pid for parent in rest for pid in descendants(parent)], signal.SIGKILL)


if __name__ == "__main__":
    stop(int(sys.argv[1]))
