#!/usr/bin/env python3
"""Tests of select_tests.py: python3 scripts/test_select_tests.py"""
import contextlib
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from unittest import mock

import select_tests

MAP = """
[areas]
find =
    FindTests
tree =
    TreeTests
    TreeE2ETests
csv =
    CSVTests
language =
    LanguageTests
split =
    MarkdownE2ETests
wysiwyg =
    TableTests
e2e =
    ZNotesE2ETests.*
[always]
smoke =
    SmokeTests
[sources]
App/Shared.swift = all
App/Find*.swift = find
App/Tree/* = tree
App/Hooks.swift = e2e
"""


TOML = """[package]
name = "plug"
version = "0.1.0"
description = "Old"
edition = "2021"

[dependencies]
block2 = "0.6"
sdk = { path = "../sdk", version = "0.1.0", features = ["appkit"] }

[profile.release]
codegen-units = 1
"""
LOCK = """version = 4

[[package]]
name = "block2"
version = "0.6.1"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "aa"

[[package]]
name = "plug"
version = "0.1.0"
dependencies = [
 "block2",
 "sdk",
]

[[package]]
name = "sdk"
version = "0.1.0"
"""


def swift(name, base="XCTestCase", body="", tests=True):
    return f"final class {name}: {base} {{\n{body}" + ("    func testA() {}\n" if tests else "") + "}\n"


APP, E2E, CORE = "znotes/Tests/ZNotesAppTests/", "znotes/Tests/ZNotesE2ETests/", "znotes/Tests/ZNotesCoreTests/"
FILES = {
    select_tests.MAP: MAP,
    "znotes/README.md": "x",
    "znotes/Sources/App/Shared.swift": "class Shared {}\n",
    "znotes/Sources/App/FindBar.swift": "final class FindBar {\n}\nprivate struct Hidden {}\nextension Shared {\n}\n",
    "znotes/Sources/App/Tree/Tree.swift": "struct Tree {}\n",
    "znotes/Sources/App/Hooks.swift": "enum Hooks {}\n",
    "znotes/plugins/markdown/src/lib.rs": "",
    "znotes/plugins/csv/src/lib.rs": "",
    "znotes/plugins/csv/Cargo.toml": TOML,
    "znotes/plugins/csv/Cargo.lock": LOCK,
    "znotes/plugins/markdown/Cargo.toml": TOML,
    "znotes/plugins/markdown/emojis/Cargo.toml": TOML,
    "znotes/sdk/rust/znotes-plugin/Cargo.toml": TOML,
    "znotes/Tests/Fixtures/plug/a.c": "",
    CORE + "CoreTests.swift": swift("CoreTests"),
    APP + "FindTests.swift": swift("FindTests"),
    APP + "TreeTests.swift": swift("TreeTests", "BaseCase"),
    APP + "LanguageTests.swift": swift("LanguageTests"),
    APP + "TableTests.swift": swift("TableTests", "BaseCase"),
    APP + "CSVTests.swift": swift("CSVTests"),
    APP + "SmokeTests.swift": swift("SmokeTests", body="    let hidden = Hidden()\n"),
    APP + "OtherTests.swift": swift("OtherTests", body="    // Tree\n    let bar = FindBar()\n"),
    APP + "BaseCase.swift": "class BaseCase: XCTestCase {\n    let helper = Helper()\n}\n",
    APP + "Helper.swift": "struct Helper {\n}\n",
    E2E + "TreeE2ETests.swift": swift("TreeE2ETests"),
    E2E + "MarkdownE2ETests.swift": swift("MarkdownE2ETests", body='    let plugin = "Fixtures/plug/a.c"\n'),
}
FILES[select_tests.MAP] = MAP.replace("tree =\n", "tree =\n    OtherTests\n", 1).replace("find =\n    FindTests", "find =\n    FindTests", 1)
ALWAYS = {"CoreTests", "SmokeTests"}


class Tree:
    def __init__(self, files):
        self.files, self.paths = files, set(files)

    def load(self, paths):
        pass

    def read(self, path):
        return self.files.get(path)


def choose(changes, base=FILES):
    """`changes`: path -> new text, None for a deleted file."""
    after = {path: text for path, text in {**base, **changes}.items() if text is not None}
    new = Tree(after)
    return select_tests.choose(sorted(changes), Tree(base), new, select_tests.Tests(new))


def names(choice):
    return {test.split(".")[1] for test in choice["classes"]}


class Sets(unittest.TestCase):
    def assert_full(self, changes, reason, base=FILES):
        with self.assertRaisesRegex(select_tests.Unsure, reason):
            choose(changes, base)

    def test_everything(self):
        for path in (".github/workflows/znotes.yml", "scripts/early_intel.py", "znotes/scripts/ci.sh", "znotes/scripts/csv.sh", "znotes/Makefile",
                     "znotes/plugins/csv/Cargo.toml", "znotes/plugins/csv/Cargo.lock", "znotes/plugins/csv/build.rs", "znotes/plugins/csv/build.sh",
                     "znotes/scripts/select_tests.py", "znotes/scripts/test_bench_actions.py",
                     "znotes/Package.swift", "znotes/Package.resolved", "znotes/plugins/markdown/Cargo.lock",
                     "znotes/plugins/markdown/emojis/Cargo.toml", "znotes/plugins/markdown/build.rs",
                     "znotes/plugins/markdown/build.sh", "znotes/Resources/Info.plist", "znotes/Resources/znotes.entitlements",
                     "znotes/plugins/markdown/diagram.entitlements", "znotes/THIRD_PARTY_LICENSES.txt",
                     "znotes/Sources/ZNotesPluginABI/abi.c", "znotes/Sources/ZNotesPluginKit/Kit.swift", "znotes/sdk/rust/README.md"):
            with self.subTest(path=path):
                self.assert_full({path: "new", "znotes/README.md": "new"}, "CI, build")

    def test_shared_files_of_the_app(self):
        self.assert_full({"znotes/Sources/App/Shared.swift": "", "znotes/Sources/App/FindBar.swift": ""}, "shared by the whole app")

    def test_unknown(self):
        self.assert_full({"znotes/Sources/App/New.swift": ""}, "without a row")
        self.assert_full({"znotes/Resources/AppIcon.icns": ""}, "without a rule")
        self.assert_full({"znotes/new/a.txt": ""}, "without a rule")
        self.assert_full({"LICENSE": ""}, "without a rule")
        self.assert_full({"znotes/Tests/a.txt": ""}, "without a rule")
        self.assert_full({}, "no changed files")

    def test_app(self):
        choice = choose({"znotes/Sources/App/FindBar.swift": "final class FindBar {}\n"})
        self.assertEqual((choice["kind"], choice["areas"], choice["repeat"]), ("app", ["find"], False))
        # OtherTests names FindBar, and nobody asks for the tree.
        self.assertEqual(names(choice), ALWAYS | {"FindTests", "OtherTests"})
        self.assertEqual(choice["steps"], {"tests": True, "sdk": False, "markdown": False, "csv": False, "bundle": True})

    def test_comments_and_private_types_are_no_mention(self):
        self.assertEqual(names(choose({"znotes/Sources/App/Tree/Tree.swift": "struct Tree { }\n"})),
                         ALWAYS | {"TreeTests", "TreeE2ETests", "OtherTests"})
        source = select_tests.Source(FILES["znotes/Sources/App/FindBar.swift"])
        self.assertEqual(source.types, {"FindBar"})
        self.assertNotIn("Tree", select_tests.Source(FILES[APP + "OtherTests.swift"]).words)

    def test_type_that_was_removed(self):
        self.assertIn("OtherTests", names(choose({"znotes/Sources/App/FindBar.swift": "struct Bar {}\n"})))

    def test_moved_and_deleted_sources(self):
        moved = {"znotes/Sources/App/FindBar.swift": None, "znotes/Sources/App/Tree/FindBar.swift": "final class FindBar {}\n"}
        self.assertEqual(choose(moved)["areas"], ["find", "tree"])
        self.assertEqual(choose({"znotes/Sources/App/FindBar.swift": None})["areas"], ["find"])
        # Its row went away together with the file.
        without = FILES[select_tests.MAP].replace("App/Find*.swift = find\n", "")
        self.assertEqual(choose({"znotes/Sources/App/FindBar.swift": None, select_tests.MAP: without})["areas"], ["find"])

    def test_all_end_to_end_tests(self):
        self.assertEqual(names(choose({"znotes/Sources/App/Hooks.swift": ""})), ALWAYS | {"TreeE2ETests", "MarkdownE2ETests"})

    def test_markdown_and_languages(self):
        for path, checks in (("znotes/plugins/markdown/src/lib.rs", True), ("znotes/plugins/markdown/tests/guide.txt", True),
                             ("znotes/plugins/lang-es/strings.json", False), ("znotes/scripts/l10n-values.json", False),
                             ("znotes/scripts/l10n-exceptions.txt", False)):
            with self.subTest(path=path):
                choice = choose({path: "new"})
                self.assertEqual(choice["kind"], "markdown")
                self.assertEqual(names(choice), ALWAYS | {"LanguageTests", "MarkdownE2ETests", "TableTests"})
                self.assertEqual(choice["steps"], {"tests": True, "sdk": False, "markdown": checks, "csv": False, "bundle": True})

    def test_csv(self):
        for path in ("src/lib.rs", "src/table/view.rs", "plugin.json", "THIRD_PARTY_LICENSES.txt"):
            with self.subTest(path=path):
                choice = choose({"znotes/plugins/csv/" + path: "new"})
                self.assertEqual((choice["kind"], choice["areas"], choice["repeat"]), ("csv", ["csv", "language"], False))
                self.assertEqual(names(choice), ALWAYS | {"CSVTests", "LanguageTests"})
                self.assertEqual(choice["steps"], {"tests": True, "sdk": False, "markdown": False, "csv": True, "bundle": True})

    def test_csv_with_other_changes(self):
        csv = {"znotes/plugins/csv/src/lib.rs": "x"}
        tests = choose({**csv, APP + "FindTests.swift": swift("FindTests", body="    // new\n")})
        self.assertEqual((tests["kind"], tests["repeat"]), ("csv", False))
        self.assertEqual(names(tests), ALWAYS | {"CSVTests", "LanguageTests", "FindTests"})
        markdown = choose({**csv, "znotes/plugins/markdown/src/lib.rs": "x"})
        self.assertEqual(names(markdown), ALWAYS | {"CSVTests", "LanguageTests", "MarkdownE2ETests", "TableTests"})
        self.assertTrue(markdown["steps"]["markdown"] and markdown["steps"]["csv"])
        app = choose({**csv, "znotes/Sources/App/FindBar.swift": ""})
        self.assertEqual((app["kind"], app["steps"]["csv"]), ("app", True))
        self.assertEqual(names(app), ALWAYS | {"CSVTests", "LanguageTests", "FindTests", "OtherTests"})
        self.assert_full({**csv, "znotes/plugins/csv/Cargo.lock": "x"}, "CI, build")

    @unittest.skipIf(sys.version_info < (3, 11), "no tomllib: everything runs")
    def test_version_of_a_plugin(self):
        toml, lock = "znotes/plugins/csv/Cargo.toml", "znotes/plugins/csv/Cargo.lock"
        version = {toml: TOML.replace('"0.1.0"\ndesc', '"0.2.0"\ndesc'),
                   lock: LOCK.replace('"plug"\nversion = "0.1.0"', '"plug"\nversion = "0.2.0"')}
        described = {toml: TOML.replace("Old", "New")}
        for changes in (version, described, {toml: version[toml].replace("Old", "New"), lock: version[lock]},
                        {**version, "znotes/plugins/csv/src/lib.rs": "x", "znotes/plugins/csv/plugin.json": "x"}):
            with self.subTest(changes=changes):
                choice = choose(changes)
                self.assertEqual((choice["kind"], names(choice)), ("csv", ALWAYS | {"CSVTests", "LanguageTests"}))
                self.assertTrue(choice["steps"]["csv"])
        markdown = choose({"znotes/plugins/markdown/Cargo.toml": version[toml]})
        self.assertEqual((markdown["kind"], markdown["steps"]["markdown"]), ("markdown", True))
        app = choose({**version, "znotes/Sources/App/FindBar.swift": ""})
        self.assertEqual((app["kind"], app["areas"]), ("app", ["csv", "find", "language"]))
        # Something else that needs everything still does.
        self.assert_full({**version, "znotes/plugins/csv/build.sh": "x"}, "CI, build")

        for file, old, new in ((toml, 'block2 = "0.6"', 'block2 = "0.7"'), (toml, '"../sdk", version = "0.1.0"', '"../sdk", version = "0.2.0"'),
                               (toml, "appkit", "web"), (toml, "2021", "2024"), (toml, "units = 1", "units = 2"),
                               (toml, "units = 1", "units = true"), (toml, 'name = "plug"', 'name = "other"'),
                               (toml, 'version = "0.2.0"\n', ""), (toml, 'version = "0.2.0"', "version.workspace = true"),
                               (toml, "[package]", "[package"), (toml, "[package]", "[project]"), (toml, version[toml], ""),
                               (lock, '"0.6.1"', '"0.6.2"'), (lock, '"sdk"\nversion = "0.1.0"', '"sdk"\nversion = "0.2.0"'),
                               (lock, '"aa"', '"bb"'), (lock, "version = 4", "version = 5"), (lock, ' "sdk",\n', ""),
                               (lock, '"0.2.0"', '"0.2.0'), (lock, version[lock], ""), (lock, "[[package]]", "<<<<<<< HEAD\n[[package]]"),
                               (lock, 'name = "plug"', 'name = "other"')):
            with self.subTest(file=file, new=new):
                self.assertIn(old, version[file])
                self.assert_full({**version, file: version[file].replace(old, new)}, "CI, build")
        self.assert_full({**version, lock: None}, "CI, build")
        self.assert_full(version, "CI, build", {**FILES, lock: "broken"})
        self.assert_full(version, "CI, build", {path: text for path, text in FILES.items() if path not in version})
        for path in ("znotes/plugins/markdown/emojis/Cargo.toml", "znotes/sdk/rust/znotes-plugin/Cargo.toml"):
            self.assert_full({path: version[toml]}, "CI, build")
        with mock.patch.dict("sys.modules", tomllib=None):  # Python 3.9
            self.assert_full(version, "CI, build")

    def test_app_with_markdown_and_tests(self):
        choice = choose({"znotes/Sources/App/FindBar.swift": "", "znotes/plugins/markdown/src/lib.rs": "x",
                         E2E + "TreeE2ETests.swift": swift("TreeE2ETests", body="    // new\n")})
        self.assertEqual((choice["kind"], choice["repeat"]), ("app", False))
        self.assertTrue(choice["steps"]["markdown"])
        self.assertEqual(names(choice) - ALWAYS,
                         {"FindTests", "OtherTests", "LanguageTests", "MarkdownE2ETests", "TableTests", "TreeE2ETests"})

    def test_only_tests(self):
        choice = choose({APP + "FindTests.swift": swift("FindTests", body="    // new\n"), "znotes/README.md": "new"})
        self.assertEqual((choice["kind"], choice["repeat"], names(choice)), ("tests", True, {"FindTests"}))
        self.assertEqual(choice["steps"], {"tests": True, "sdk": False, "markdown": False, "csv": False, "bundle": False})
        self.assertEqual(names(choose({CORE + "CoreTests.swift": swift("CoreTests")})), {"CoreTests"})

    def test_shared_test_files(self):
        for path, expected in ((APP + "Helper.swift", {"TreeTests", "TableTests"}), (APP + "BaseCase.swift", {"TreeTests", "TableTests"}),
                               ("znotes/Tests/Fixtures/plug/a.c", {"MarkdownE2ETests"})):
            with self.subTest(path=path):
                choice = choose({path: FILES[path] + "\n"})
                self.assertEqual((choice["kind"], names(choice)), ("tests", expected))
        self.assert_full({APP + "Unused.swift": "struct Unused {}\n"}, "no class uses")
        self.assert_full({"znotes/Tests/Fixtures/new/a.c": ""}, "no class uses")

    def test_data_of_a_test_class(self):
        data = "    static let html = 1\n"
        base = {**FILES, APP + "FindTests.swift": swift("FindTests", body=data),
                APP + "TableTests.swift": swift("TableTests", "BaseCase", "    func testB() { use(FindTests.html) }\n"),
                APP + "LanguageTests.swift": swift("LanguageTests", body="    // FindTests.html\n"),
                APP + "TreeTests.swift": swift("TreeTests", "FindTests")}
        for body, expected in ((data.replace("1", "2"), {"FindTests", "TableTests", "TreeTests"}),
                               (data + "    func testOne() { a() }\n", {"FindTests"}),
                               (data + "    @MainActor func testTwo() async {\n        if a {\n        }\n    }\n", {"FindTests"}),
                               (data + "    func testOne() { a() }\n    static let big = 1\n", {"FindTests", "TableTests", "TreeTests"})):
            with self.subTest(body=body):
                self.assertEqual(names(choose({APP + "FindTests.swift": swift("FindTests", body=body)}, base)), expected)

    def test_members_of_an_extension(self):
        """Generic names, such as `rows`, count only for subclasses of the class that got them."""
        base = {**FILES, APP + "TreeTests.swift": swift("TreeTests", "BaseCase", "    let a = rows()\n"),
                APP + "LanguageTests.swift": swift("LanguageTests", body="    let rows = 1\n"),
                APP + "Rows.swift": "extension BaseCase {\n    func rows() -> Int { 1 }\n    private func own() {}\n}\n"}
        self.assertEqual(names(choose({APP + "Rows.swift": base[APP + "Rows.swift"] + "\n"}, base)), {"TreeTests"})

    def test_deleted_and_renamed_tests(self):
        choice = choose({E2E + "TreeE2ETests.swift": None, select_tests.MAP: FILES[select_tests.MAP].replace("    TreeE2ETests\n", "")})
        self.assertFalse(choice["repeat"])
        self.assertLessEqual(ALWAYS, names(choice))
        renamed = choose({APP + "FindTests.swift": None, APP + "Find2Tests.swift": swift("FindTests")})
        self.assertEqual((renamed["kind"], names(renamed)), ("tests", {"FindTests"}))

    def test_new_class(self):
        new = {APP + "NewTests.swift": swift("NewTests")}
        self.assert_full(new, "without an area.*NewTests")
        added = FILES[select_tests.MAP].replace("find =\n", "find =\n    NewTests\n", 1)
        choice = choose({**new, select_tests.MAP: added})
        # The rest of the area does not run because of the new class.
        self.assertEqual((choice["kind"], names(choice)), ("tests", {"NewTests"}))
        # Already in main without an area: it runs with every change, and the summary says so.
        later = choose({"znotes/Sources/App/Tree/Tree.swift": ""}, {**FILES, **new})
        self.assertIn("NewTests", names(later))
        self.assertIn("NewTests", later["warnings"][0])

    def test_new_class_of_a_target_without_windows_needs_no_area(self):
        self.assertEqual(names(choose({CORE + "NewTests.swift": swift("NewTests")})), {"NewTests"})

    def test_new_source_with_its_row(self):
        choice = choose({"znotes/Sources/App/New.swift": "", select_tests.MAP: FILES[select_tests.MAP] + "App/New.swift = tree\n"})
        self.assertEqual((choice["kind"], choice["areas"]), ("app", ["tree"]))

    def test_only_the_map(self):
        text = FILES[select_tests.MAP]
        moved = choose({select_tests.MAP: text.replace("    LanguageTests\n", "", 1).replace("find =\n", "find =\n    LanguageTests\n", 1)})
        self.assertEqual((moved["kind"], moved["areas"], moved["repeat"]), ("map", ["find", "language"], False))
        self.assertEqual(names(moved), ALWAYS | {"FindTests", "LanguageTests"})
        row = choose({select_tests.MAP: text.replace("App/Tree/* = tree", "App/Tree/* = find")})
        self.assertEqual(row["areas"], ["find", "tree"])
        self.assertEqual(names(row), ALWAYS | {"FindTests", "TreeTests", "TreeE2ETests", "OtherTests"})
        comment = choose({select_tests.MAP: text + "# a comment\n"})
        self.assertEqual((comment["areas"], names(comment)), ([], ALWAYS))

    def test_order_of_the_rows(self):
        text = FILES[select_tests.MAP].replace("App/Tree/* = tree\n", "App/Tree/* = tree\nApp/*/Tree.swift = find\n")
        base = {**FILES, select_tests.MAP: text}
        swapped = text.replace("App/Tree/* = tree\nApp/*/Tree.swift = find\n", "App/*/Tree.swift = find\nApp/Tree/* = tree\n")
        self.assertEqual(choose({select_tests.MAP: swapped}, base)["areas"], ["find", "tree"])

    def test_map_with_the_app_uses_both_versions(self):
        changes = {"znotes/Sources/App/FindBar.swift": "",
                   select_tests.MAP: FILES[select_tests.MAP].replace("App/Find*.swift = find", "App/Find*.swift = tree")}
        self.assertEqual(choose(changes)["areas"], ["find", "tree"])
        changes[select_tests.MAP] = FILES[select_tests.MAP].replace("App/Find*.swift = find\n", "")
        self.assert_full(changes, "without a row")

    def test_map_that_cannot_be_read(self):
        text = FILES[select_tests.MAP]
        for broken in ("", "find\n", text.replace("[always]", "[often]"), text + "App/A.swift = nowhere\n", text + "App/A.swift =\n",
                       text + "App/Hooks.swift = tree\n"):
            with self.subTest(broken=broken[-40:]):
                self.assert_full({select_tests.MAP: broken}, "cannot be read")
        self.assert_full({select_tests.MAP: None}, "no znotes/scripts/test-map.ini")
        self.assert_full({select_tests.MAP: text}, "is new", {path: text for path, text in FILES.items() if path != select_tests.MAP})

    def test_only_documentation(self):
        for path in ("README.md", "znotes/README.md", "znotes/docs/plugins/api.md", "znotes/scripts/bench-actions.py",
                     "znotes/scripts/measure.sh", "znotes/scripts/measure-typing.py"):
            with self.subTest(path=path):
                choice = choose({path: "new"})
                self.assertEqual((choice["kind"], choice["classes"], choice["filter"]), ("docs", [], None))
                self.assertFalse(any(choice["steps"].values()))

    def test_filter(self):
        expression = choose({"znotes/Sources/App/FindBar.swift": ""})["filter"]
        for test in ("ZNotesCoreTests.CoreTests/testA", "ZNotesCoreTests.NotSeenTests/testA", "ZNotesAppTests.FindTests/testA"):
            self.assertRegex(test, expression)
        for test in ("ZNotesAppTests.FindTests2/testA", "ZNotesAppTests.TreeTests/testA", "ZNotesE2ETests.TreeE2ETests/testA"):
            self.assertNotRegex(test, expression)


class Counter(unittest.TestCase):
    """The number of the run of the day and what it changes."""

    def setUp(self):
        self.runs = [{"run_number": number, "event": "pull_request"} for number in (101, 103, 104, 106, 107)]
        self.queries = []

    def api(self, path, **query):
        if path == "/actions/runs/7":
            return {"run_number": self.own, "created_at": "2026-12-28T23:59:59Z", "run_attempt": self.attempt}
        self.assertEqual(path, "/actions/workflows/znotes.yml/runs")
        self.assertEqual((query["event"], query["created"]), ("pull_request", "2026-12-28"))
        self.queries.append(query["page"])
        start = (query["page"] - 1) * query["per_page"]
        return {"workflow_runs": sorted(self.runs, key=lambda run: -run["run_number"])[start:start + query["per_page"]]}

    def number(self, own, attempt=1):
        self.own, self.attempt = own, attempt
        return select_tests.run_of_the_day(self.api, 7, lambda _: None)

    def test_runs_of_main_between(self):
        # 102 and 105 belong to main: GitHub leaves them out of the list.
        self.assertEqual([self.number(own) for own in (104, 106, 107)], [3, 4, 5])

    def test_another_attempt(self):
        self.assertEqual(self.number(106, attempt=1), 4)
        self.runs += [{"run_number": 110}]
        self.assertEqual(self.number(106, attempt=2), 4)

    def test_more_than_a_page(self):
        self.runs = [{"run_number": number} for number in range(1, 251)]
        self.assertEqual(self.number(204), 204)
        self.assertEqual(self.queries, [1, 2, 3])
        self.runs = [{"run_number": number} for number in range(1, 1200)]
        with self.assertRaisesRegex(RuntimeError, "too many"):
            self.number(1100)

    def test_own_run_is_not_in_the_list(self):
        with self.assertRaisesRegex(RuntimeError, "not in the list"):
            self.number(105)
        self.assertEqual(self.queries, [1, 1, 1])

    def select(self, changes, number):
        after = {**FILES, **changes}
        old, new = Tree(FILES), Tree(after)

        def counter():
            if isinstance(number, Exception):
                raise number
            return number
        with mock.patch.object(select_tests, "Commit", return_value=old), \
                mock.patch.object(select_tests, "WorkingTree", return_value=new), \
                mock.patch.object(select_tests, "git", return_value="merge one two"), \
                mock.patch.object(select_tests, "changed_files", return_value=sorted(changes)):
            old.name = "x"
            return select_tests.select(github=True, counter=counter)

    def test_every_fourth(self):
        app = {"znotes/Sources/App/FindBar.swift": "final class FindBar {}\n"}
        self.assertEqual([self.select(app, number)["kind"] for number in (3, 4, 5, 8)], ["app", "full", "app", "full"])
        extended = self.select(app, 4)
        self.assertEqual({name.split(".")[1] for name in extended["by_files"]}, ALWAYS | {"FindTests", "OtherTests"})
        self.assertIsNone(extended["filter"])
        self.assertTrue(all(extended["steps"].values()))
        text = select_tests.summary(extended)
        for part in ("every 4th run", "FindBar.swift", "today (UTC): 4", "by files it would be 4", "make ci"):
            self.assertIn(part, text)

    def test_other_changes_keep_their_set(self):
        for changes, kind in (({"znotes/plugins/markdown/src/lib.rs": "x"}, "markdown"),
                              ({"znotes/plugins/csv/src/lib.rs": "x"}, "csv"), ({"znotes/README.md": ""}, "docs"),
                              ({APP + "FindTests.swift": swift("FindTests")}, "tests"),
                              ({select_tests.MAP: FILES[select_tests.MAP] + "\n"}, "map"), ({"znotes/Makefile": ""}, "full")):
            for number in (4, OSError("no network")):
                with self.subTest(kind=kind, number=number):
                    choice = self.select(changes, number)
                    self.assertEqual(choice["kind"], kind)
                    self.assertIn("today (UTC): 4" if number == 4 else "GitHub gave no answer", select_tests.summary(choice))

    def test_no_answer(self):
        for error in (OSError("no network"), urllib.error.HTTPError("x", 403, "Forbidden", None, None), KeyError("created_at"),
                      RuntimeError("this run is not in the list")):
            choice = self.select({"znotes/Sources/App/FindBar.swift": ""}, error)
            self.assertEqual(choice["kind"], "full")
            self.assertIn("number of the run is unknown", select_tests.summary(choice))

    def test_mistake_in_the_script(self):
        with mock.patch.object(select_tests, "choose", side_effect=ZeroDivisionError("oops")):
            choice = self.select({"znotes/README.md": ""}, 1)
        self.assertEqual(choice["kind"], "full")
        self.assertIn("ZeroDivisionError", choice["reason"])


class Git(unittest.TestCase):
    """A real repository."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        patch = mock.patch.object(select_tests, "ROOT", self.root)
        patch.start()
        self.addCleanup(patch.stop)
        self.git("init", "-q", "-b", "main")
        for path, text in FILES.items():
            self.write(path, text)
        self.commit("base")
        self.git("update-ref", "refs/remotes/origin/main", "main")
        self.git("checkout", "-q", "-b", "work")

    def git(self, *arguments):
        environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                        "-c", "core.hooksPath=/dev/null", *arguments], cwd=self.root, check=True, capture_output=True, env=environment)

    def write(self, path, text):
        (self.root / path).parent.mkdir(parents=True, exist_ok=True)
        (self.root / path).write_text(text)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def test_working_tree(self):
        self.write("znotes/Sources/App/FindBar.swift", "final class FindBar {}\n")
        self.commit("find")
        self.git("mv", "znotes/Sources/App/Tree/Tree.swift", "znotes/Sources/App/Tree/Oak.swift")
        self.write("znotes/plugins/lang-es/with space.json", "new and not added")
        choice = select_tests.select()
        self.assertEqual(choice["kind"], "app")
        self.assertEqual(choice["areas"], ["find", "language", "split", "tree", "wysiwyg"])

    def test_moved_out_of_the_app(self):
        """A rename shows only the new path, if git is asked for renames."""
        self.git("mv", "znotes/Sources/App/FindBar.swift", "znotes/docs.swift")
        self.write("znotes/docs/a.md", "x")
        self.commit("move")
        self.assertIn("znotes/Sources/App/FindBar.swift", select_tests.changed_files("main", "work"))

    def test_range(self):
        self.write("znotes/README.md", "new")
        self.commit("docs")
        self.assertEqual(select_tests.select("main..work")["kind"], "docs")
        self.assertEqual(select_tests.select("main..nowhere")["kind"], "full")

    def test_merge_commit_of_a_pull_request(self):
        self.write("znotes/plugins/markdown/src/lib.rs", "new")
        self.commit("markdown")
        self.git("checkout", "-q", "main")
        self.write("znotes/Makefile", "of somebody else")
        self.commit("main went on")
        self.git("merge", "-q", "--no-ff", "-m", "merge", "work")
        self.assertEqual(select_tests.select(github=True)["files"], ["znotes/plugins/markdown/src/lib.rs"])
        main = select_tests.select(github=True, full="a commit of the main branch")
        self.assertEqual(main["kind"], "full")
        self.assertIn("ZNotesAppTests.TableTests", main["by_files"])
        self.assertNotIn("ZNotesAppTests.FindTests", main["by_files"])

    def test_errors(self):
        self.assertIn("not a merge", select_tests.select(github=True)["reason"])
        self.git("update-ref", "-d", "refs/remotes/origin/main")
        choice = select_tests.select()
        self.assertEqual(choice["kind"], "full")
        self.assertIn("git merge-base failed", choice["reason"])

    def test_check_of_the_map(self):
        self.assertEqual(select_tests.check_map(), [])
        self.write(select_tests.MAP, FILES[select_tests.MAP].replace("    FindTests\n", "    FindTests\n    GoneTests\n")
                   + "App/Gone.swift = tree\nApp/FindBar.swift = find\n")
        problems = "\n".join(select_tests.check_map())
        for part in ("GoneTests", "App/Gone.swift", "App/FindBar.swift"):
            self.assertIn(part, problems)


class Output(unittest.TestCase):
    def run_main(self, *arguments, **environment):
        output = io.StringIO()
        with mock.patch("sys.argv", ["select_tests.py", *arguments]), mock.patch.dict(os.environ, environment), \
                contextlib.redirect_stdout(output):
            self.assertEqual(select_tests.main(), 0)
        return output.getvalue()

    def test_github_and_steps(self):
        choice = choose({"znotes/plugins/markdown/src/lib.rs": "x"})
        with tempfile.TemporaryDirectory() as temp:
            files = {name: f"{temp}/{name}" for name in ("out", "GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY")}
            for event, full in (("pull_request", None), ("push", "a commit of the main branch"), ("workflow_dispatch", "started by hand")):
                with mock.patch.object(select_tests, "select", return_value=dict(choice, by_files=["a"])) as select:
                    self.run_main("--github", "--out", files["out"], GITHUB_EVENT_NAME=event, GITHUB_OUTPUT=files["GITHUB_OUTPUT"],
                                  GITHUB_STEP_SUMMARY=files["GITHUB_STEP_SUMMARY"])
                self.assertEqual(select.call_args.args[2], full)
                self.assertEqual(select.call_args.args[3] is not None, event == "pull_request")
                written = json.loads(pathlib.Path(files["out"]).read_text())
                self.assertEqual(written["by_files"], None if event == "workflow_dispatch" else ["a"])
            self.assertIn("tests=true\nsdk=false\nmarkdown=true\ncsv=false\nbundle=true\n", pathlib.Path(files["GITHUB_OUTPUT"]).read_text())
            self.assertIn("Skipped: checks of the Rust SDK", pathlib.Path(files["GITHUB_STEP_SUMMARY"]).read_text())
            self.assertEqual(self.run_main("--steps", files["out"]),
                             "SELECTED=markdown\nRUN_TESTS=1\nRUN_SDK=0\nRUN_MARKDOWN=1\nRUN_CSV=0\nRUN_BUNDLE=1\n")

    def test_names_of_files_are_not_markdown(self):
        choice = select_tests.everything("x", ["a`<img src=x>\n# b"], None)
        self.assertIn("`a??img src=x>?? b`".replace(">", "?"), select_tests.summary(choice))


class Workflow(unittest.TestCase):
    text = (pathlib.Path(__file__).resolve().parents[2] / ".github/workflows/znotes.yml").read_text()

    def test_steps(self):
        self.assertIn("fetch-depth: 2", self.text)
        self.assertIn('scripts/select_tests.py --github --out "$RUNNER_TEMP/selection.json"', self.text)
        self.assertIn("ZNOTES_TEST_SELECTION: ${{ runner.temp }}/selection.json", self.text)
        self.assertIn("github.event_name == 'pull_request' && '--changed'", self.text)
        self.assertRegex(self.text, r"permissions: &permissions\n      actions: read\n      contents: read\n")
        # A misspelt output is empty, and its step would never run.
        steps = select_tests.result("docs", "", [], set(), None)["steps"]
        self.assertLessEqual(set(re.findall(r"steps\.select\.outputs\.(\w+)", self.text)), set(steps))


class Repository(unittest.TestCase):
    """The map and the scripts as they are."""

    def test_every_class_has_an_area(self):
        tests = select_tests.Tests(select_tests.WorkingTree())
        known = select_tests.Map((select_tests.ROOT / select_tests.MAP).read_text(encoding="utf-8")).named()
        self.assertEqual([test for test in tests.classes
                          if test.split(".")[0] in select_tests.WINDOWED and test.split(".")[1] not in known], [])

    def test_ci_uses_every_step(self):
        text = (select_tests.ROOT / "znotes/scripts/ci.sh").read_text()
        for step in select_tests.result("docs", "", [], set(), None)["steps"]:
            self.assertRegex(text, rf'"\$RUN_{step.upper()}" = [01]')


if __name__ == "__main__":
    unittest.main()
