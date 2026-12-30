#!/usr/bin/env python3
"""The CSV plugin in a file of 50 MB (500 000 records of 10 fields), in the release app.

Usage: scripts/bench-csv.py [megabytes]   (after `make app` and `make csv`; RUNS=n, 3 by default)
       scripts/bench-csv.py table [name]  the table: the same file, 12 million short records, 1000 and 5000 columns

The table:
open       from the command to a table that has all its records and columns
header     "First row is a header" is turned off and on: all the columns get other titles; the slower of the two
hstall     the longest delay of a timer meanwhile
end, back  to the last record by ⌘↓, and back to the text
main       the longest turn of the main thread from the command to the text, without drawing
stall      the longest delay of a timer meanwhile, with drawing: other work of the machine is in it, too

check      from the command "Check CSV" to the window with the result
main       the longest turn of the main thread while the whole file is read and checked, without the window: macOS animates
           every sheet on the main thread for about 0.3 s, whatever the file
piece      the longest time the plugin holds the main thread to hand over one piece of the text or to take the result
own        what a key costs in the plugin itself, on the main thread
paint      the longest time to color the columns of the visible part
typing     from a key to the drawing in the middle of the file, with the plugin and without it: in .csv and in .txt; in .csv
           also with the plugin that does not color the columns.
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


def tables(runs, only=""):
    def rows(line, count):
        return lambda path: open(path, "w").write(line * count) and count

    files = [
        ("50 MB, 10 columns", lambda path: write_csv(path, 50), 10, "comma"),
        ("12 000 000 short records", rows("a,b\n", 12_000_000), 2, "comma"),
        ("1000 columns, 10 000 records", rows(",".join("v%d" % (i % 10) for i in range(1000)) + "\n", 10_000), 1000, "comma"),
        ("5000 columns, 1000 records", rows(",".join("v%d" % (i % 10) for i in range(5000)) + "\n", 1000), 5000, "comma"),
    ]
    for title, write, columns, delimiter in files:
        if only not in title:
            continue
        with tempfile.TemporaryDirectory() as folder:
            at = lambda name: os.path.join(folder, name)
            records = write(at("a.csv")) - 1  # without the header
            until = lambda want, name: {"op": "pluginUntil", "name": STATE, "path": at(name), "pattern": want, "timeout": 60}
            command = lambda name: {"op": "pluginCommand", "name": "dev.znotes.csv/" + name}
            mark = lambda name: {"op": "mark", "path": at(name)}
            numbers = {"open": [], "header": [], "hstall": [], "end": [], "back": [], "main": [], "stall": []}
            for _ in range(runs):
                ready = lambda more, name: until(f'"ready":true,"part":false,"rows":{records + more},"columns":{columns},', name)
                launch(folder, [
                    {"op": "installPlugin", "path": PLUGIN}, {"op": "open", "path": at("a.csv")}, until(f'"busy":false', "first"), until(f'"delimiter":"{delimiter}"', "first"),
                    {"op": "wait", "ms": 500}, {"op": "measure-main-latency-start"}, mark("t0"), command("table"),
                    until(f'"rows":{records},"columns":{columns},', "opened"), mark("t1"), {"op": "press", "name": "cmd+down"},
                    until(f'"block":[{records - 1},', "end"), mark("t2"), {"op": "press", "name": "cmd+up"}, until('"block":[0,', "start"), mark("t3"),
                    command("table"), until('"table":null', "text"), mark("t4"), {"op": "measure-main-latency-stop"}, {"op": "dump", "path": at("dump")},
                    command("table"), ready(0, "h"), {"op": "wait", "ms": 300}, {"op": "measure-main-latency-start"},
                    mark("h0"), command("header"), ready(1, "h"), mark("h1"), command("header"), ready(0, "h"), mark("h2"),
                    {"op": "wait", "ms": 100}, {"op": "measure-main-latency-stop"}, {"op": "dump", "path": at("hdump")}])
                h = [float(read(folder, f"h{i}")) * 1000 for i in range(3)]
                numbers["header"].append(max(h[1] - h[0], h[2] - h[1]))
                numbers["hstall"].append(read(folder, "hdump")["mainLatencyMaxMs"])
                t = [float(read(folder, f"t{i}")) * 1000 for i in range(5)]
                for name, value in [("open", t[1] - t[0]), ("end", t[2] - t[1]), ("back", t[4] - t[3]),
                                    ("main", read(folder, "dump")["mainLatencyLongestTurnMs"]), ("stall", read(folder, "dump")["mainLatencyMaxMs"])]:
                    numbers[name].append(value)
                seen = read(folder, "end")["table"]["seenRows"]
                if sum(seen) < records:
                    sys.exit(f"bench-csv: the last record is not on the screen: {seen}")
            print(f"{title}, median of {runs} runs")
            for name, values in numbers.items():
                show("  " + name, values)


def main():
    if sys.argv[1:2] == ["table"]:
        return tables(int(os.environ.get("RUNS", 3)), " ".join(sys.argv[2:]))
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
        check, turn, piece, own, paint = [], [], [], [], []
        plain = [install, {"op": "pluginSettings", "name": "dev.znotes.csv", "text": '{"color_columns": false}'}]
        plugins = {"without plugin": [], "with plugin": [install], "without colors": plain}
        typing = {(kind, plugin): [] for kind in ("csv", "txt") for plugin in plugins if (kind, plugin) != ("txt", "without colors")}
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
                is_whole = (kind, plugin) == ("csv", "with plugin")
                launch(folder, plugins[plugin] + [
                    {"op": "open", "path": at("a." + kind)}, {"op": "wait", "ms": 1500},
                    {"op": "bench", "count": 100, "at": 0.5, "intervalMs": 30, "path": at("typing")}]
                    + [until("", "after")] * is_whole)
                if is_whole:
                    # The events of the opening are in it too: they are few.
                    own.append(read(folder, "after")["typing"] / 100)
                    paint.append(read(folder, "after")["painting"])
                result = read(folder, "typing")
                values.append((result["latencyMedianMs"], result["latencyP95Ms"]))
        print(f"{megabytes} MB, {records} records, median of {runs} runs")
        show("check", check)
        show("main", turn)
        show("piece", piece)
        show("own", own)
        show("paint", paint)
        for (kind, plugin), values in typing.items():
            for i, name in enumerate(["median", "p95"]):
                show(f"typing {name} .{kind} {plugin}", [v[i] for v in values])


if __name__ == "__main__":
    main()
