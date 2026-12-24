#!/usr/bin/env python3
"""Tests of l10n.py: python3 scripts/test_l10n.py"""
import unittest

import l10n


def run(code: str, exceptions=()) -> tuple[list[str], list[l10n.Label]]:
    checker = l10n.Checker(list(exceptions))
    checker.file("A.swift", code)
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


class Pseudo(unittest.TestCase):
    def test_every_text_is_marked_and_keeps_its_values(self):
        _, labels = run('L("Из \\(a) в \\(b)", "From \\(a) to \\(b)", context: "x")\n'
                        'LPlural(n, ru: [.one: "\\(n) файл", .few: "\\(n) файла", .many: "\\(n) файлов"],'
                        ' en: [.one: "\\(n) file", .other: "\\(n) files"])')
        strings = l10n.pseudo(labels)["strings"]["znotes"]
        self.assertEqual(strings["@x:From {0} to {1}"]["text"], "⟦From {0} to {1}~~~~⟧")
        self.assertEqual(strings["{0} files"]["forms"], {"one": "⟦{0} file~~~⟧", "other": "⟦{0} files~~~⟧"})


if __name__ == "__main__":
    unittest.main()
