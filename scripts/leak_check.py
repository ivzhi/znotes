#!/usr/bin/env python3
"""Fails when secrets or personal data are about to be published.

Checks the files, every commit of the range (contents, file names, message, author) and the pull request text.
Secrets are found by a pinned gitleaks, personal data by the patterns below and by the PRIVATE_TERMS environment
variable: words separated by newlines or commas. Never put real personal data in this file or in its tests.

Matched values are never printed, because CI logs are public: only the place and the rule name.

  leak_check.py                     working copy and commits since origin/main
  leak_check.py --text pr.md        the same plus a text that is about to be published
  leak_check.py --all               the whole history
  leak_check.py --github-event      what CI runs: range and pull request text come from GITHUB_EVENT_PATH

Exit code: 0 clean, 1 violations found, 2 the check itself failed.
"""
from __future__ import annotations

import argparse
import bisect
import functools
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unicodedata
from pathlib import Path

GITLEAKS_VERSION = "8.30.1"
GITLEAKS_SHA256 = {
    "darwin_arm64": "b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5",
    "darwin_x64": "dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709",
    "linux_arm64": "e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080",
    "linux_x64": "551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb",
}
GITLEAKS_CONFIG = Path(__file__).resolve().parent.parent / ".gitleaks.toml"

HOME_PATH = re.compile(r"[\\/](Users|home)[\\/]+(\w[\w.-]*)")
# The last one is the home of every program made with Emscripten, here Graphviz in viz-global.js.
HOME_ALLOWED = {("Users", "runner"), ("Users", "u"), ("home", "u"), ("home", "web_user")}
# The lookbehinds here and in LOCAL_HOST keep the search linear on long runs of letters: one attempt per run.
EMAIL = re.compile(r"(?<![\w.%+-])[\w.%+-]+(?:\[bot\])?@((?:[\w-]+\.)+[^\W\d_]{2,})")
# Service and documentation (RFC 2606) addresses, SSH remotes, image names such as icon@2x.png, and the authors in
# copyright lines that their licenses require to keep: the WTFPL in LICENSE, arrayref and slotmap in the third-party ones. The one of PlantUML is in the texts of its engine.
EMAIL_ALLOWED = re.compile(
    r"(?:no-?reply@.+|.+@users\.noreply\.github\.com|git@github\.com|sam@hocevar\.net"
    r"|roundyd@physics\.oregonstate\.edu|orsonpeters@gmail\.com|plantuml@gmail\.com|.+@example\.(?:com|org|net)"
    r"|.+@[23]x\.(?:png|jpe?g|gif|svg|webp|pdf))",
    re.IGNORECASE,
)
NOREPLY = re.compile(r"(?:no-?reply@.+|.+@users\.noreply\.github\.com)", re.IGNORECASE)
# settings.local.json is a file name, not a host.
LOCAL_HOST = re.compile(r"(?<![\w-])-*\w[\w-]*\.local(?![\w-]|\.\w)", re.IGNORECASE)
PRIVATE_KEY = re.compile(r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----")

# The copyright line of highlight.js, which its license requires to keep: the sha256 of the line and the files that have
# it. Private words are allowed in this very line only; every other rule applies to it as well.
LICENSE_LINE = "8f5647a75bff24fba279394a1911a5b05e7094a367052d72b6604f7c218f8aa0"
LICENSE_FILES = {"znotes/plugins/markdown/assets/highlight.LICENSE", "znotes/THIRD_PARTY_LICENSES.txt"}


class CheckFailed(Exception):
    pass


class Unit:
    """One piece of text to check. `kind`: file, name, message, author or text."""

    def __init__(self, kind, text, *, path="", oid="", commit="", raw=None):
        self.kind, self.text, self.path, self.oid, self.commit, self.raw = kind, text, path, oid, commit, raw


def git(*args, stdin=None) -> bytes:
    r = subprocess.run(["git", *args], input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode:
        raise CheckFailed(f"git {args[0]} failed with exit code {r.returncode}")
    return r.stdout


def decode(data: bytes) -> str:
    return data.decode("utf-8", "replace")


def file_unit(data: bytes, **where) -> Unit:
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        return Unit("file", data.decode("utf-16", "replace"), **where)
    return Unit("file", decode(data), raw=data if b"\0" in data else None, **where)


# What to check


def blobs(entries: dict) -> list:
    """`entries`: oid -> path. Oids that are not blobs (trees, submodules) are skipped."""
    out, pos, units = git("cat-file", "--batch", stdin="".join(f"{o}\n" for o in entries).encode()), 0, []
    for oid, path in entries.items():
        end = out.index(b"\n", pos)
        header = out[pos:end].split()
        pos = end + 1
        if header[-1] == b"missing":
            continue
        size = int(header[2])
        if header[1] == b"blob":
            units.append(file_unit(out[pos : pos + size], path=path, oid=oid))
        pos += size + 1
    return units


def tree_units(head: str) -> list:
    entries, units = {}, []
    for item in filter(None, git("ls-tree", "-rz", "--full-tree", head).split(b"\0")):
        meta, path = item.split(b"\t", 1)
        entries.setdefault(meta.split()[2].decode(), decode(path))
        units.append(Unit("name", decode(path), path=decode(path), oid=meta.split()[2].decode()))
    return units + blobs(entries)


def range_units(revs: list, known: set) -> list:
    units, entries = [], {}
    # Every object the range brings in, so a file that was added and then deleted, or slipped into a merge, is seen too.
    for line in git("rev-list", "--objects", *revs).splitlines():
        oid, _, path = decode(line).partition(" ")
        if path and oid not in known:
            entries[oid] = path
    units += blobs(entries)
    for sha in decode(git("rev-list", *revs)).split():
        fields = decode(git("show", "-s", "--format=%an%x00%ae%x00%cn%x00%ce%x00%B", sha)).split("\0", 4)
        units.append(Unit("author", f"{fields[0]} <{fields[1]}>\n{fields[2]} <{fields[3]}>", commit=sha))
        units.append(Unit("message", fields[4], commit=sha))
        names = git("diff-tree", "-r", "-m", "--root", "--no-commit-id", "--name-only", "-z", sha)
        units += [Unit("name", decode(n), path=decode(n), commit=sha) for n in set(names.split(b"\0")) if n]
    return units


def worktree_units(known: set) -> list:
    """Local changes that are not committed yet."""
    root, units = Path(decode(git("rev-parse", "--show-toplevel")).rstrip("\n")), []
    listed = git("-C", str(root), "ls-files", "-z", "--modified", "--others", "--exclude-standard")
    for name in sorted(set(filter(None, listed.split(b"\0")))):
        path = root / os.fsdecode(name)
        if path.is_symlink():
            data = os.fsencode(os.readlink(path))
        elif path.is_file():
            data = path.read_bytes()
        else:
            continue
        units += [Unit("name", decode(name), path=decode(name)), file_unit(data, path=decode(name))]
    staged = {}
    for item in filter(None, git("-C", str(root), "ls-files", "-z", "--stage").split(b"\0")):
        meta, path = item.split(b"\t", 1)
        if meta.split()[1].decode() not in known:
            staged[meta.split()[1].decode()] = decode(path)
    return units + blobs(staged)


# How to check


def term_patterns(raw: str) -> list:
    patterns = []
    for term in filter(None, (t.strip() for t in re.split(r"[\n,]", unicodedata.normalize("NFC", raw)))):
        body = r"\s+".join(re.escape(word) for word in term.split())
        # A term starts a word. Longer terms may have any ending, which covers case endings and host names; matching them
        # in the middle of a word would hit ordinary words. Short terms have to be whole words.
        end = "" if len(term) >= 4 else r"(?![^\W\d_])"
        patterns.append(re.compile(rf"(?<![^\W\d_]){body}{end}", re.IGNORECASE))
    return patterns


def in_license_line(unit: Unit, text: str, match) -> bool:
    if unit.kind != "file" or unit.path not in LICENSE_FILES:
        return False
    start, end = text.rfind("\n", 0, match.start()) + 1, text.find("\n", match.start())
    line = text[start : end if end >= 0 else len(text)]
    return match.end() <= start + len(line) and hashlib.sha256(line.encode("utf-8", "replace")).hexdigest() == LICENSE_LINE


def personal_data(unit: Unit, terms: list) -> set:
    """(line, rule) pairs."""
    text = unicodedata.normalize("NFC", unit.text)
    starts = [m.end() for m in re.finditer("\n", text)]
    found = set()

    def add(match, rule):
        found.add((bisect.bisect_right(starts, match.start()) + 1, rule))

    for m in HOME_PATH.finditer(text):
        if (m[1], m[2].rstrip(".-")) not in HOME_ALLOWED:
            add(m, "home-path")
    for m in PRIVATE_KEY.finditer(text):
        add(m, "private-key")
    if unit.raw is None:  # in binary files these two match random bytes
        for m in EMAIL.finditer(text):
            if not EMAIL_ALLOWED.fullmatch(m[0]):
                add(m, "email")
        for m in LOCAL_HOST.finditer(text):
            add(m, "local-hostname")
    if unit.kind == "author":  # also catches addresses without a domain, such as user@host
        for n, line in enumerate(text.split("\n"), 1):
            if not NOREPLY.fullmatch(line[line.rfind("<") + 1 : -1]):
                found.add((n, "email"))
    for pattern in terms:
        for m in pattern.finditer(text):
            if not in_license_line(unit, text, m):
                add(m, "private-term")
    return found


def gitleaks_binary() -> str:
    installed = shutil.which("gitleaks")
    if installed:
        r = subprocess.run([installed, "version"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if decode(r.stdout).strip().lstrip("v") == GITLEAKS_VERSION:
            return installed
    arch = {"x86_64": "x64", "amd64": "x64", "arm64": "arm64", "aarch64": "arm64"}.get(platform.machine().lower())
    target = f"{platform.system().lower()}_{arch}"
    if target not in GITLEAKS_SHA256:
        raise CheckFailed(f"install gitleaks {GITLEAKS_VERSION}: no pinned build for {target}")
    cache = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "leak-check"
    binary = cache / f"gitleaks-{GITLEAKS_VERSION}-{target}"
    if binary.exists():
        return str(binary)
    cache.mkdir(parents=True, exist_ok=True)
    url = (
        f"https://github.com/gitleaks/gitleaks/releases/download/v{GITLEAKS_VERSION}"
        f"/gitleaks_{GITLEAKS_VERSION}_{target}.tar.gz"
    )
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        archive = Path(tmp, "gitleaks.tar.gz")
        if subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", str(archive), url]).returncode:
            raise CheckFailed(f"cannot download gitleaks {GITLEAKS_VERSION}")
        if hashlib.sha256(archive.read_bytes()).hexdigest() != GITLEAKS_SHA256[target]:
            raise CheckFailed("gitleaks archive does not match the pinned checksum")
        unpacked = Path(tmp, "gitleaks")
        with tarfile.open(archive) as tar:
            unpacked.write_bytes(tar.extractfile("gitleaks").read())
        unpacked.chmod(0o755)
        unpacked.replace(binary)
    return str(binary)


def secrets(units: list) -> list:
    """(unit, line, rule) triples found by gitleaks. Units are laid out as files, so that one run covers all of them."""
    binary = gitleaks_binary()
    with tempfile.TemporaryDirectory() as tmp:
        source, report = Path(tmp, "source"), Path(tmp, "report.json")
        for i, unit in enumerate(units):
            content = unit.raw if unit.raw is not None else unit.text.encode("utf-8", "replace")
            # gitleaks skips some names altogether (*.svg, package-lock.json), so everything is checked under a neutral
            # one. Files are also checked under their own name, because some rules look at it.
            targets = [source / str(i) / "neutral" / "text"]
            if unit.kind == "file":
                targets.append(source / str(i) / "named" / os.path.basename(unit.path))
            for target in targets:
                target.parent.mkdir(parents=True)
                target.write_bytes(content)
        # The checked files must not be able to switch the check off: no gitleaks:allow comments, no .gitleaksignore.
        r = subprocess.run(
            [binary, "dir", str(source), "--config", str(GITLEAKS_CONFIG), "--ignore-gitleaks-allow"]
            + ["--gitleaks-ignore-path", str(Path(tmp, "none")), "--redact", "--no-banner", "--exit-code", "0"]
            + ["--report-format", "json", "--report-path", str(report)],
            cwd=tmp,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if r.returncode or not report.exists():
            raise CheckFailed(f"gitleaks failed with exit code {r.returncode}")
        found = []
        for leak in json.loads(report.read_text("utf-8")) or []:
            index = Path(os.path.relpath(leak["File"], source)).parts[0]
            found.append((units[int(index)], leak["StartLine"], leak["RuleID"]))
        return found


# Report


def printable(text: str) -> str:
    """File names are untrusted: a line break or `##[` in one could forge a workflow command in the CI log."""
    return "".join(c if c.isprintable() else "?" for c in text).replace("##[", "##?")


def describe(unit: Unit, line: int, hidden: set, in_head: set, revs: list) -> str:
    if unit.kind == "text":
        return f"{unit.path}:{line}"
    if unit.kind in ("message", "author"):
        what = f"message:{line}" if unit.kind == "message" else ("author", "committer")[line - 1]
        return f"commit {unit.commit[:10]}, {what}"
    commit = unit.commit
    if unit.kind == "file" and unit.oid and unit.oid not in in_head and revs:
        commit = introduced_by(unit.oid, tuple(revs))
    suffix = f" (commit {commit[:10]})" if commit else ""
    if unit.path in hidden:
        name = "<hidden file name" + (f", blob {unit.oid[:10]}>" if unit.oid else ">")
    else:
        name = printable(unit.path)
    return f"{name}{suffix}" if unit.kind == "name" else f"{name}:{line}{suffix}"


@functools.lru_cache(maxsize=None)
def introduced_by(oid: str, revs: tuple) -> str:
    """The first commit of the range that has this blob."""
    return decode(git("log", "-m", "--reverse", "--format=%H", f"--find-object={oid}", *revs)).partition("\n")[0]


def exists(rev: str) -> bool:
    r = subprocess.run(["git", "rev-parse", "-q", "--verify", rev + "^{commit}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode == 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Look for secrets and personal data before they are published.")
    parser.add_argument("--base", default="origin/main", help="check commits that are not in this revision")
    parser.add_argument("--head", help="check this revision instead of the working copy")
    parser.add_argument("--all", action="store_true", help="check the whole history")
    parser.add_argument("--text", action="append", default=[], metavar="FILE", help="also check this text")
    parser.add_argument("--github-event", action="store_true", help="take everything from GITHUB_EVENT_PATH")
    args = parser.parse_args()

    base, head, units = args.base, args.head or "HEAD", []
    if args.github_event:
        event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text("utf-8"))
        if "pull_request" in event:
            pr = event["pull_request"]
            base, head = pr["base"]["sha"], pr["head"]["sha"]
            units.append(Unit("text", pr["title"] or "", path="pull request title"))
            units.append(Unit("text", pr["body"] or "", path="pull request description"))
        else:
            base, head = event["before"], event["after"]
            if not exists(base):  # new branch or force push: the previous state is unknown
                args.all = True
    elif not args.all and not exists(base):
        raise CheckFailed(f"no revision {base}: fetch it or pass --base or --all")
    for name in args.text:
        units.append(Unit("text", Path(name).read_text("utf-8", "replace"), path=name))

    revs = [head] if args.all else [head, f"^{base}"]
    tree = tree_units(head)
    in_head = {u.oid for u in tree}
    units += tree + range_units(revs, in_head)
    if not args.head and not args.github_event:
        units += worktree_units(in_head)

    raw_terms = os.environ.get("PRIVATE_TERMS", "")
    terms = term_patterns(raw_terms)
    if not terms:
        prefix = "::warning::" if os.environ.get("GITHUB_ACTIONS") else "warning: "
        print(f"{prefix}PRIVATE_TERMS is not set: the check for private words is skipped, the others still run")

    found = [(u, line, rule) for u in units for line, rule in personal_data(u, terms)] + secrets(units)
    hidden = {u.path for u, _, _ in found if u.kind == "name"}
    lines = sorted({f"{describe(u, line, hidden, in_head, revs)}: {rule}" for u, line, rule in found})
    commits = sum(u.kind == "message" for u in units)
    if not lines:
        print(f"leak check: clean ({sum(u.kind == 'file' for u in units)} files, {commits} commits)")
        return 0
    for line in lines:
        print("- " + line)  # not just spaces: the runner ignores them and would obey a file name such as ::debug::
    print(f"leak check: {len(lines)} violation(s), values are hidden. A value that was pushed must be treated as leaked:")
    print("revoke the secret, then rewrite the commits, since deleting it in a new commit leaves it in the history.")
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except CheckFailed as e:
        print(f"leak check failed: {e}", file=sys.stderr)
        sys.exit(2)
