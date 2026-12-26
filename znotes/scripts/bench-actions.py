#!/usr/bin/env python3
"""Speed of the everyday actions in the editor of the release app: one table with the goals next to the numbers.

Usage: scripts/bench-actions.py   (make bench-actions builds the app first)

The files are generated: 1.2 MB of HTML, a source file of 50 MB with each kind of line breaks and a file of three characters. The app runs with its
own support folder; a running znotes is not touched. Every launch measures several actions one after another. They never
run at the same time: they would slow each other down.

drawn:       the action, the layout and the drawing of the window
settled:     the same with the syntax colors
paragraphs:  median of the paragraphs laid out per action; the same on a busy machine
CPU, ms/s:   milliseconds of processor time per second, not percent: 10 ms/s is 1 % of one core
load:        load average (1 minute) of the machine when the row was measured

Milliseconds mean something only on a free machine. "over" does not fail the run: only a measurement that did not
finish does. In GitHub Actions the table also goes to the summary of the run.
"""
import json
import os
import platform
import random
import subprocess
import sys
import tempfile

APP = "build/znotes.app/Contents/MacOS/znotes"
HTML_BYTES = 1_200_000
BIG_BYTES = 50_000_000
TIMEOUT = 240  # seconds for one launch
WORDS = "func let var return if else for while struct class import the of and to in is that with".split()


def median(values):
    return percentile(values, 0.5)


def percentile(values, share):
    ordered = sorted(values)
    return ordered[int((len(ordered) - 1) * share + 0.5)]


class Goal:
    """A limit in milliseconds for the median or the p95 of one of the measured times."""

    def __init__(self, limit, stat="median", time="settled"):
        self.limit, self.stat, self.time = limit, stat, time

    def __str__(self):
        time = "" if self.time == "settled" else self.time + " "
        return f"{time}{self.stat} ≤ {self.limit}" + (" ms/s" if self.time == "cpu" else "")

    def met(self, samples):
        values = samples[self.time]
        return (median(values) if self.stat == "median" else percentile(values, 0.95)) <= self.limit


# Typing: the letter is on the screen, then the colors are ready.
KEY_SMALL = [Goal(8, "p95", "drawn"), Goal(16, "p95")]
KEY_BIG = [Goal(16, "p95")]
MOVE = [Goal(16, "p95")]


def html(size):
    r, out, n = random.Random(1), [], 0
    while n < size:
        text = " ".join(r.choice(WORDS) for _ in range(r.randint(3, 60)))
        line = "  " * r.randint(0, 6) + f'<div class="c{r.randint(0, 999)}" id="x{r.randint(0, 99999)}">' \
            f'<a href="/p/{r.randint(0, 9999)}">{text}</a></div>\n'
        out.append(line)
        n += len(line)
    return "".join(out)


BREAKS = {"CRLF": ["\r\n"], "CR": ["\r"], "mixed": ["\n", "\r\n", "\r"]}


def with_breaks(text, breaks):
    """The same lines with these line breaks in turn."""
    return "".join(line + breaks[i % len(breaks)] for i, line in enumerate(text.splitlines()))


def source(size):
    # One block repeated: 50 MB of random words would take longer to make than to measure.
    r, out = random.Random(1), []
    for _ in range(10_000):
        out.append("    " * r.randint(0, 3) + " ".join(r.choice(WORDS) for _ in range(r.randint(3, 14))) + ' { x = 42; "str" } // note\n')
    block = "".join(out)
    return block * (size // len(block) + 1)


class Bench:
    def __init__(self, folder, app):
        self.folder, self.app = folder, app
        self.rows = []  # (title, goals, result or None)

    def path(self, name):
        return os.path.join(self.folder, name)

    def file(self, name, text):
        with open(self.path(name), "w", newline="") as f:
            f.write(text)
        return self.path(name)

    def launch(self, name, steps):
        """Runs the app once. A step is a dict for ZNOTES_TEST_SCRIPT or a row: (title, goals, dict of the step perf)."""
        script, rows = [], []
        for step in steps:
            if isinstance(step, tuple):
                title, goals, perf = step
                result = self.path(f"{name}-{len(rows)}.json")
                rows.append((title, goals, result))
                step = {"op": "perf", "path": result, **perf}
            script.append(step)
        support = self.path(name)
        os.mkdir(support)
        # HOME: the shell of the terminal starts without the settings of the user.
        env = {**os.environ, "HOME": support, "ZNOTES_SUPPORT_DIR": os.path.join(support, "support"),
               "ZNOTES_TEST_SCRIPT": self.file(f"{name}.json", json.dumps(script + [{"op": "quit"}]))}
        # The app runs in the background here: App Nap would slow it down several times.
        process = subprocess.Popen([self.app, "-NSAppSleepDisabled", "YES"], env=env, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            code = process.wait(TIMEOUT)
            problem = f"the app ended with code {code}" if code else None
        except subprocess.TimeoutExpired:
            problem = f"no end after {TIMEOUT} s"
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
        if problem:
            print(f"bench-actions: {name}: {problem}", file=sys.stderr)
        for title, goals, result in rows:
            data = None
            if os.path.exists(result):
                with open(result) as f:
                    data = json.load(f)
            self.rows.append((title, goals, data))
        return problem is None

    def table(self):
        lines = [["Action", "drawn, ms", "settled, ms", "Goal, ms", "", "paragraphs", "load"]]
        for title, goals, data in self.rows:
            goal = ", ".join(map(str, goals))
            if data is None:
                lines.append([title, "–", "–", goal, "not measured", "–", "–"])
                continue
            s = data["samples"]
            times = [f"{median(s[k]):.1f} / {percentile(s[k], 0.95):.1f}" for k in ("drawn", "settled")]
            if "idle" in title.lower():
                times = ["–", f"CPU {median(s['cpu']):.1f} / {percentile(s['cpu'], 0.95):.1f} ms/s"]
            elif goals[0].time == "action":
                times[0] = f"action {median(s['action']):.1f}, drawn {times[0]}"
            verdict = "ok" if all(g.met(s) for g in goals) else "over"
            lines.append([title, *times, goal, verdict, f"{median(s['paragraphs']):.0f}", f"{data['load']:.1f}"])
        widths = [max(len(line[i]) for line in lines) for i in range(len(lines[0]))]
        lines.insert(1, ["-" * w for w in widths])
        return "\n".join("| " + " | ".join(c.ljust(w) for c, w in zip(line, widths)) + " |" for line in lines)


def measure(bench):
    """Every launch, in order. Returns False if one of them did not finish."""
    page = html(HTML_BYTES)
    abc, web = bench.file("abc.txt", "abc"), bench.file("page.html", page)
    e1, e2 = bench.file("e1.txt", "one\n"), bench.file("e2.txt", "two\n")
    copies = [bench.file(f"copy{i}.html", page) for i in range(8)]
    big_text = source(BIG_BYTES)
    big = bench.file("big.swift", big_text)
    # Every kind of line breaks in a launch of its own, next to a small file: opening it is measured, too.
    kinds = {"LF": big, **{kind: bench.file(f"{kind}.swift", with_breaks(big_text, b)) for kind, b in BREAKS.items()}}

    def wait(ms):
        return {"op": "wait", "ms": ms}

    def opened(*paths):
        return [step for p in paths for step in ({"op": "open", "path": p}, wait(200))]

    def middle(size):  # the caret in the middle of the text and on the screen
        return [{"op": "select", "range": [size // 2, 0]}, {"op": "command", "name": "moveRight:"}, wait(300)]

    def perf(name, count, ms=50, **more):
        return {"name": name, "count": count, "intervalMs": ms, **more}

    unwrap = [{"op": "action", "name": "toggleWrapLines:"}, wait(200)]
    in_html, in_big = middle(HTML_BYTES), middle(BIG_BYTES)
    results = [
        bench.launch("small", opened(web, e1, e2, abc) + [
            {"op": "console-toggle"}, wait(1500),
            ("Wrap in a 3-character file, HTML and terminal open", [Goal(10)], perf("wrap", 20)),
            ("Idle with the terminal", [Goal(5, time="cpu")], perf("idle", 8, 1000)),
        ]),
        bench.launch("html", opened(abc, web) + [
            wait(300),
            ("HTML: wrap, start of the file", [Goal(30)], perf("wrap", 20)), *in_html,
            ("HTML: wrap, middle", [Goal(30)], perf("wrap", 20)),
            ("HTML: font size", [Goal(30)], perf("font", 20)),
            ("HTML: invisibles", [Goal(30)], perf("invisibles", 20)),
            ("HTML: theme", [Goal(30)], perf("theme", 20)),
            ("HTML: switch tabs", [Goal(30)], perf("tab", 20)),
            ("HTML: back after wrap in another tab", [Goal(50)], perf("return", 10)), *in_html,
            ("HTML: typing", KEY_SMALL, perf("type", 60, 30)),
            ("HTML: caret down", MOVE, perf("caret", 60, 30)),
            ("HTML: scrolling", MOVE, perf("scroll", 60, 30)),
            ("HTML: window width", MOVE, perf("resize", 20)), *in_html,
            {"op": "find", "path": "class"}, wait(500),
            ("HTML: typing with the find bar", MOVE, perf("type", 60, 30)),
        ]),
        bench.launch("html-unwrapped", unwrap + opened(abc, web) + in_html + [
            ("HTML, no wrap: font size", [Goal(30)], perf("font", 20)),
            ("HTML, no wrap: invisibles", [Goal(30)], perf("invisibles", 20)), *in_html,
            ("HTML, no wrap: typing", KEY_SMALL, perf("type", 60, 30)),
            ("HTML, no wrap: scrolling", MOVE, perf("scroll", 60, 30)),
        ]),
        bench.launch("open", opened(abc) + [
            ("HTML: open the file", [Goal(50, time="action")], perf("open", len(copies), 200, text="\n".join(copies))),
        ]),
        bench.launch("big", opened(big) + in_big + [
            ("50 MB: wrap", [Goal(50)], perf("wrap", 10)),
            ("50 MB: font size", [Goal(50)], perf("font", 10)),
            ("50 MB: invisibles", [Goal(50)], perf("invisibles", 10)),
            ("50 MB: font size after invisibles", [Goal(50)], perf("font-after-invisibles", 10)),
            ("50 MB: color of the text", [Goal(50)], perf("text-color", 10)),
            ("50 MB: color of the background", [Goal(50)], perf("background-color", 10)), *in_big,
            ("50 MB: typing", KEY_BIG, perf("type", 60, 30)),
            ("50 MB: scrolling", MOVE, perf("scroll", 60, 30)),
            *opened(abc),
            ("Wrap in a 3-character file, 50 MB open", [Goal(10)], perf("wrap", 20)),
        ]),
        bench.launch("big-unwrapped", unwrap + opened(big) + in_big + [
            ("50 MB, no wrap: font size", [Goal(50)], perf("font", 10)),
            ("50 MB, no wrap: invisibles", [Goal(50)], perf("invisibles", 10)), *in_big,
            ("50 MB, no wrap: typing", KEY_BIG, perf("type", 60, 30)),
            ("50 MB, no wrap: scrolling", MOVE, perf("scroll", 60, 30)),
        ]),
    ] + [
        bench.launch(f"breaks-{kind}", opened(abc) + [
            (f"50 MB, {kind}: open the file", [Goal(600, time="action")], perf("open", 1, 200, text=path)), *in_big,
            (f"50 MB, {kind}: typing", KEY_BIG, perf("type", 60, 30)),
        ]) for kind, path in kinds.items()
    ]
    return all(results) and all(data is not None for _, _, data in bench.rows)


def main():
    os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    app = os.environ.get("ZNOTES_BENCH_APP") or APP  # another build, or a stub in the tests
    if not os.access(app, os.X_OK):
        sys.exit("build the app first: make app")
    chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    before = os.getloadavg()[0]
    with tempfile.TemporaryDirectory(prefix="znotes-bench-") as folder:
        bench = Bench(folder, os.path.abspath(app))
        finished = measure(bench)
    report = "\n".join([
        f"Machine: {chip}, {os.cpu_count()} cores, macOS {platform.mac_ver()[0]}. "
        f"Load average: {before:.1f} before, {os.getloadavg()[0]:.1f} after. Times: median / p95.",
        "", bench.table(), ""])
    print(report)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as f:
            f.write("### Speed of actions\n\n" + report + "\n")
    if not finished:
        sys.exit("bench-actions: some actions were not measured")


if __name__ == "__main__":
    main()
