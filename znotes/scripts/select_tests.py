#!/usr/bin/env python3
"""Chooses the tests of a change by its files: scripts/test-map.ini, and the tests that name a type of a changed file.

  select_tests.py               the set for this branch with its uncommitted files, from origin/main (make which-tests)
  select_tests.py --diff A..B   the set for any two commits
  select_tests.py --check-map   finds rows of the map without a file and classes that are gone
  select_tests.py --out FILE    also writes the choice for ci.sh and retry_tests.py; with --full it is every test
  select_tests.py --github      CI: the files of the merge commit, the summary and the outputs of the step
  select_tests.py --steps FILE  what ci.sh has to do for a written choice, as shell variables

Everything runs whenever it is not certain which tests belong to a change: an unknown path, a file without a row in the map,
an error of git. A new class without an area is an error: test_select_tests.py stops ci.sh before the build. In CI every 4th
run of a pull request of the day (UTC, all pull requests are counted) is a full one if it changes the app. Runs of main and
those started by hand are always full.
"""
from __future__ import annotations

import argparse
import configparser
import fnmatch
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent.parent
MAP = "znotes/scripts/test-map.ini"
SOURCES, TESTS = "znotes/Sources/", "znotes/Tests/"
# Their classes are chosen one by one. The other targets open no window, take seconds and run whole.
WINDOWED = ("ZNotesAppTests", "ZNotesE2ETests")
EVERY = 4
WORKFLOW = "znotes.yml"

# A folder ends with a slash. `*` also stands for "/".
FULL = (".github/", "scripts/", "znotes/scripts/", "znotes/sdk/", "znotes/Sources/ZNotesPluginABI/", "znotes/Sources/ZNotesPluginKit/",
        "znotes/THIRD_PARTY_LICENSES.txt", "znotes/Resources/Info.plist")
FULL_NAMES = ("Makefile", "Package.*", "Cargo.*", "build.rs", "build.sh", "rust-toolchain*", "*.entitlements")
DOCS = ("README.md", "znotes/README.md", "znotes/docs/")
NOT_IN_CI = ("znotes/scripts/bench-*", "znotes/scripts/measure*")  # started by hand and by znotes-bench.yml
MARKDOWN = ("znotes/plugins/markdown/", "znotes/plugins/lang-*", "znotes/scripts/l10n-values.json",
            "znotes/scripts/l10n-exceptions.txt")
CSV = ("znotes/plugins/csv/",)
# The own package of a plugin. A change of nothing but its version or description does not run everything: see only_version.
PLUGIN_CARGO = re.compile(r"(znotes/plugins/[^/]+/)Cargo\.(toml|lock)")
# The areas of the changes that have no rows in the map.
PLUGIN_AREAS = {"markdown": ("language", "split", "wysiwyg"), "csv": ("csv", "language")}

TITLES = {"full": "everything", "app": "app, related tests", "markdown": "Markdown plugin and languages", "csv": "CSV plugin",
          "map": "the map of the tests", "tests": "only tests, repeated", "docs": "no tests, only the checks of scripts and texts"}


class Unsure(Exception):
    """It is not certain which tests belong to the change. The text is the reason for the full set."""

    def __init__(self, reason: str, files: list[str] | None = None) -> None:
        super().__init__(reason)
        self.files = files or []


# --- git

def git_bytes(*arguments: str, input: bytes | None = None) -> bytes:
    try:
        return subprocess.run(["git", "-C", str(ROOT), *arguments], input=input, capture_output=True, check=True).stdout
    except subprocess.CalledProcessError as error:
        raise Unsure(f"git {arguments[0]} failed: {error.stderr.decode(errors='replace').strip()[:200]}") from error


def git(*arguments: str) -> str:
    return git_bytes(*arguments).decode(errors="replace")


class Commit:
    def __init__(self, name: str) -> None:
        self.name = git("rev-parse", "--verify", "--quiet", "--end-of-options", name + "^{commit}").strip()
        self.paths = set(git("ls-tree", "-r", "-z", "--name-only", self.name).split("\0")) - {""}
        self.texts: dict[str, str] = {}

    def load(self, paths: list[str]) -> None:
        """All of them with one call of git: a hundred calls take seconds."""
        output = git_bytes("cat-file", "--batch", input="".join(f"{self.name}:{path}\n" for path in paths).encode())
        start = 0
        for path in paths:
            end = output.index(b"\n", start)
            size = int(output[start:end].split()[-1])
            self.texts[path] = output[end + 1:end + 1 + size].decode(errors="replace")
            start = end + 1 + size + 1

    def read(self, path: str) -> str | None:
        if path in self.paths and path not in self.texts:
            self.texts[path] = git("show", f"{self.name}:{path}")
        return self.texts.get(path)


class WorkingTree:
    """The files as they are now, with new ones."""

    def __init__(self) -> None:
        listed = git("ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0")
        self.paths = {path for path in listed if path and (ROOT / path).is_file()}

    def load(self, paths: list[str]) -> None:
        pass

    def read(self, path: str) -> str | None:
        return (ROOT / path).read_text(encoding="utf-8", errors="replace") if path in self.paths else None


def changed_files(*range_: str) -> list[str]:
    """Without renames: the old path counts as well as the new one."""
    return [path for path in git("diff", "--no-renames", "--name-only", "-z", *range_).split("\0") if path]


# --- the map

class Map:
    def __init__(self, text: str) -> None:
        parser = configparser.ConfigParser(delimiters=("=",), comment_prefixes=("#",), interpolation=None)
        parser.optionxform = str
        try:
            parser.read_string(text)
            self.areas = {area: set(classes.split()) for area, classes in parser["areas"].items()}
            self.always = {name for classes in parser["always"].values() for name in classes.split()}
            self.sources = {pattern: tuple(areas.split()) for pattern, areas in parser["sources"].items()}
        except (configparser.Error, KeyError) as error:
            raise Unsure(f"{MAP} cannot be read: {str(error).splitlines()[0]}") from error
        for pattern, areas in self.sources.items():
            if not areas or (areas != ("all",) and not set(areas) <= set(self.areas)):
                raise Unsure(f"{MAP} cannot be read: the row {pattern} has no area or an unknown one")

    def row(self, path: str) -> str | None:
        path = path[len(SOURCES):]
        return next((pattern for pattern in self.sources if fnmatch.fnmatchcase(path, pattern)), None)

    def lookup(self, path: str) -> tuple[str, ...] | None:
        return self.sources.get(self.row(path) or "")

    def named(self) -> set[str]:
        """Every class with an area of its own: `ZNotesE2ETests.*` does not count."""
        return {name for names in [self.always, *self.areas.values()] for name in names if "*" not in name}


def expand(names: set[str], tests: Tests) -> set[str]:
    """Names of the map -> Module.Class. A class that is gone is left out: --check-map finds it."""
    return {test for test in tests.classes if test.split(".")[0] in WINDOWED
            and any(test.split(".")[1] == name or fnmatch.fnmatchcase(test, name) for name in names)}


# --- the tests

DECLARATION = re.compile(r"^(?:@\w+(?:\([^)\n]*\))?[ \t]+)*((?:(?:public|open|final|private|fileprivate|internal|indirect)[ \t]+)*)"
                         r"(class|struct|enum|protocol|actor|typealias|extension|func|let|var)[ \t]+(\w+)(?:[ \t]*:[ \t]*(\w+))?",
                         re.MULTILINE)
MEMBER = re.compile(r"^    (?:@\w+(?:\([^)\n]*\))?[ \t]+)*(?:(?:public|open|final|internal|static|class|override)[ \t]+)*(?:func|let|var)[ \t]+(\w+)",
                    re.MULTILINE)
INTERFACE = re.compile(r"^@(?:interface|protocol)[ \t]+(\w+)", re.MULTILINE)
# A test in a class: on one line or up to the closing brace of a member.
TEST_BODY = re.compile(r"^    (?:@?\w+(?:\([^)\n]*\))?[ \t]+)*func[ \t]+test\w*[ \t]*\([^\n]*(?:\}|\n.*?^    \})$", re.MULTILINE | re.DOTALL)
TEST = re.compile(r"\bfunc[ \t]+test\w*[ \t]*\(")
COMMENT = re.compile(r"^[ \t]*//.*$", re.MULTILINE)
TYPES = ("class", "struct", "enum", "protocol", "actor", "typealias")


class Declaration:
    def __init__(self, modifiers: str, kind: str, name: str, base: str | None, body: str) -> None:
        self.kind, self.name, self.base = kind, name, base
        self.body = body
        self.words = set(re.findall(r"\w+", body)) | ({base} if base else set())
        self.tested = kind in ("class", "extension") and bool(TEST.search(body))
        self.private = "private" in modifiers
        # What other files can use: an extension gives them its members.
        self.shared = set() if self.private else set(MEMBER.findall(body)) if kind == "extension" else {name}


class Source:
    """What a Swift file declares. Declarations start at the first column, as in the whole repository."""

    def __init__(self, text: str) -> None:
        self.text = text = COMMENT.sub("", text)
        self.words = set(re.findall(r"\w+", text))
        starts = list(DECLARATION.finditer(text))
        ends = [found.start() for found in starts[1:]] + [len(text)]
        self.declarations = [Declaration(*found.groups(), text[found.end():end]) for found, end in zip(starts, ends)]
        self.types = set(INTERFACE.findall(text)) | {one.name for one in self.declarations if one.kind in TYPES and not one.private}
        self.bases = {one.name: one.base for one in self.declarations if one.kind == "class" and one.base}
        self.tested = {one.name for one in self.declarations if one.tested}  # classes with tests in this file

    def without_tests(self, name: str) -> str:
        """The rest of a test class: data and helpers, which other classes may use."""
        rest = "\n".join(TEST_BODY.sub("", one.body) for one in self.declarations if one.name == name)
        return "\n".join(line for line in rest.splitlines() if line.strip())


class Tests:
    """The test files of a commit and the classes in them."""

    def __init__(self, tree: Commit | WorkingTree) -> None:
        paths = [path for path in sorted(tree.paths)
                 if path.startswith(TESTS) and path.endswith(".swift") and "/Fixtures/" not in path]
        tree.load(paths)
        self.files = {path: Source(tree.read(path) or "") for path in paths}
        if not self.files:
            raise Unsure(f"no tests in {TESTS}")
        self.classes: dict[str, str] = {}  # Module.Class -> file
        self.bases: dict[str, dict[str, str]] = {}  # target -> class -> its superclass
        for path, source in self.files.items():
            self.bases.setdefault(target(path), {}).update(source.bases)
        for path, source in self.files.items():
            for name in source.tested & set(source.bases):
                if "XCTestCase" in self.ancestors(target(path), name):
                    self.classes[f"{target(path)}.{name}"] = path
        self.targets = sorted({test.split(".")[0] for test in self.classes})

    def of_file(self, path: str) -> set[str]:
        return {test for test, file in self.classes.items() if file == path}

    def naming(self, names: set[str], targets: tuple[str, ...]) -> set[str]:
        """Classes in the files that use one of the names."""
        return {test for path, source in self.files.items() if target(path) in targets and names & source.words
                for test in self.of_file(path)}

    def ancestors(self, module: str, name: str) -> set[str]:
        """With the class itself."""
        found: set[str] = set()
        while name and name not in found:
            found.add(name)
            name = self.bases[module].get(name, "")
        return found

    def using(self, path: str, versions: list[Source]) -> set[str]:
        """Classes of a changed test file and of those that use what it shares, directly or through others."""
        module = target(path)
        found = self.of_file(path)
        queue = [one for version in versions for one in version.declarations]
        seen: set[int] = set()
        while queue:
            changed = queue.pop()
            if f"{module}.{changed.name}" in self.classes or not changed.shared:
                continue  # below: what other classes take from a test class
            # Members added to a class of the tests are seen only by its subclasses.
            family = changed.name if changed.kind == "extension" and changed.name in self.bases[module] else None
            for other, source in self.files.items():
                if target(other) != module:
                    continue
                for one in source.declarations:
                    if id(one) in seen or not changed.shared & one.words:
                        continue
                    if family and family not in self.ancestors(module, one.name):
                        continue
                    seen.add(id(one))
                    if f"{module}.{one.name}" in self.classes:
                        found.add(f"{module}.{one.name}")
                    elif one.private:
                        found |= self.of_file(other)
                    else:
                        queue.append(one)
        for test in self.of_file(path):
            name = test.split(".")[1]
            if len({version.without_tests(name) for version in versions}) > 1:
                found |= self.taking_from(module, name)
        return found

    def taking_from(self, module: str, name: str) -> set[str]:
        """Classes that use data of a test class, as in `ViewportTests.html`, or inherit from it."""
        member = re.compile(rf"\b{name}\.\w")
        return {test for test, file in self.classes.items() if test.startswith(module + ".")
                and any(member.search(one.body) or name in self.ancestors(module, one.name)
                        for one in self.files[file].declarations if one.name == test.split(".")[1] or one.private)}

    def using_fixture(self, path: str) -> set[str]:
        name = path[len(TESTS + "Fixtures/"):].split("/")[0]
        found: set[str] = set()
        for file, source in self.files.items():
            if re.search(rf"(?<![\w-])(?:lib)?{re.escape(name)}(?![\w-])", source.text):
                found |= self.using(file, [source]) if not self.of_file(file) else self.of_file(file)
        return found


def target(path: str) -> str:
    return path[len(TESTS):].split("/")[0]


# --- the choice

def fits(path: str, rules: tuple[str, ...]) -> bool:
    return any(path.startswith(rule) if rule.endswith("/") else fnmatch.fnmatchcase(path, rule) for rule in rules)


def without_version(tree: Commit | WorkingTree, folder: str, file: str) -> str:
    """Cargo.toml or Cargo.lock of a plugin without the version and the description of its own package. ValueError, KeyError
    or TypeError: the file is not as expected."""
    import tomllib  # Python 3.11: an older one runs everything

    manifest = tomllib.loads(tree.read(folder + "Cargo.toml") or "")
    package = manifest["package"]
    if file == "toml":
        content, texts = manifest, [package.pop("version"), package.pop("description", "")]
    else:
        content = tomllib.loads(tree.read(folder + "Cargo.lock") or "")
        own, = [one for one in content["package"] if one["name"] == package["name"] and "source" not in one]
        texts = [own.pop("version")]
    if not all(isinstance(text, str) for text in texts):
        raise TypeError("a version or a description that is not a string")
    return repr(content)  # not the values themselves: for Python 1 == True


def only_version(path: str, old: Commit | WorkingTree, new: Commit | WorkingTree) -> bool:
    """Nothing but the version or the description of a plugin has changed in its Cargo.toml or Cargo.lock."""
    found = PLUGIN_CARGO.fullmatch(path)
    try:
        return bool(found) and without_version(old, *found.groups()) == without_version(new, *found.groups())
    except (ImportError, ValueError, KeyError, TypeError, AttributeError):
        return False


def kind_of(path: str, only_version: bool = False) -> str | None:
    """None: nobody knows what the file is for."""
    if path == MAP:
        return "map"
    if fits(path, DOCS) or fits(path, NOT_IN_CI):
        return "docs"
    if fits(path.rsplit("/", 1)[-1], FULL_NAMES) and not only_version:
        return "full"
    if fits(path, MARKDOWN):
        return "markdown"
    if fits(path, CSV):
        return "csv"
    if fits(path, FULL):
        return "full"
    if path.startswith(TESTS) and "/" in path[len(TESTS):]:
        return "tests"
    return "app" if path.startswith(SOURCES) else None


def changed_areas(old: Map, new: Map, tests: Tests, paths: set[str], changed: set[str]) -> set[str]:
    """Areas whose rows or classes differ between two versions of the map. Classes in changed test files do not count:
    they run anyway, and a new class must not bring its whole area."""
    names = {test.split(".")[1] for test in changed}
    areas = {area for area in set(old.areas) | set(new.areas)
             if (old.areas.get(area, set()) ^ new.areas.get(area, set())) - names}
    rows = [(old.sources.get(row), new.sources.get(row)) for row in set(old.sources) | set(new.sources)]
    # The order of the rows matters too.
    rows += [(old.lookup(path), new.lookup(path)) for path in paths if path.startswith(SOURCES)]
    areas |= {area for before, after in rows if before != after for area in (before or ()) + (after or ())}
    return areas


def choose(files: list[str], old: Commit, new: Commit | WorkingTree, tests: Tests, current: Map | None = None) -> dict:
    """The set by files. `current`: the map to use when the commits are older than it."""
    kinds: dict[str, list[str]] = {}
    for path in files:
        kinds.setdefault(kind_of(path, only_version(path, old, new)) or "unknown", []).append(path)
    if not files:
        raise Unsure("no changed files")
    if "unknown" in kinds:
        raise Unsure("a path without a rule in select_tests.py", kinds["unknown"])
    if "full" in kinds:
        raise Unsure("CI, build, dependencies or the API of plugins", kinds["full"])
    if set(kinds) == {"docs"}:
        return result("docs", "only documentation or scripts that CI does not run", kinds["docs"], set(), tests)

    text = new.read(MAP)
    if text is None and current is None:
        raise Unsure(f"no {MAP}")
    map_ = Map(text) if text is not None else current
    before = map_
    if "map" in kinds:
        previous = old.read(MAP)
        if previous is None:
            raise Unsure("the map of the tests is new", [MAP])
        before = Map(previous)

    # Changed test files: their classes, and everybody who uses what they share.
    changed: set[str] = set()
    for path in kinds.get("tests", []):
        if path.startswith(TESTS + "Fixtures/"):
            found = tests.using_fixture(path)
        elif path.endswith(".swift"):
            sources = [Source(text) for text in (old.read(path), new.read(path)) if text is not None]
            found = tests.using(path, sources)
        else:
            found = set()
        if not found and path in new.paths:
            raise Unsure("a test file that no class uses", [path])
        changed |= found
    known = map_.named()
    unmapped = {test for test in tests.classes if test.split(".")[0] in WINDOWED and test.split(".")[1] not in known}
    fresh = sorted(test for test in unmapped if tests.classes[test] in files)
    if fresh:
        raise Unsure("a class of tests without an area in the map: " + ", ".join(fresh), sorted({tests.classes[t] for t in fresh}))

    areas: set[str] = set()
    named: set[str] = set()
    missing = []
    for path in kinds.get("app", []):
        rows = [map_.lookup(path)] + ([before.lookup(path)] if before is not map_ else [])
        if not any(rows) or (rows[0] is None and path in new.paths):
            missing.append(path)
        areas |= {area for row in rows for area in row or ()}
        for text in (old.read(path), new.read(path)):
            named |= Source(text).types if text is not None else set()
    if missing:
        raise Unsure("source files without a row in the map", missing)
    if "all" in areas:
        raise Unsure("files shared by the whole app",
                     [path for path in kinds["app"] if "all" in (map_.lookup(path) or ()) + (before.lookup(path) or ())])
    for plugin in PLUGIN_AREAS.keys() & kinds.keys():
        areas |= set(PLUGIN_AREAS[plugin])
    in_map = changed_areas(before, map_, tests, old.paths | new.paths, changed) if "map" in kinds else set()
    if "all" in in_map:
        raise Unsure("a row of the map with `all` was changed", [MAP])
    areas |= in_map

    warnings = [f"`{test}` has no area in {MAP}: it runs with every change until it gets one" for test in sorted(unmapped)]
    if not areas and "app" not in kinds and changed:
        return result("tests", "only tests", kinds["tests"], changed | unmapped, tests, warnings=warnings)
    names = {name for version in (before, map_) for area in areas for name in version.areas.get(area, ())}
    classes = expand(names | before.always | map_.always, tests) | tests.naming(named, WINDOWED) | changed | unmapped
    classes |= {test for test in tests.classes if test.split(".")[0] not in WINDOWED}
    kind = next(kind for kind in ("app", "markdown", "csv", "map", "tests") if kind in kinds)
    if kind == "tests":  # tests were only deleted
        kind = "map"
    reason = {"app": "the app", "markdown": "the Markdown plugin or a language", "csv": "the CSV plugin",
              "map": "only the map or deleted tests"}[kind]
    choice = result(kind, reason, [path for path in files if kind_of(path) not in ("docs", "tests")] or files, classes, tests,
                    areas, warnings)
    for plugin in PLUGIN_AREAS:
        choice["steps"][plugin] = any(path.startswith(f"znotes/plugins/{plugin}/") for path in files)
    return choice


def test_filter(classes: set[str], tests: Tests) -> str:
    """One regular expression for `swift test --filter`: whole targets by name, so that no new class of theirs is missed."""
    parts = []
    for module in tests.targets:
        everything = {test for test in tests.classes if test.startswith(module + ".")}
        chosen = everything & classes
        if chosen == everything:
            parts.append(rf"{module}\.")
        elif chosen:
            parts.append(rf"{module}\.(?:{'|'.join(sorted(test.split('.')[1] for test in chosen))})/")
    return f"^(?:{'|'.join(parts)})"


def result(kind: str, reason: str, files: list[str], classes: set[str], tests: Tests | None, areas: set[str] = frozenset(),
           warnings: list[str] = ()) -> dict:
    full = kind == "full"
    return {
        "kind": kind, "reason": reason, "files": files, "areas": sorted(areas),
        "classes": sorted(classes), "total": len(tests.classes) if tests else 0,
        "filter": test_filter(classes, tests) if not full and classes else None,
        "repeat": kind == "tests",
        "by_files": None,  # in a full run: the classes that would have been chosen, None if that is everything
        "run_of_the_day": None, "warnings": list(warnings),
        "steps": {"tests": kind != "docs", "sdk": full, "markdown": full, "csv": full,
                  "bundle": kind not in ("tests", "docs")},
    }


def everything(reason: str, files: list[str], tests: Tests | None, by_files: dict | None = None) -> dict:
    choice = result("full", reason, files, set(tests.classes) if tests else set(), tests)
    if by_files:
        choice.update(by_files=by_files["classes"], areas=by_files["areas"], warnings=by_files["warnings"])
    return choice


def select(range_: str | None = None, github: bool = False, full: str | None = None, counter=None) -> dict:
    """`full`: the reason to run everything whatever is changed. `counter`: the number of the run of the day."""
    tests = None
    try:
        if range_:
            first, dots, last = range_.partition("..")
            if not dots or not first or not last or last.startswith("."):
                raise SystemExit("select_tests.py: --diff needs A..B")
            old, new = Commit(first), Commit(last)
            files = changed_files(old.name, new.name)
        elif github:
            if len(git("rev-list", "--parents", "-n", "1", "HEAD").split()) != 3 and not full:
                raise Unsure("the commit is not a merge of the pull request")
            old, new = Commit("HEAD^1"), WorkingTree()
            files = changed_files("HEAD^1", "HEAD")
        else:
            old, new = Commit(git("merge-base", "origin/main", "HEAD").strip()), WorkingTree()
            files = sorted(set(changed_files(old.name)) | set(git("ls-files", "-z", "--others", "--exclude-standard").split("\0")) - {""})
        tests = Tests(new)
        current = Map((ROOT / MAP).read_text(encoding="utf-8")) if range_ else None
        choice = choose(files, old, new, tests, current)
    except Unsure as unsure:
        choice = everything(str(unsure), unsure.files, tests)
    except Exception as error:  # a mistake here must not leave a change without tests
        choice = everything(f"select_tests.py failed: {type(error).__name__}: {error}", [], tests)
    if full:
        return everything(full, [], tests, choice if choice["kind"] != "full" else None)
    if counter:
        # Asked in every run: it is seen that it works, also where it changes nothing.
        try:
            number, problem = counter(), None
        except Exception as error:  # no answer, or not the one expected
            number, problem = None, f"{type(error).__name__}: {error}"
        extended = None
        if choice["kind"] == "app":
            if number is None:
                extended = "the number of the run is unknown"
            elif number % EVERY == 0:
                extended = f"every {EVERY}th run of a pull request is a full one if it changes the app"
        if extended:
            choice = everything(extended, choice["files"], tests, choice)
        choice["run_of_the_day"] = f"{number}" if number is not None else f"unknown, GitHub gave no answer ({problem})"
    return choice


# --- the number of the run

def github_api(path: str, **query) -> dict:
    url = os.environ.get("GITHUB_API_URL", "https://api.github.com") + "/repos/" + os.environ["GITHUB_REPOSITORY"] + path
    if query:
        url += "?" + urllib.parse.urlencode(query)
    request = urllib.request.Request(url, headers={
        "Authorization": "Bearer " + os.environ["GITHUB_TOKEN"], "Accept": "application/vnd.github+json"})
    for pause in (2, 10, None):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read())
        except OSError as error:  # an answer of GitHub other than 200, no network
            if pause is None or getattr(error, "code", 500) < 500:
                raise
        time.sleep(pause)
    raise AssertionError


def run_of_the_day(api, run_id: int, sleep=time.sleep) -> int:
    """Which run of a pull request this one is since midnight UTC, in the whole repository. The same in every attempt.
    By days, because GitHub does not count further than some thousands of runs."""
    run = api(f"/actions/runs/{run_id}")
    for pause in (5, 15, None):  # a new run may be missing in the list for a moment
        numbers: set[int] = set()
        for page in range(1, 11):  # GitHub shows 1000 at most
            runs = api(f"/actions/workflows/{WORKFLOW}/runs", event="pull_request", created=run["created_at"][:10],
                       per_page=100, page=page)["workflow_runs"]
            numbers |= {other["run_number"] for other in runs}
            if len(runs) < 100:
                break
        else:
            raise RuntimeError("too many runs in a day")
        if run["run_number"] in numbers:
            return sum(number <= run["run_number"] for number in numbers)
        if pause:
            sleep(pause)
    raise RuntimeError("this run is not in the list")


# --- output

def skipped(choice: dict) -> list[str]:
    steps = choice["steps"]
    texts = {"tests": "build and tests", "sdk": "checks of the Rust SDK", "markdown": "fmt, clippy, tests and licenses of the Markdown plugin",
             "csv": "fmt, clippy, tests and licenses of the CSV plugin",
             "bundle": "release build and checks of znotes.app"}
    return [text for step, text in texts.items() if not steps[step]]


def code(text: str) -> str:
    """Names of files come from a pull request: they must not become Markdown."""
    return "`" + re.sub(r"[^\w ./+@,:=*()~-]", "?", text) + "`"


def summary(choice: dict) -> str:
    lines = ["### Tests: " + TITLES[choice["kind"]], "", f"- Why: {code(choice['reason']) if 'failed' in choice['reason'] else choice['reason']}"]
    if choice["files"]:
        more = len(choice["files"]) - 10
        lines.append("- Files: " + ", ".join(code(path) for path in choice["files"][:10]) + (f" and {more} more" if more > 0 else ""))
    if choice["run_of_the_day"]:
        lines.append(f"- Run of a pull request today (UTC): {choice['run_of_the_day']}; every {EVERY}th is extended")
    if choice["areas"]:
        lines.append(("- Areas by files: " if choice["kind"] == "full" else "- Areas: ") + ", ".join(choice["areas"]))
    lines.append(f"- Classes of tests: {len(choice['classes'])} of {choice['total']}"
                 + (f"; by files it would be {len(choice['by_files'])}" if choice["by_files"] is not None else ""))
    if skipped(choice):
        lines.append("- Skipped: " + "; ".join(skipped(choice)))
    lines += [f"- ⚠️ {warning}" for warning in choice["warnings"]]
    lines.append(f"- The same on your Mac: `make {'ci' if choice['kind'] == 'full' else 'check'}`")
    return "\n".join(lines) + "\n"


def check_map() -> list[str]:
    try:
        tree = WorkingTree()
        map_, tests = Map((ROOT / MAP).read_text(encoding="utf-8")), Tests(tree)
    except Unsure as unsure:
        return [str(unsure)]
    sources = {path for path in tree.paths if path.startswith(SOURCES)}
    used = {map_.row(path) for path in sources}
    problems = [f"[sources] {row}: no file gets to this row" for row in map_.sources if row not in used]
    classes = {test.split(".")[1] for test in tests.classes if test.split(".")[0] in WINDOWED}
    problems += [f"no such class of tests: {name}" for name in sorted(map_.named() - classes)]
    mentioned = {area for areas in map_.sources.values() for area in areas}.union(*PLUGIN_AREAS.values())
    return problems + [f"[areas] {area}: no source file leads here" for area in map_.areas if area not in mentioned]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--diff", metavar="A..B")
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--github", action="store_true")
    parser.add_argument("--out", metavar="FILE")
    parser.add_argument("--json", action="store_true", help="print the whole choice")
    parser.add_argument("--check-map", action="store_true")
    parser.add_argument("--steps", metavar="FILE")
    options = parser.parse_args()
    if options.check_map:
        problems = check_map()
        for problem in problems:
            print(f"{MAP}: {problem}", file=sys.stderr)
        return 1 if problems else 0
    if options.steps:
        choice = json.loads(pathlib.Path(options.steps).read_text())
        print(f"SELECTED={choice['kind']}")
        for step, needed in choice["steps"].items():
            print(f"RUN_{step.upper()}={int(needed)}")
        return 0

    full, counter = "asked for" if options.full else None, None
    if options.github:
        event = os.environ["GITHUB_EVENT_NAME"]
        if event == "pull_request":
            counter = lambda: run_of_the_day(github_api, int(os.environ["GITHUB_RUN_ID"]))
        else:
            full = "started by hand" if event == "workflow_dispatch" else "a commit of the main branch"
    choice = select(options.diff, options.github, full, counter)
    if options.github and os.environ["GITHUB_EVENT_NAME"] == "workflow_dispatch":
        choice["by_files"] = None  # the last commit is not the whole branch
    if options.out:
        pathlib.Path(options.out).write_text(json.dumps(choice, indent=1))
    print(json.dumps(choice, indent=1) if options.json else summary(choice))
    if options.github:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as file:
            file.write(summary(choice) + "\n")
        with open(os.environ["GITHUB_OUTPUT"], "a") as file:
            file.writelines(f"{step}={'true' if needed else 'false'}\n" for step, needed in choice["steps"].items())
    return 0


if __name__ == "__main__":
    sys.exit(main())
