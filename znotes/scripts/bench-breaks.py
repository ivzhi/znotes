#!/usr/bin/env python3
"""Large files with LF, CRLF, CR and all three line breaks in turn: opening, typing, converting the whole file.

Usage: scripts/bench-typing.sh --breaks [size_mb]   (default 50; a part of make bench-typing)

The four files have the same lines. Every run starts the app anew for every kind; runs of the kinds alternate, so that a
busy moment does not hit one of them only. RUNS=n: number of runs (3). BASELINE=<another znotes.app>: opening and
typing in it alternate with this app.

open:     the file is read, decoded and shown (median of the runs), and how much longer than with LF
typing:   key → window redrawn in the middle of the file, p95 (median of the runs)
convert:  "convert whole file" to another kind (not in BASELINE): the longest time the window did not answer
"""
import json
import os
import platform
import random
import statistics
import subprocess
import sys
import tempfile

APP = "build/znotes.app"
KINDS = {"LF": ["\n"], "CRLF": ["\r\n"], "CR": ["\r"], "mixed": ["\n", "\r\n", "\r"]}
WORDS = "func let var return if else for while struct class import the of and to in is that with".split()
TIMEOUT = 120  # seconds for one launch


def write(path, breaks, size):
    r = random.Random(1)
    lines = ["    " * r.randint(0, 3) + " ".join(r.choice(WORDS) for _ in range(r.randint(3, 14))) + ' { x = 42; "str" } // note'
             for _ in range(9_999)]  # a multiple of the kinds
    block = "".join(line + breaks[i % len(breaks)] for i, line in enumerate(lines))
    length = sum(len(line) + 1 for line in lines)  # the same number of lines in every file
    with open(path, "w", newline="") as f:
        for _ in range(size // length + 1):
            f.write(block)


def launch(app, folder, file, convert):
    """Milliseconds: opening, p95 of typing, the longest pause of converting."""
    with tempfile.TemporaryDirectory(dir=folder) as run:
        def path(name):
            return os.path.join(run, name)

        def wait(ms):
            return {"op": "wait", "ms": ms}

        steps = [wait(300), {"op": "perf", "name": "open", "count": 1, "text": file, "path": path("open")}, wait(1000),
                 {"op": "bench", "count": 100, "at": 0.5, "intervalMs": 20, "path": path("type")}]
        if convert is not None:
            steps += [{"op": "measure-main-latency-start"}, {"op": "convertLineEndings", "index": convert}, wait(500),
                      {"op": "measure-main-latency-stop"}, {"op": "find-dump", "path": path("convert")}]
        with open(path("script"), "w") as f:
            json.dump(steps + [{"op": "quit"}], f)
        env = {**os.environ, "HOME": run, "ZNOTES_SUPPORT_DIR": path("support"), "ZNOTES_TEST_SCRIPT": path("script")}
        # The app runs in the background here: App Nap would slow it down several times.
        subprocess.run([app + "/Contents/MacOS/znotes", "-NSAppSleepDisabled", "YES"], env=env, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=TIMEOUT, check=True)

        def read(name):
            with open(path(name)) as f:
                return json.load(f)

        pause = read("convert")["mainLatencyLongestTurnMs"] if convert is not None else None
        return read("open")["samples"]["action"][0], read("type")["latencyP95Ms"], pause


def main():
    os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    size = int(sys.argv[1]) if len(sys.argv) > 1 else 50
    apps = {"": os.path.abspath(APP)}
    if os.environ.get("BASELINE"):
        apps["baseline "] = os.path.abspath(os.environ["BASELINE"])
    for app in apps.values():
        if not os.access(app + "/Contents/MacOS/znotes", os.X_OK):
            sys.exit(f"no app at {app}: make app")
    chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    before, results = os.getloadavg()[0], {}
    with tempfile.TemporaryDirectory(prefix="znotes-breaks-") as folder:
        for kind, breaks in KINDS.items():
            write(os.path.join(folder, kind + ".swift"), breaks, size * 1024 * 1024)
        for _ in range(int(os.environ.get("RUNS", "3"))):
            for kind in KINDS:
                for name, app in apps.items():
                    # To CRLF, and a CRLF file to LF.
                    convert = None if name else 0 if kind == "CRLF" else 1
                    row = launch(app, folder, os.path.join(folder, kind + ".swift"), convert)
                    results.setdefault((name, kind), []).append(row)
    print(f"line breaks, {size} MB ({chip}, macOS {platform.mac_ver()[0]}, "
          f"load average {before:.1f} before, {os.getloadavg()[0]:.1f} after)")
    for (name, kind), rows in results.items():
        opening, typing, pause = (None if None in column else statistics.median(column) for column in zip(*rows))
        lf = statistics.median(row[0] for row in results[name, "LF"])
        print(f"{name + kind + ':':<16} open {opening:5.0f} ms ({(opening / lf - 1) * 100:+3.0f} %)   typing p95 {typing:4.1f} ms"
              + (f"   convert: longest pause {pause:4.0f} ms" if pause is not None else ""))


if __name__ == "__main__":
    main()
