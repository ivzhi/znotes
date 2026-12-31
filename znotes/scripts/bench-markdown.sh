#!/bin/sh
# The Markdown split in the release app: typing latency with the preview open, time from a pause to the new preview,
# first opening of the split, documents of 1, 2, 4 and 12 million characters. And WYSIWYG: typing, also in a long
# block of code, and switching to it.
# And tables: typing in a cell of a document of 5 000 lines with 20 tables, and of a table of 2 000 cells,
# also in a narrow window.
# And diagrams: typing between 20 of them, and how soon they are there.
# And pictures: typing in WYSIWYG among 5 000 images of a diagram that asks for a file from the web, and of one that is drawn.
# Usage: scripts/bench-markdown.sh [--column] [--wysiwyg | --tables | --diagrams | --pictures] [runs]   (default 5; typing takes min(runs, 3) runs
# of 200 keys). Medians are printed. --wysiwyg, --tables, --diagrams, --pictures: only that part. --column: with the width of the text limited.
set -eu
cd "$(dirname "$0")/.."
if [ "${1:-}" = "--column" ]; then export COLUMN=1; shift; fi
if [ "${1:-}" = "--wysiwyg" ]; then export PART=wysiwyg; shift; fi
if [ "${1:-}" = "--tables" ]; then export PART=tables; shift; fi
if [ "${1:-}" = "--diagrams" ]; then export PART=diagrams; shift; fi
if [ "${1:-}" = "--pictures" ]; then export PART=pictures; shift; fi
RUNS="${1:-5}"
[ -x build/znotes.app/Contents/MacOS/znotes ] || { echo "build the app first: make app" >&2; exit 1; }
printf 'machine: %s, macOS %s\n' "$(sysctl -n machdep.cpu.brand_string)" "$(sw_vers -productVersion)"
exec python3 - "$RUNS" <<'PY'
import json, os, statistics, subprocess, sys, tempfile

RUNS = int(sys.argv[1])
APP = "build/znotes.app/Contents/MacOS/znotes"
PLUGIN = "dev.znotes.markdown"

BLOCK = """## Section {n}

A paragraph with **strong** and *emphasized* text, `code`, a [link](https://example.com/{n}) and some more words
that make it a little longer, as notes usually are.

- first item {n}
- second item
  - nested item
- [ ] a task

| Name | Value |
|------|------:|
| a{n} | {n} |
| b{n} | 2 |

```js
const x{n} = {n}; // a comment
```

> A quote with some words.

"""


def document(characters=None, lines=None):
    out, size, count, n = [], 0, 0, 0
    while (size < characters) if characters else (count < lines):
        block = BLOCK.format(n=n)
        out.append(block)
        size += len(block)
        count += block.count("\n")
        n += 1
    return "".join(out)


def command(name, text=None):
    step = {"op": "pluginCommand", "name": f"{PLUGIN}/{name}"}
    return {**step, "text": text} if text else step


class Run:
    """One launch of the app with a script."""

    def __init__(self, text):
        self.dir = tempfile.TemporaryDirectory()
        self.file = self.path("a.md")
        with open(self.file, "w") as f:
            f.write(text)
        if os.environ.get("COLUMN"):
            os.mkdir(self.path("support"))
            with open(self.path("support/settings.json"), "w") as f:
                json.dump({"settingsVersion": 1, "limitMarkdownWidth": True}, f)

    def path(self, name):
        return os.path.join(self.dir.name, name)

    def mark(self, name):
        return {"op": "mark", "path": self.path(name)}

    def js(self, code, name="js", pattern="", timeout=20):
        return {"op": "pluginUntil", "name": f"{PLUGIN}/test-eval", "path": self.path(name), "text": code, "pattern": pattern, "timeout": timeout}

    def state(self, pattern, timeout=60, name="state"):
        return {"op": "pluginUntil", "name": f"{PLUGIN}/test-state", "path": self.path(name), "pattern": pattern, "timeout": timeout}

    def go(self, steps):
        with open(self.path("script.json"), "w") as f:
            json.dump([{"op": "open", "path": self.file}, {"op": "wait", "ms": 700}] + steps + [{"op": "quit"}], f)
        env = {**os.environ, "ZNOTES_SUPPORT_DIR": self.path("support"), "ZNOTES_TEST_SCRIPT": self.path("script.json")}
        code = subprocess.run([APP], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300).returncode
        if code != 0:
            sys.exit(f"bench-markdown: the app ended with code {code}")

    def read(self, name):
        with open(self.path(name)) as f:
            return json.load(f)


def report(name, values, unit="ms"):
    print(f"{name:<52} {statistics.median(values):8.1f} {unit}   (min {min(values):.1f}, max {max(values):.1f}, runs {len(values)})", flush=True)


WATCH = """(globalThis.last = 0, new MutationObserver(() => last = performance.timeOrigin + performance.now())
  .observe(document.querySelector('main'), { childList: true, subtree: true }), 1)"""


def typing(name, text, runs, preview_runs):
    p95, stalls, delays, firsts = [], [], [], []
    for i in range(max(runs, preview_runs)):
        r = Run(text)
        steps = [r.mark("t0"), command("mode-split"), r.state('"fresh":true'), r.mark("t1")]
        if i < preview_runs:
            steps += [r.js(WATCH), {"op": "select", "range": [len(text) // 2, 0]}, {"op": "type", "text": "newword", "intervalMs": 30},
                      r.mark("typed"), r.js("document.querySelector('main').textContent.includes('newword')", pattern="true"), r.js("last", "last")]
        if i < runs:
            steps += [{"op": "bench", "count": 200, "at": 0.5, "intervalMs": 30, "path": r.path("bench.json")}]
        r.go(steps)
        firsts.append((r.read("t1") - r.read("t0")) * 1000)
        if i < preview_runs:
            # The step "type" waits one interval (30 ms) after the last key, and then comes the mark.
            delays.append(r.read("last") - r.read("typed") * 1000 + 30)
        if i < runs:
            b = r.read("bench.json")
            p95.append(b["latencyP95Ms"])
            stalls.append(b["latencyMaxMs"])
    report(f"{name}: first split (to within 50 ms)", firsts)
    report(f"{name}: typing p95", p95)
    report(f"{name}: typing max", stalls)
    report(f"{name}: last key to new preview", delays)


def large(name, text, runs):
    times, stalls, sections = [], [], []
    for _ in range(runs):
        r = Run(text)
        r.go([command("mode-split"), {"op": "wait", "ms": 500}, {"op": "measure-main-latency-start"}, r.mark("t0"), command("refresh"),
              r.state('"busy":false'), r.mark("t1"), {"op": "measure-main-latency-stop"}, {"op": "dump", "path": r.path("dump.json")}])
        times.append(r.read("t1") - r.read("t0"))
        stalls.append(r.read("dump.json")["mainLatencyMaxMs"])
        s = r.read("state")
        sections.append(s["sections"])
        assert s["fail"] == "", s
    report(f"{name}: whole preview", times, "s ")
    report(f"{name}: longest stall of the main thread", stalls)
    print(f"{name}: sections shown {sections[0]}, message: {s['strip'] or 'none'}", flush=True)


def wysiwyg(name, text, runs):
    """Goals: typing p95 of 16 ms, 500 ms to switch, no longer stall on the way."""
    p95, longest, plain, switches, stalls, at_once = [], [], [], [], [], []
    keys = "some **bold** text and `code` more "
    for _ in range(runs):
        r = Run(text)
        bench = {"op": "bench", "count": 200, "at": 0.5, "intervalMs": 30, "text": keys}
        r.go([{**bench, "path": r.path("source.json")}, {"op": "scroll", "at": 0}, {"op": "measure-main-latency-start"}, r.mark("t0"),
              command("mode-wysiwyg"), r.state('"formatted":true'), r.mark("t1"), {"op": "wait", "ms": 200},
              {"op": "measure-main-latency-stop"}, {"op": "find-dump", "path": r.path("stall.json")}, {**bench, "path": r.path("bench.json")}])
        b = r.read("bench.json")
        at_once.append(100 * b["keysDrawnWithDecorations"] / b["keystrokes"])
        p95.append(b["latencyP95Ms"])
        longest.append(b["latencyMaxMs"])
        plain.append(r.read("source.json")["latencyP95Ms"])
        switches.append((r.read("t1") - r.read("t0")) * 1000)
        stalls.append(r.read("stall.json")["mainLatencyLongestTurnMs"])
    report(f"{name}: switch to WYSIWYG (to within 50 ms)", switches)
    report(f"{name}: longest stall on the way", stalls)
    report(f"{name}: typing p95 in WYSIWYG", p95)
    report(f"{name}: typing max in WYSIWYG", longest)
    # The others are drawn with the decorations znotes has moved, and get theirs from the background right after that.
    report(f"{name}: keys formatted in the same drawing", at_once, "% ")
    report(f"{name}: typing p95 in the source", plain)


def code_block(name, language, lines, runs):
    """Goal: typing p95 of 16 ms in the middle of a long block of code."""
    code = "".join(f"const x{n} = f({n}, 'a'); /* b */ if (x{n}) {{ g({n}); }}\n" for n in range(lines))
    text = f"# Title\n\nSome words.\n\n```{language}\n{code}```\n\nThe end.\n"
    p95, longest = [], []
    for _ in range(runs):
        r = Run(text)
        r.go([command("mode-wysiwyg"), r.state('"formatted":true'), {"op": "wait", "ms": 300},
              {"op": "bench", "count": 200, "at": 0.5, "intervalMs": 30, "text": "let a = 'b'; // c ", "path": r.path("bench.json")}])
        b = r.read("bench.json")
        p95.append(b["latencyP95Ms"])
        longest.append(b["latencyMaxMs"])
    report(f"{name}: typing p95 in WYSIWYG", p95)
    report(f"{name}: typing max in WYSIWYG", longest)


def table(rows, columns, n=0):
    lines = ["| " + " | ".join(f"Column {c}" for c in range(columns)) + " |", "|" + "---|" * columns]
    lines += ["| " + " | ".join(f"cell **{n}**.{r}.{c}" if c % 3 == 0 else f"value {r * c}" for c in range(columns)) + " |" for r in range(rows - 1)]
    return "\n".join(lines) + "\n\n"


def tables(name, text, cell, runs, width=None):
    """Goal: typing p95 of 16 ms in a cell. `width`: of the window."""
    p95, longest, around = [], [], []
    caret = text.index(cell) + len(cell)
    for _ in range(runs):
        r = Run(text)
        bench = {"op": "bench", "count": 200, "at": -1, "intervalMs": 30, "text": "some words | and "}
        r.go(([{"op": "window-width", "size": width}] if width else [])
             + [command("mode-wysiwyg"), r.state('"formatted":true'), {"op": "select", "range": [caret, 0]}, {"op": "wait", "ms": 300},
              {**bench, "path": r.path("cell.json")},
              {"op": "select", "range": [0, 0]}, {"op": "wait", "ms": 300}, {**bench, "path": r.path("text.json")}])
        b = r.read("cell.json")
        p95.append(b["latencyP95Ms"])
        longest.append(b["latencyMaxMs"])
        around.append(r.read("text.json")["latencyP95Ms"])
    report(f"{name}: typing p95 in a cell", p95)
    report(f"{name}: typing max in a cell", longest)
    report(f"{name}: typing p95 above the table", around)


def diagrams(runs, c4=False):
    """Goals: typing p95 of 16 ms, the first diagram in 2 s after the opening, the next in 500 ms."""
    def block(n):
        if c4:
            return (f"```plantuml\n!include <C4/C4_Container>\nPerson(u, \"User {n}\")\nSystem_Boundary(s, \"Start\") {{\n"
                    f"  Container(w, \"Web\", \"Rust\")\n  ContainerDb(d, \"Data\", \"SQL\")\n}}\nRel(u, w, \"Uses\")\nRel(w, d, \"Reads\")\n```\n")
        return (f"```mermaid\nsequenceDiagram\n    A{n}->>B: Hello\n    B->>C: Hello\n    C-->>A{n}: Bye\n```\n" if n % 2 else
                f"```mermaid\nflowchart TD\n    A{n}[Start] --> B{{Ready?}}\n    B -->|yes| C\n    B -->|no| D --> A{n}\n```\n")

    count, name = (3, "3 C4") if c4 else (20, "20 diagrams")
    text = "".join(f"## Part {n}\n\n{block(n)}\nSome words after it.\n\n" for n in range(count))
    first, following, p95, longest = [], [], [], []
    for _ in range(runs):
        r = Run(text)
        images = "document.querySelectorAll('.diagram img').length > %d"
        r.go([r.mark("t0"), command("mode-split"), r.js(images % 0, pattern="true"), r.mark("t1"),
              {"op": "wait", "ms": 1000}, r.js(WATCH),
              {"op": "select", "range": [text.index("Start"), 0]}, {"op": "type", "text": "Z"}, r.mark("typed"), {"op": "wait", "ms": 1000}, r.js("last", "last"),
              {"op": "bench", "count": 200, "at": text.index("Start") / len(text), "intervalMs": 30, "path": r.path("bench.json")}])
        first.append((r.read("t1") - r.read("t0")) * 1000)
        following.append(r.read("last") - r.read("typed") * 1000 + 30)
        b = r.read("bench.json")
        p95.append(b["latencyP95Ms"])
        longest.append(b["latencyMaxMs"])
    report(f"{name}: split to the first one (within 50 ms)", first)
    report(f"{name}: last key to the new picture", following)
    report(f"{name}: typing p95 in a diagram", p95)
    report(f"{name}: typing max in a diagram", longest)
    in_text(name, text, count, runs)


def in_text(name, text, count, runs):
    """The same in WYSIWYG, where the code is shown while it is typed. Memory: at the start, and after a scroll through all."""
    first, live, following, p95, longest, before, after = [], [], [], [], [], [], []
    code = text.index("Start") if "Start" in text else 0
    drawn = lambda n: r.state(f'"drawn":{n},', timeout=60)
    for _ in range(runs):
        r = Run(text)
        see = []
        for n in range(count):
            see += [{"op": "scroll-text", "range": [text.index(f"## Part {n}\n"), 0]}, {"op": "wait", "ms": 400}]
        r.go([r.mark("t0"), command("mode-wysiwyg"), r.state('"picture":true'), r.mark("t1"), {"op": "wait", "ms": 1500},
              {"op": "dump", "path": r.path("start.json")}]
             + see + [drawn(count), {"op": "wait", "ms": 1500}, {"op": "dump", "path": r.path("end.json")},
              # The diagram under the code follows the typing.
              {"op": "select", "range": [code, 0]}, {"op": "wait", "ms": 500}, {"op": "type", "text": "Y"}, r.mark("live0"), r.state("YStart"), drawn(count), r.mark("live1"),
              # And it is drawn when the cursor leaves the block at once.
              {"op": "type", "text": "Z"}, r.mark("typed"),
              {"op": "select", "range": [text.rindex("Some words", 0, code) if "Some words" in text[:code] else text.index("Some words") + 5, 0]},
              r.state("ZStart"), drawn(count), r.mark("drawn"), {"op": "select", "range": [code, 0]}, {"op": "wait", "ms": 500},
              {"op": "bench", "count": 200, "at": -1, "intervalMs": 30, "path": r.path("bench.json")}])
        first.append((r.read("t1") - r.read("t0")) * 1000)
        live.append((r.read("live1") - r.read("live0")) * 1000)
        following.append((r.read("drawn") - r.read("typed")) * 1000)
        b = r.read("bench.json")
        p95.append(b["latencyP95Ms"])
        longest.append(b["latencyMaxMs"])
        before.append(r.read("start.json")["footprintMB"])
        after.append(r.read("end.json")["footprintMB"])
    report(f"{name}: WYSIWYG to the first one (within 50 ms)", first)
    report(f"{name}: last key to the picture under the code", live)
    report(f"{name}: leaving the code to the new picture", following)
    report(f"{name}: typing p95 in WYSIWYG", p95)
    report(f"{name}: typing max in WYSIWYG", longest)
    report(f"{name}: memory before a scroll", before, "MB")
    report(f"{name}: memory after a scroll through all", after, "MB")


def pictures(runs):
    """Goal: a diagram that asks for something is not slower to type next to than one that is drawn."""
    kinds = {"asking": ("!include https://example.com/t.puml\nA -> B\n", '"a.puml":"frame+'), "drawn": ("A -> B\n", '"a.puml":"image')}
    results = {kind: ([], []) for kind in kinds}
    # By turns: the load of the machine is the same for both.
    for _ in range(runs):
        for kind, (diagram, shown) in kinds.items():
            r = Run("Some words\n\n" + "![](a.puml)\n" * 5000)
            with open(r.path("a.puml"), "w") as f:
                f.write(diagram)
            r.go([command("mode-wysiwyg"), r.state(shown), {"op": "wait", "ms": 1000}, {"op": "select", "range": [4, 0]}, {"op": "wait", "ms": 300},
                  {"op": "bench", "count": 200, "at": -1, "intervalMs": 30, "path": r.path("bench.json")}])
            b = r.read("bench.json")
            results[kind][0].append(b["latencyP95Ms"])
            results[kind][1].append(b["latencyMaxMs"])
    for kind, (p95, longest) in results.items():
        report(f"5 000 images, {kind}: typing p95 in WYSIWYG", p95)
        report(f"5 000 images, {kind}: typing max in WYSIWYG", longest)


part = os.environ.get("PART", "all")
if part in ("all", "pictures"):
    pictures(min(RUNS, 3))
if part in ("all", "diagrams"):
    diagrams(min(RUNS, 3))
    diagrams(min(RUNS, 3), c4=True)
if part in ("all", "tables"):
    lines = document(lines=5000 - 20 * 12).replace("| Name | Value |\n|------|------:|\n", "").split("\n## ")
    step = len(lines) // 20
    # The other tables of the document are plain text here: just 20 are tables.
    parts = [("\n## ".join(lines[i * step:(i + 1) * step] if i < 19 else lines[i * step:]) + "\n\n" + table(10, 5, i)) for i in range(20)]
    tables("5 000 lines, 20 tables", "\n## ".join(parts), "cell **10**.4.0", min(RUNS, 3))
    big = "Text\n\n" + table(200, 10) + "\nend\n"
    tables("a table of 2 000 cells", big, "cell **0**.5.3", min(RUNS, 3))
    # The columns do not fit: a wider one takes the room of the others, and their lines break elsewhere.
    tables("2 000 cells, window of 700", big, "cell **0**.5.3", min(RUNS, 3), width=700)
if part in ("all", "typing"):
    typing("5 000 lines", document(lines=5000), min(RUNS, 3), RUNS)
if part in ("all", "wysiwyg"):
    wysiwyg("5 000 lines", document(lines=5000), min(RUNS, 3))
    code_block("a block of 1 400 lines of js", "js", 1400, min(RUNS, 3))
    code_block("the same without a language", "", 1400, min(RUNS, 3))
if part in ("all", "threshold"):
    # The threshold itself: just below it the preview still follows the typing.
    typing("2M characters", document(characters=1_999_000), RUNS, RUNS)
if part in ("all", "large"):
    for millions in (1, 2.05, 4):
        large(f"{millions}M characters", document(characters=int(millions * 1_000_000)), RUNS)
    large("12M characters", document(characters=12_000_000), 1)
PY
