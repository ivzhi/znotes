#!/usr/bin/env python3
"""Tests of l10n.py: python3 scripts/test_l10n.py"""
import json
import plistlib
import tempfile
import unittest
from pathlib import Path

import l10n


def run(code: str, exceptions=(), path="A.swift") -> tuple[list[str], list[l10n.Label]]:
    checker = l10n.Checker(list(exceptions))
    checker.file(path, code)
    checker.finish()
    return checker.problems, checker.labels


class Calls(unittest.TestCase):
    def clean(self, code: str) -> list[l10n.Label]:
        problems, labels = run(code)
        self.assertEqual(problems, [])
        return labels

    def fails(self, code: str, *parts: str) -> None:
        problems, _ = run(code)
        self.assertEqual(len(problems), 1, problems)
        for part in ("A.swift:", *parts):
            self.assertIn(part, problems[0])

    def test_reads_texts_and_values(self):
        label, = self.clean('x.title = L("Файл \\(a.b(1, "x")) из \\(n)", "\\(n) files,\\n \\(a.b(1, "x")) \\u{41}{n}")')
        self.assertEqual(label.en, "{0} files,\n {1} A{n}")
        self.assertEqual(label.ru, "Файл {1} из {0}")

    def test_reads_long_strings_comments_and_raw_strings(self):
        label, = self.clean('/* L( /* " */ */ // L("а")\nlet s = L("""\n    раз\n      два \\\n    три\n    """, #"a\\d"#)')
        self.assertEqual((label.ru, label.en), ("раз\n  два три", "a\\d"))

    def test_reads_context_note_and_stored_messages(self):
        labels = self.clean('L("Вставка", "Paste", context: "undo", note: "a step")\nL("Вставить", "Paste")\n'
                            'LMessage("Сбой", "Failure")\nLMessage(verbatim: text)')
        self.assertEqual([l.key for l in labels], ["@undo:Paste", "Paste", "Failure"])
        self.assertEqual(labels[0].note, "a step")

    def test_reads_forms(self):
        label, = self.clean('LPlural(n, ru: [\n .one: "\\(n) файл",\n .few: "\\(n) файла",\n .many: "\\(n) файлов",\n],'
                            ' en: [.one: "\\(n) file", .other: "\\(n) files"])')
        self.assertEqual(label.key, "{0} files")
        self.assertEqual(label.ru["few"], "{0} файла")

    def test_unreadable_call(self):
        self.fails('let s = L(ru, "a")', "A.swift:1", "cannot read")
        self.fails('\nlet s = L("one")', "A.swift:2", "cannot read")
        self.fails('L("а", "a", context: c)', "context")

    def test_bad_texts(self):
        self.fails('L("", "a")', "ru: the text is empty")
        self.fails('L("а", " ")', "en: the text is empty")
        self.fails('L("а", "aя")', "Russian letters")
        self.fails('L("а \\(x)", "a \\(y)")', "values differ")
        self.fails('L("а \\(x)", "a")', "values differ")
        self.fails('L("а {0}", "a")', "number in braces")

    def test_missing_and_unused_forms(self):
        en = 'en: [.one: "a", .other: "b"]'
        self.fails(f'LPlural(n, ru: [.one: "а", .many: "б"], {en})', "ru: no form few")
        self.fails('LPlural(n, ru: [.one: "а", .few: "б", .many: "в"], en: [.other: "b"])', "en: no form one")
        self.fails(f'LPlural(n, ru: [.one: "а", .few: "б", .many: "в", .two: "г"], {en})', "ru: the form two")

    def test_one_english_text_with_two_russian(self):
        self.fails('L("Вставка", "Paste")\nL("Вставить", "Paste")', "A.swift:2", "A.swift:1", "context")


class Bypasses(unittest.TestCase):
    def fails(self, code: str, text: str) -> None:
        problems, _ = run(code)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn(f"bypasses L: “{text}”", problems[0])

    def clean(self, code: str) -> None:
        self.assertEqual(run(code)[0], [])

    def test_russian_text_anywhere(self):
        self.fails('let s = "Привет"', "Привет")
        self.fails('f("[x] \\(a) сбой")', "[x] {0} сбой")
        self.fails('L("а \\(x)", "a \\(x)"); g("б")', "б")

    def test_visible_places(self):
        self.fails('b.toolTip = "Close"', "Close")
        self.fails('a.messageText = ok ? L("Да", "Yes") : "No way"', "No way")
        self.fails('a.title =\n    "Close"', "Close")
        self.fails('NSButton(title: "Close", target: nil, action: nil)', "Close")
        self.fails('NSTextField(labelWithString: "Size \\(n)")', "Size {0}")
        self.fails('b.setAccessibilityLabel("Close")', "Close")
        self.fails('app.showError("Failed: \\(e)", in: w)', "Failed: {0}")
        self.fails('b.title = name + " (missing)"', " (missing)")

    def test_helpers_of_menus_and_windows(self):
        self.fails('m.addItem(item("Save", "saveDocument:", "s"))', "Save")
        self.fails('item("lowercase", "makeLowerCase:")', "lowercase")
        self.fails('let b = button("▶︎", #selector(findNext(_:)), "Find next (⌘G)")', "Find next (⌘G)")
        self.fails('applyLineOp(lineOps.indent(r, unit: u), "Indent")', "Indent")

    def test_english_text_anywhere(self):
        self.fails('return "Invalid pattern."', "Invalid pattern.")
        self.fails('case .syntax: reason = "Syntax error."', "Syntax error.")
        self.fails('lines.append("Version: \\(v)")', "Version: {0}")
        self.fails('let s = "\\(n) selected"', "{0} selected")
        self.fails('let s = "replacing…"', "replacing…")
        self.fails('let s = "∅ empty"', "∅ empty")

    def test_what_is_not_a_text(self):
        self.clean('NSLog("znotes: not saved: \\(error)")')
        self.clean('let a = ["saveDocument:", "dev.znotes.x", "\\(a):\\(b)", "• \\(p)", "circle.fill", "session"]')
        self.clean('b.toolTip = "\\(name) (⌘\\(key))"')
        self.clean('b.title = names["close"] ?? String(format: "%02d", n)')
        self.clean('b.identifier = "close"\nif a.title == "close" {}')
        self.clean('NSImage(systemSymbolName: "circle.fill", accessibilityDescription: L("Точка", "Dot"))')
        self.clean('// b.toolTip = "Привет"')

    def test_only_the_three_functions_make_texts(self):
        self.assertEqual(len(run("func f(_ t: LText) {}")[0]), 1)
        self.assertEqual(len(run("L10n.text(a, b, in: c)")[0]), 1)

    def test_exceptions(self):
        code = 'b.title = "OK"'
        self.assertEqual(run(code, [("*", "OK")])[0], [])
        self.assertEqual(run(code, [("A.swift", "*")])[0], [])
        problems, _ = run(code, [("B.swift", "OK")])
        self.assertEqual(len(problems), 2, "not allowed here, and the entry is not needed")

    def test_unclosed_string_is_a_problem(self):
        self.assertIn("A.swift:2", run('let a = 1\nlet b = "x')[0][0])


class OwnTexts(unittest.TestCase):
    """`LOwn`: texts an installed translation does not change."""

    def test_only_they_are_allowed_in_some_files(self):
        path, = l10n.OWN_ONLY
        self.assertTrue((l10n.ROOT / path).exists())
        self.assertEqual(run('LOwn("Да", "Yes")', path=path)[0], [])
        for code in ('L("Да", "Yes")', 'LMessage("Да", "Yes")', 'LPlural(n, ru: [.one: "а", .few: "б", .many: "в"], en: [.one: "a", .other: "b"])'):
            problems = run(code, path=path)[0]
            self.assertEqual(len(problems), 1, problems)
            self.assertIn("must be LOwn", problems[0])

    def test_not_in_the_template_and_needed_in_the_languages_of_znotes(self):
        texts = l10n.sections(run('LOwn("Удалить", "Remove")\nLOwn("Отмена", "Cancel")\nL("Отмена", "Cancel")')[1], {})
        self.assertEqual(list(l10n.template(texts)["strings"]["znotes"]), ["Cancel"])
        strings = l10n.with_new_texts("es", {}, texts)
        strings["znotes"]["Cancel"]["text"] = "Cancelar"
        problems = l10n.language_problems("es", strings, texts)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("“Remove”", problems[0])


class Pseudo(unittest.TestCase):
    def test_every_text_is_marked_and_keeps_its_values(self):
        _, labels = run('L("Из \\(a) в \\(b)", "From \\(a) to \\(b)", context: "x")\n'
                        'LPlural(n, ru: [.one: "\\(n) файл", .few: "\\(n) файла", .many: "\\(n) файлов"],'
                        ' en: [.one: "\\(n) file", .other: "\\(n) files"])')
        strings = l10n.pseudo(l10n.sections(labels, {}))["strings"]["znotes"]
        self.assertEqual(strings["@x:From {0} to {1}"]["text"], "⟦From {0} to {1}~~~~⟧")
        self.assertEqual(strings["{0} files"]["forms"], {"one": "⟦{0} file~~~⟧", "other": "⟦{0} files~~~⟧"})


class Template(unittest.TestCase):
    def test_every_text_with_hints_and_nothing_translated(self):
        _, labels = run('L("Нет файла \\(path)", "No file \\(path)")\nL("Выйти", "Quit", note: "a button")\n'
                        'L("Выйти", "Quit")\n'
                        'LPlural(n, ru: [.one: "\\(n) файл", .few: "\\(n) файла", .many: "\\(n) файлов"],'
                        ' en: [.one: "\\(n) file", .other: "\\(n) files"])')
        texts = l10n.sections(labels, {})
        self.assertEqual(l10n.describe(texts, {"znotes": {"No file {0}": ["path of the file"], "{0} files": ["how many"]}}), [])
        strings = l10n.template(texts)["strings"]["znotes"]
        self.assertEqual(list(strings), sorted(strings))
        self.assertEqual(strings["No file {0}"], {"ru": "Нет файла {0}", "en": "No file {0}", "values": {"{0}": "path of the file"}, "text": ""})
        self.assertEqual(strings["Quit"]["note"], "a button")
        self.assertEqual(strings["{0} files"]["forms"], {"one": "", "other": ""})

    def test_every_value_is_explained(self):
        texts = l10n.sections(run('L("\\(a.b) из \\(c)", "\\(a.b) of \\(c)")\nL("а", "a")')[1],
                              {"p": l10n.rust_texts('texts! {\n    A: "Нет: {}", "No: {}";\n}\n', "s.rs", [])})
        table = {"znotes": {"{0} of {1}": ["number", "total"]}, "p": {"No: {}": ["path"]}}
        self.assertEqual(l10n.describe(texts, table), [])
        self.assertEqual(l10n.template(texts)["strings"]["p"]["No: {}"]["values"], {"{}": "path"})
        for bad, part in [({"p": table["p"]}, "what {0}, {1} is in “{0} of {1}”"), ({**table, "p": {"No: {}": [" "]}}, "s.rs"),
                          ({**table, "znotes": {**table["znotes"], "a": ["x"]}}, "no value"),
                          ({**table, "znotes": {**table["znotes"], "gone {0}": ["x"]}}, "no text “gone {0}”")]:
            problems = l10n.describe(texts, bad)
            self.assertEqual(len(problems), 1, problems)
            self.assertIn(part, problems[0])

    def test_texts_of_a_rust_plugin(self):
        problems = []
        source = 'texts! {\n    // note: a mode\n    SPLIT: "Сплит", "Split";\n    B: "\\"б\\"", "b";\n}\n'
        labels = l10n.rust_texts(source, "s.rs", problems)
        self.assertEqual(problems, [])
        self.assertEqual([(l.key, l.ru, l.note) for l in labels], [("Split", "Сплит", "a mode"), ("b", '"б"', None)])
        l10n.rust_texts('texts! {\n    A: concat!("a"), "b";\n}\n', "s.rs", problems)
        self.assertIn("cannot read", problems[0])

    def test_texts_of_a_manifest(self):
        problems = []
        manifest = {"name": "X", "description": {"ru": "О", "en": "A"}, "settings": [{"title": {"en": "T"}}]}
        self.assertEqual([l.key for l in l10n.manifest_texts(manifest, "plugin.json", problems)], ["A"])
        self.assertEqual(len(problems), 1)

    def test_the_repository_is_up_to_date(self):
        texts, problems = l10n.read_texts()
        self.assertEqual(problems + l10n.template_problems(texts), [])
        del texts["dev.znotes.markdown"]["Split"]
        self.assertIn("dev.znotes.markdown: Split", l10n.template_problems(texts)[0])


class Bundled(unittest.TestCase):
    """AC-18: what a language that comes with znotes must have. Every problem names the text and the language."""

    CODE = ('L("Нет файла \\(p)", "No file \\(p)")\nL("Да", "Yes")\n'
            'LPlural(n, ru: [.one: "\\(n) файл", .few: "\\(n) файла", .many: "\\(n) файлов"], en: [.one: "\\(n) file", .other: "\\(n) files"])')

    def setUp(self):
        self.texts = l10n.sections(run(self.CODE)[1], {"p": l10n.rust_texts('texts! {\n    A: "Нет: {}", "No: {}";\n}\n', "s.rs", [])})
        self.strings = l10n.with_new_texts("es", {}, self.texts)
        app = self.strings["znotes"]
        app["No file {0}"]["text"] = "No hay {0}"
        app["Yes"]["text"] = "Sí"
        app["{0} files"]["forms"] = {"one": "{0} archivo", "many": "{0} de archivos", "other": "{0} archivos"}
        self.strings["p"]["No: {}"]["text"] = "No: {}"

    def fails(self, key: str, *parts: str, count: int = 1) -> None:
        problems = l10n.language_problems("es", self.strings, self.texts)
        self.assertEqual(len(problems), count, problems)
        for part in ("es: ", f"“{key}”", *parts):
            self.assertIn(part, problems[0])

    def test_complete(self):
        self.assertEqual(l10n.language_problems("es", self.strings, self.texts), [])

    def test_no_translation(self):
        del self.strings["znotes"]["Yes"]
        self.fails("Yes", "no translation", "A.swift:2")
        self.strings = l10n.with_new_texts("es", self.strings, self.texts)
        self.assertEqual(self.strings["znotes"]["Yes"], {"ru": "Да", "text": ""})
        self.fails("Yes", "not translated")

    def test_translation_of_a_text_that_is_gone(self):
        self.strings["znotes"]["Gone"] = {"ru": "Нет", "text": "No"}
        self.fails("Gone", "does not exist")

    def test_other_values(self):
        for section, key, text in [("znotes", "No file {0}", "No hay"), ("znotes", "No file {0}", "No hay {1}"), ("p", "No: {}", "No")]:
            entry = self.strings[section][key]
            good, entry["text"] = entry["text"], text
            self.fails(key, "other values")
            entry["text"] = good

    def test_forms_of_a_number(self):
        forms = self.strings["znotes"]["{0} files"]["forms"]
        many = forms.pop("many")
        self.fails("{0} files", "no form many")
        forms.update(many=many, few=many)
        self.fails("{0} files", "few is never used")
        del forms["few"]
        forms["one"] = ""
        self.fails("{0} files", "not translated (form one)")
        self.strings["znotes"]["{0} files"] = {"ru": "x", "text": "x"}
        self.fails("{0} files", "needs forms")

    def test_russian_text_has_changed(self):
        self.texts["znotes"]["Yes"].ru = "Да!"  # only the punctuation is another
        self.fails("Yes", "has changed", "confirm --lang es")
        l10n.confirm(self.strings, self.texts, "es", "znotes", "Yes")
        self.assertEqual(self.strings["znotes"]["Yes"], {"ru": "Да!", "text": "Sí"})
        self.test_complete()

    def test_english_text_has_changed(self):
        self.texts["znotes"]["{0} files"].en["one"] = "{0} document"
        self.fails("{0} files", "has changed")
        l10n.confirm(self.strings, self.texts, "es", "znotes", "{0} files")
        self.test_complete()
        self.texts["znotes"]["Yes!"] = self.texts["znotes"].pop("Yes")
        self.texts["znotes"]["Yes!"].key = "Yes!"
        self.fails("Yes!", "no translation", count=2)  # and the old one is not needed

    def test_confirm_refuses(self):
        self.strings["znotes"]["Yes"]["text"] = ""
        for section, key in [("znotes", "Yes"), ("znotes", "No such text"), ("x", "Yes")]:
            with self.assertRaises(ValueError):
                l10n.confirm(self.strings, self.texts, "es", section, key)

    def test_the_same_as_in_english(self):
        # “No: {}” is right in Spanish; the others would be copies.
        self.assertEqual(l10n.same_as_english(self.strings, self.texts), [("p", "No: {}")])
        app = self.strings["znotes"]
        app["Yes"]["text"] = "Yes"
        app["{0} files"]["forms"]["other"] = "{0} files"
        app["No file {0}"]["text"] = ""
        self.assertEqual(l10n.same_as_english(self.strings, self.texts), [("znotes", "Yes"), ("znotes", "{0} files"), ("p", "No: {}")])

    def test_a_plugin_that_does_not_come_with_znotes(self):
        with tempfile.TemporaryDirectory() as folder:
            for id in ["dev.znotes.csv", "dev.znotes.other"]:
                (Path(folder) / id / "src").mkdir(parents=True)
                (Path(folder) / id / "plugin.json").write_text(json.dumps({"id": id}), encoding="utf-8")
                (Path(folder) / id / "src/strings.rs").write_text('texts! {\n    A: "Нет", "No";\n}\n', encoding="utf-8")
            self.assertEqual(list(l10n.plugin_labels(Path(folder), [])), ["dev.znotes.other"])

    def test_the_languages_of_the_repository(self):
        texts, _ = l10n.read_texts()
        self.assertEqual(l10n.bundled_problems(texts), [])
        self.assertEqual(set(l10n.BUNDLED) - set(l10n.FORMS), set())


class InfoPlist(unittest.TestCase):
    key = "NSDesktopFolderUsageDescription"

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.resources = Path(folder.name)
        self.write("Info.plist", {self.key: "Why", "CFBundleName": "znotes"})
        for code in ("ru", "en", *l10n.BUNDLED):
            self.write(f"{code}.lproj/InfoPlist.strings", {self.key: "Why" if code == "en" else f"Why in {code}"})

    def write(self, name: str, content: dict):
        file = self.resources / name
        file.parent.mkdir(exist_ok=True)
        file.write_bytes(plistlib.dumps(content))

    def fails(self, *parts: str):
        problem, = l10n.info_plist_problems(self.resources)
        for part in parts:
            self.assertIn(part, problem)

    def test_complete(self):
        self.assertEqual(l10n.info_plist_problems(self.resources), [])
        self.assertEqual(l10n.info_plist_problems(l10n.INFO_PLIST.parent), [])

    def test_missing_or_empty_translation(self):
        for content in ({}, {self.key: " "}):
            self.write("pt-PT.lproj/InfoPlist.strings", content)
            self.fails("pt-PT", "no translation", self.key)

    def test_missing_or_damaged_file(self):
        (self.resources / "ru.lproj/InfoPlist.strings").unlink()
        self.fails("ru", "cannot read")
        (self.resources / "ru.lproj/InfoPlist.strings").write_text("<plist")
        self.fails("ru", "cannot read")

    def test_text_that_info_plist_does_not_have(self):
        self.write("es.lproj/InfoPlist.strings", {self.key: "x", "NSCameraUsageDescription": "x"})
        self.fails("es", "NSCameraUsageDescription is not in Info.plist")

    def test_english_differs(self):
        self.write("en.lproj/InfoPlist.strings", {self.key: "Other"})
        self.fails("differs from Info.plist")


class Reword(unittest.TestCase):
    texts = l10n.sections(run('L("а", "Save the file.")\nL("б", "b")')[1], {})

    def test_former_keys_follow_the_latest_one(self):
        table = {"znotes": {"Save teh file.": ["Sav teh file."]}}
        table = l10n.reword(table, self.texts, "znotes", "Save teh file.", "Save the file.")
        self.assertEqual(table, {"znotes": {"Save the file.": ["Save teh file.", "Sav teh file."]}})
        self.assertEqual(l10n.former_problems(table, self.texts), [])
        source = l10n.FORMER_KEYS.read_text(encoding="utf-8")
        self.assertEqual(l10n.read_former(l10n.write_former(source, table)), table)

    def test_a_former_key_nobody_had_is_noticed(self):
        before = {"znotes": {"Save teh file.": {}}}
        table = {"znotes": {"b": ["a"]}}
        for key in ("Save teh file.", "a", "b"):
            self.assertTrue(l10n.is_known(key, "znotes", before, table), key)
        self.assertFalse(l10n.is_known("Never existed", "znotes", before, table))
        self.assertFalse(l10n.is_known("a", "p", before, table))

    def test_refuses(self):
        for section, old, new in [("znotes", "x", "No such text"), ("znotes", "b", "b"), ("znotes", "x {0}", "b"), ("p", "x", "b")]:
            with self.assertRaises(ValueError):
                l10n.reword({}, self.texts, section, old, new)
        self.assertEqual(len(l10n.former_problems({"znotes": {"gone": ["x"]}}, self.texts)), 1)


if __name__ == "__main__":
    unittest.main()
