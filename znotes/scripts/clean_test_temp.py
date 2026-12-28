#!/usr/bin/env python3
"""Removes what old test runs left in the temporary folders: scripts/clean_test_temp.py

Tests remove their folders themselves, but a run that is killed or crashes cannot. Only names that the tests make are
removed, and only after a day without changes, so a run that goes on at the same time keeps its folders. In the folder
that the tests of the folder tree share, an hour is enough: a folder there lives for one test.
"""
from __future__ import annotations

import os
import pathlib
import re
import shutil
import subprocess
import time

# A prefix of the tests and the start or the whole of a UUID, as Swift writes it.
NAME = re.compile(r"(?:!?znotes|!?zn|fixture-cache)-(?:[a-z0-9]+-)*[0-9A-F]{8}(?:(?:-[0-9A-F]{4}){3}-[0-9A-F]{12})?"
                  r"(?:-new)?(?:\.(?:dylib|json))?")
AGE = 24 * 60 * 60
# The folder of `treeTestFolder`. The tree shows a hundred folders on a page, so what killed runs left goes sooner.
SHARED = "!!znotes-tests"
SHARED_AGE = 60 * 60


def clean(folder: pathlib.Path, now: float, age: int = AGE) -> int:
    """Removes the old entries of the tests in `folder` and returns their number."""
    removed = 0
    for entry in os.scandir(folder):
        if not NAME.fullmatch(entry.name):
            continue
        try:
            if now - entry.stat(follow_symlinks=False).st_mtime < age:
                continue
            if entry.is_dir(follow_symlinks=False):
                shutil.rmtree(entry.path)
            else:
                os.remove(entry.path)
            removed += 1
        except OSError:
            # Another run removed it, or it belongs to another user of the Mac (/private/tmp is shared).
            pass
    return removed


def clean_temporary(user: pathlib.Path, now: float) -> int:
    """Cleans the temporary folder of the user and the folder that the tests of the tree share in it."""
    shared = user / SHARED
    return clean(user, now) + (clean(shared, now, SHARED_AGE) if shared.is_dir() else 0)


def main() -> None:
    # Where Foundation puts temporary files, whatever TMPDIR says; some tests need a path through /tmp.
    user = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True, check=True).stdout.strip()
    removed = clean_temporary(pathlib.Path(user), time.time()) + clean(pathlib.Path("/private/tmp"), time.time())
    if removed:
        print(f"clean_test_temp: removed {removed} old entries of tests")


if __name__ == "__main__":
    main()
