#!/usr/bin/env python3
"""Typing in a text decorated by a plugin: the Rust example highlights TODO and hides ** in a .md of 5 000 lines.

500 keys, 30 ms apart, in the middle of the file. For every key it measures the time from the key reaching the text view to
the end of the drawing pass that shows it. The pass counts only when it has the decorations the plugin made for the text
with that very key; if one does not, the script fails: the numbers would be of something else. The same typing without the
plugin is printed for comparison.

Goal: p95 of 16 ms, a frame at 60 Hz. It is not a gate: a busy computer is slower.
Usage: scripts/measure-typing.py [runs]   (default 1; the medians of the runs are printed)
Needs the release app (make app) and the example (make example-plugin); `make measure-typing` builds both.
"""
import json
import os
import platform
import statistics
import subprocess
import sys
import tempfile

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
APP = "build/znotes.app/Contents/MacOS/znotes"
PLUGIN = "sdk/rust/examples/uppercase/dist/uppercase"
KEYS, INTERVAL, LINES, GOAL = 500, 30, 5000, 16.0

BLOCK = """## Section {n}

A paragraph with **strong** words, `code` and TODO: something to do, as notes usually have it.
- first item with **bold** text
- [ ] a task, TODO
> A quote with **some** words.

```js
const x{n} = {n}; // TODO
```

"""


def document():
    text = "".join(BLOCK.format(n=n) for n in range(LINES))
    return "".join(text.splitlines(keepends=True)[:LINES])


def measure(folder, with_plugin):
    support = os.path.join(folder, "support")
    os.makedirs(support)
    source, result, script = (os.path.join(folder, n) for n in ("notes.md", "result.json", "script.json"))
    with open(source, "w", encoding="utf-8") as f:
        f.write(document())
    steps = [{"op": "installPlugin", "path": os.path.abspath(PLUGIN)}] if with_plugin else []
    steps += [
        {"op": "open", "path": source},
        {"op": "wait", "ms": 1500},
        {"op": "bench", "count": KEYS, "at": 0.5, "intervalMs": INTERVAL, "text": "some **bold** text, TODO more ", "path": result},
        {"op": "quit"},
    ]
    with open(script, "w", encoding="utf-8") as f:
        json.dump(steps, f)
    env = {**os.environ, "ZNOTES_SUPPORT_DIR": support, "ZNOTES_TEST_SCRIPT": script}
    # In the background App Nap would slow the app down after a while.
    subprocess.run([APP, "-NSAppSleepDisabled", "YES"], env=env, timeout=120, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    with open(result, encoding="utf-8") as f:
        answer = json.load(f)
    drawn = answer["keysDrawnWithDecorations"]
    if answer["keystrokes"] != KEYS or drawn != (KEYS if with_plugin else 0):
        sys.exit(f"measure-typing: {drawn} of {answer['keystrokes']} keys were drawn with their decorations")
    return answer


def main():
    runs = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    for path, how in ((APP, "make app"), (os.path.join(PLUGIN, "plugin.json"), "make example-plugin")):
        if not os.path.exists(path):
            sys.exit(f"measure-typing: no {path}, run {how} first")
    chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    print(f"machine: {chip}, macOS {platform.mac_ver()[0]}, load {os.getloadavg()[0]:.1f}")
    print(f"{KEYS} keys, {INTERVAL} ms apart, in the middle of {LINES} lines of Markdown; median of {runs} run(s)")
    for name, with_plugin in (("with decorations", True), ("without the plugin", False)):
        answers = []
        for _ in range(runs):
            with tempfile.TemporaryDirectory() as folder:
                answers.append(measure(folder, with_plugin))
        median, p95, longest = (statistics.median(a[k] for a in answers) for k in ("latencyMedianMs", "latencyP95Ms", "latencyMaxMs"))
        goal = f"   goal p95 ≤ {GOAL:.0f} ms: {'met' if p95 <= GOAL else 'NOT met'}" if with_plugin else ""
        print(f"{name + ':':20} median {median:5.1f} ms   p95 {p95:5.1f} ms   max {longest:5.1f} ms{goal}")


main()
