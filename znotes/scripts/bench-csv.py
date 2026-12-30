#!/usr/bin/env python3
"""The CSV plugin in a file of 50 MB (500 000 records of 10 fields), in the release app.

Usage: scripts/bench-csv.py [megabytes]   (after `make app` and `make csv`; RUNS=n, 3 by default)

check      from the command "Check CSV" to the window with the result
main       the longest turn of the main thread while the whole file is read and checked, without the window: macOS animates
           every sheet on the main thread for about 0.3 s, whatever the file
piece      the longest time the plugin holds the main thread to hand over one piece of the text or to take the result
own        what a key costs in the plugin itself, on the main thread
typing     from a key to the drawing in the middle of the file, with the plugin and without it: in .csv and in .txt.
           The runs with and without the plugin alternate: other work of the machine slows down both. It moves p95 by
           more than the plugin does: compare the medians, or the fastest runs.
"""
import json
import os
import statistics
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "build/znotes.app/Contents/MacOS/znotes")
PLUGIN = os.path.join(ROOT, "plugins/csv/dist/dev.znotes.csv")
STATE = "dev.znotes.csv/test-state"


def write_csv(path, megabytes):
    with open(path, "w", encoding="utf-8") as f:
        f.write("id,name,city,amount,date,code,phone,comment,status,total\n")
        size, i = 57, 0
        while size < megabytes * 1024 * 1024:
            i += 1
            row = f'{i},"Smith, John",Springfield,{i % 9973}.50,2026-12-{i % 28 + 1:02},A{i % 1000:03},+1555{i % 10**7:07},no comments,sent,{i * 7 % 100003}\n'
            f.write(row)
            size += len(row)
    return i + 1


def launch(folder, steps):
    script = os.path.join(folder, "script.json")
    with open(script, "w") as f:
        json.dump(steps + [{"op": "quit"}], f)
    support = tempfile.mkdtemp(dir=folder)
    env = dict(os.environ, ZNOTES_SUPPORT_DIR=support, ZNOTES_LANG="en", ZNOTES_TEST_SCRIPT=script)
    # In the background App Nap would slow the app down.
    done = subprocess.run([APP, "-NSAppSleepDisabled", "YES"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, timeout=180)
    if done.returncode:
        sys.exit(f"bench-csv: the app has failed: {done.stderr[-800:]}")


def read(folder, name):
    with open(os.path.join(folder, name)) as f:
        return json.load(f)


def show(name, values, unit="ms"):
    print(f"{name:36}{statistics.median(values):8.2f} {unit}   fastest {min(values):.2f}   ({' '.join(f'{v:.1f}' for v in values)})")


def main():
    megabytes, runs = int(sys.argv[1]) if len(sys.argv) > 1 else 50, int(os.environ.get("RUNS", 3))
    for need, command in [(APP, "make app"), (PLUGIN, "make csv")]:
        if not os.path.exists(need):
            sys.exit(f"bench-csv: {command} first")
    with tempfile.TemporaryDirectory() as folder:
        at = lambda name: os.path.join(folder, name)
        records = write_csv(at("a.csv"), megabytes)
        os.link(at("a.csv"), at("a.txt"))
        install = {"op": "installPlugin", "path": PLUGIN}
        until = lambda want, name: {"op": "pluginUntil", "name": STATE, "path": at(name), "pattern": want, "timeout": 60}
        check, turn, piece, own = [], [], [], []
        typing = {(kind, plugin): [] for kind in ("csv", "txt") for plugin in (False, True)}
        for _ in range(runs):
            launch(folder, [
                install, {"op": "open", "path": at("a.csv")}, until('"busy":false,"issues":0,"delimiter":"comma"', "first"), {"op": "wait", "ms": 500},
                {"op": "measure-main-latency-start"}, {"op": "pluginCommand", "name": "dev.znotes.csv/header"},
                until('"busy":false,"issues":0', "header"), {"op": "measure-main-latency-stop"}, {"op": "dump", "path": at("dump")},
                {"op": "mark", "path": at("t0")}, {"op": "pluginCommand", "name": "dev.znotes.csv/check"},
                until('"window":["No Issues', "done"), {"op": "mark", "path": at("t1")},
                {"op": "pluginCommand", "name": "dev.znotes.csv/test-done"}, {"op": "wait", "ms": 300}])
            check.append((float(read(folder, "t1")) - float(read(folder, "t0"))) * 1000)
            turn.append(read(folder, "dump")["mainLatencyLongestTurnMs"])
            piece.append(read(folder, "done")["longest"])
            for (kind, plugin), values in typing.items():
                # The pause: the check after opening is over. While keys come it does not start.
                launch(folder, [install] * plugin + [
                    {"op": "open", "path": at("a." + kind)}, {"op": "wait", "ms": 1500},
                    {"op": "bench", "count": 100, "at": 0.5, "intervalMs": 30, "path": at("typing")}]
                    + [until("", "after")] * (plugin and kind == "csv"))
                if plugin and kind == "csv":
                    # The events of the opening are in it too: they are few.
                    own.append(read(folder, "after")["typing"] / 100)
                result = read(folder, "typing")
                values.append((result["latencyMedianMs"], result["latencyP95Ms"]))
        print(f"{megabytes} MB, {records} records, median of {runs} runs")
        show("check", check)
        show("main", turn)
        show("piece", piece)
        show("own", own)
        for (kind, plugin), values in typing.items():
            for i, name in enumerate(["median", "p95"]):
                show(f"typing {name} .{kind} {'with' if plugin else 'without'} plugin", [v[i] for v in values])


if __name__ == "__main__":
    main()
