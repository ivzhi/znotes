#!/usr/bin/env python3
"""THIRD_PARTY_LICENSES.txt: licenses of everything that is linked into znotes.app.

scripts/licenses.py          writes the file (after a change of dependencies; needs `cargo` and a finished `swift build`)
scripts/licenses.py --check  fails if a crate of `cargo tree`, SwiftTerm, highlight.js, Mermaid or PlantUML is missing or has another version
"""
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "THIRD_PARTY_LICENSES.txt")
PLUGIN = os.path.join(ROOT, "plugins/markdown")
OWN = {"znotes-markdown", "znotes-plugin"}
LINE = "=" * 100


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def cargo(*args):
    return subprocess.run(["cargo", *args, "--locked"], cwd=PLUGIN, check=True, stdout=subprocess.PIPE, text=True).stdout


def crates():
    tree = cargo("tree", "--prefix", "none", "-e", "normal", "--target", "aarch64-apple-darwin", "-f", "{p}")
    found = {tuple(line.split()[:2]) for line in tree.splitlines() if line.strip()}
    return sorted((name, version.lstrip("v")) for name, version in found if name not in OWN)


def swiftterm_version():
    pins = json.loads(read(os.path.join(ROOT, "Package.resolved")))["pins"]
    return next(p["state"]["version"] for p in pins if p["identity"] == "swiftterm")


def highlight_version():
    return re.search(r"Highlight\.js v([\d.]+)", read(os.path.join(PLUGIN, "assets/highlight.min.js"))[:300]).group(1)


def mermaid_version():
    return read(os.path.join(PLUGIN, "assets/mermaid.version"))


def plantuml_version():
    return read(os.path.join(PLUGIN, "assets/plantuml.version"))


def titles():
    return [f"SwiftTerm {swiftterm_version()}", f"highlight.js {highlight_version()}", "Rust standard library",
            f"Mermaid {mermaid_version()} and what is in it", f"PlantUML {plantuml_version()} and what is in it"] + [
        f"{name} {version}" for name, version in crates()]


def crate_text(package):
    folder = os.path.dirname(package["manifest_path"])
    files = [f for f in sorted(os.listdir(folder)) if re.match(r"(LICEN[SC]E|COPYING|NOTICE)", f, re.I)]
    # Where the author offers a choice, MIT is taken. A license that is required on top of it stays.
    if any("MIT" in f for f in files):
        files = [f for f in files if "MIT" in f or "UNICODE" in f]
    if files:
        return "\n\n".join(read(os.path.join(folder, f)) for f in files)
    if package["repository"] == "https://github.com/madsmtm/objc2":
        return read(os.path.join(ROOT, "scripts/licenses/objc2.txt"))  # its crates come without the file
    sys.exit(f"licenses.py: no license text in {package['name']} {package['version']}")


def write():
    packages = {(p["name"], p["version"]): p
                for p in json.loads(cargo("metadata", "--format-version", "1"))["packages"]}
    texts = {
        titles()[0]: read(os.path.join(ROOT, ".build/checkouts/SwiftTerm/LICENSE")),
        titles()[1]: read(os.path.join(PLUGIN, "assets/highlight.LICENSE")),
        titles()[2]: read(os.path.join(ROOT, "scripts/licenses/rust-std.txt")),
        titles()[3]: read(os.path.join(PLUGIN, "assets/mermaid.LICENSE")),
        titles()[4]: read(os.path.join(PLUGIN, "assets/plantuml.LICENSE")),
    }
    for name, version in crates():
        texts[f"{name} {version}"] = crate_text(packages[name, version])
    # Crates of one project share a text: it is written once, under all their names.
    groups = {}
    for title, text in texts.items():
        groups.setdefault(text, []).append(title)
    out = ["znotes contains the following third-party software. Written by scripts/licenses.py, do not edit."]
    for text, names in groups.items():
        out += [LINE, "\n".join(names), LINE, text]
    with open(OUT, "w", encoding="utf-8") as f:
        f.write("\n\n".join(out) + "\n")


def check():
    lines = set(read(OUT).splitlines())
    missing = [t for t in titles() if t not in lines]
    if missing:
        sys.exit("THIRD_PARTY_LICENSES.txt lacks: " + ", ".join(missing) + "\nRun scripts/licenses.py")
    print("licenses.py: all licenses are in the file")


if __name__ == "__main__":
    check() if sys.argv[1:] == ["--check"] else write()
