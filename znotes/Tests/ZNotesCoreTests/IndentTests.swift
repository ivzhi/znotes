import XCTest

@testable import ZNotesCore

/// Indent style detection, Enter/Backspace rules, conversion, settings migration and session fields (IVZH-26, PR A).
final class IndentTests: XCTestCase {
    private func ns(_ s: String) -> NSString { s as NSString }

    private func rules(_ s: String, style: IndentStyle = .spaces(4), tabWidth: Int = 4, language: String? = "js") -> AutoIndent {
        AutoIndent(text: ns(s), lines: LineIndex(ns(s)), style: style, tabWidth: tabWidth,
                   language: language.flatMap { SyntaxLanguage.forExtension($0) })
    }

    // MARK: Detection (FR-2, AC-3)

    func testDetectsTabsInGoFile() {
        let go = "package main\n\nfunc main() {\n\tif x {\n\t\tfmt.Println()\n\t}\n}\n"
        XCTAssertEqual(IndentStyle.detect(in: ns(go), defaultStyle: .spaces(4)), .tabs)
    }

    func testDetectsSpaceWidth() {
        let two = "a:\n  b:\n    c: 1\n  d: 2\n"
        XCTAssertEqual(IndentStyle.detect(in: ns(two), defaultStyle: .spaces(4)), .spaces(2))
        let eight = "if (x) {\n        y();\n        if (z) {\n                w();\n        }\n}\n"
        XCTAssertEqual(IndentStyle.detect(in: ns(eight), defaultStyle: .spaces(4)), .spaces(8))
        let four = "def f():\n    if x:\n        return 1\n    return 2\n"
        XCTAssertEqual(IndentStyle.detect(in: ns(four), defaultStyle: .spaces(2)), .spaces(4))
    }

    func testNoIndentOrTieFollowsDefault() {
        XCTAssertNil(IndentStyle.detect(in: ns("one\ntwo\n"), defaultStyle: .spaces(4)))
        XCTAssertNil(IndentStyle.detect(in: ns(""), defaultStyle: .tabs))
        XCTAssertNil(IndentStyle.detect(in: ns("a\n\tb\n  c\n"), defaultStyle: .spaces(4)), "one tab line, one space line")
    }

    func testMajorityDecidesMixedIndents() {
        let mostlySpaces = "a\n    b\n    c\n    d\n\te\n"
        XCTAssertEqual(IndentStyle.detect(in: ns(mostlySpaces), defaultStyle: .tabs), .spaces(4))
        let mostlyTabs = "a\n\tb\n\tc\n    d\n"
        XCTAssertEqual(IndentStyle.detect(in: ns(mostlyTabs), defaultStyle: .spaces(4)), .tabs)
    }

    func testCommentAlignmentDoesNotChangeWidth() {
        let src = "/**\n * doc\n */\nfunc f() {\n  x()\n  if y {\n    z()\n  }\n}\n"
        XCTAssertEqual(IndentStyle.detect(in: ns(src), defaultStyle: .spaces(4)), .spaces(2))
    }

    func testDetectionDoesNotModifyAnything() {
        let t = NSMutableString(string: "\tx\n")
        _ = IndentStyle.detect(in: t, defaultStyle: .spaces(4))
        XCTAssertEqual(t as String, "\tx\n")
    }

    func testDetectionIsBoundedByCharacters() {
        let huge = NSString(string: "\tx\n" + String(repeating: "y", count: 5_000_000))
        XCTAssertEqual(IndentStyle.detect(in: huge, defaultStyle: .spaces(4)), .tabs)
    }

    func testStyleCodableAndFallback() throws {
        let enc = JSONEncoder()
        XCTAssertEqual(String(data: try enc.encode([IndentStyle.tabs, .spaces(2)]), encoding: .utf8), #"["tab","spaces:2"]"#)
        let dec = try JSONDecoder().decode([IndentStyle].self, from: Data(#"["tab","spaces:8","junk"]"#.utf8))
        XCTAssertEqual(dec, [.tabs, .spaces(8), .spaces(4)])
    }

    func testTabInsertionReachesNextLevel() {
        XCTAssertEqual(IndentStyle.tabs.tabInsertion(atColumn: 3), "\t")
        XCTAssertEqual(IndentStyle.spaces(4).tabInsertion(atColumn: 0), "    ")
        XCTAssertEqual(IndentStyle.spaces(4).tabInsertion(atColumn: 1), "   ")
        XCTAssertEqual(IndentStyle.spaces(2).tabInsertion(atColumn: 3), " ")
    }

    // MARK: Enter (FR-5, FR-6, AC-4, AC-5)

    func testEnterCopiesIndent() {
        let r = rules("    foo", language: nil)
        let ins = r.newline(replacing: NSRange(location: 7, length: 0))
        XCTAssertEqual(ins.edit.replacement, "\n    ")
        XCTAssertEqual(ins.caretOffset, 5)
    }

    func testEnterInsideIndentCopiesPartBeforeCaret() {
        let r = rules("        foo", language: nil)
        let ins = r.newline(replacing: NSRange(location: 4, length: 0))
        XCTAssertEqual(ins.edit.replacement, "\n    ")
    }

    func testEnterBetweenBracesSplitsIntoThreeLines() {
        let r = rules("{}")
        let ins = r.newline(replacing: NSRange(location: 1, length: 0))
        XCTAssertEqual(ins.edit.replacement, "\n    \n")
        XCTAssertEqual(ins.caretOffset, 5, "caret in the middle line after the indent")
        let nested = rules("  if (a) {}")
        let n = nested.newline(replacing: NSRange(location: 10, length: 0))
        XCTAssertEqual(n.edit.replacement, "\n      \n  ")
    }

    func testEnterAfterOpeningBracketAddsLevel() {
        for open in ["{", "[", "("] {
            let r = rules("  x = \(open)")
            XCTAssertEqual(r.newline(replacing: NSRange(location: 7, length: 0)).edit.replacement, "\n      ", open)
        }
        let tabs = rules("\tx {", style: .tabs)
        XCTAssertEqual(tabs.newline(replacing: NSRange(location: 4, length: 0)).edit.replacement, "\n\t\t")
    }

    func testColonOpensBlockOnlyInPython() {
        let py = rules("if x:", language: "py")
        XCTAssertEqual(py.newline(replacing: NSRange(location: 5, length: 0)).edit.replacement, "\n    ")
        let js = rules("case x:", language: "js")
        XCTAssertEqual(js.newline(replacing: NSRange(location: 7, length: 0)).edit.replacement, "\n")
    }

    func testUnknownLanguageOnlyCopiesIndent() {
        let r = rules("  x {", language: nil)
        XCTAssertEqual(r.newline(replacing: NSRange(location: 5, length: 0)).edit.replacement, "\n  ")
    }

    func testEnterReplacesSelection() {
        let r = rules("  ab cd", language: nil)
        let ins = r.newline(replacing: NSRange(location: 4, length: 1))
        XCTAssertEqual(ins.edit.range, NSRange(location: 4, length: 1))
        XCTAssertEqual(ins.edit.replacement, "\n  ")
    }

    // MARK: Backspace (FR-7, AC-6)

    func testBackspaceGoesBackOneLevel() {
        let r = rules("        x")
        XCTAssertEqual(r.backspace(caret: 8), TextEdit(NSRange(location: 4, length: 4), ""))
        let partial = rules("      x")
        XCTAssertEqual(partial.backspace(caret: 6), TextEdit(NSRange(location: 4, length: 2), ""), "up to the previous level")
    }

    func testBackspaceElsewhereIsNormal() {
        XCTAssertNil(rules("    x").backspace(caret: 5), "after text")
        XCTAssertNil(rules("ab    ").backspace(caret: 6), "spaces not at the line start")
        XCTAssertNil(rules("\t\tx", style: .tabs).backspace(caret: 2), "tab style deletes one character")
        XCTAssertNil(rules("x").backspace(caret: 0))
        XCTAssertNil(rules("a\n    b").backspace(caret: 2), "caret at line start")
    }

    // MARK: Closing bracket (FR-8)

    func testClosingBracketTakesOneLevelOff() {
        let r = rules("    ")
        XCTAssertEqual(r.dedentForClosingBracket("}", caret: 4), NSRange(location: 0, length: 4))
        let deeper = rules("        ")
        XCTAssertEqual(deeper.dedentForClosingBracket(")", caret: 8), NSRange(location: 4, length: 4))
        let tab = rules("\t\t", style: .tabs)
        XCTAssertEqual(tab.dedentForClosingBracket("]", caret: 2), NSRange(location: 1, length: 1))
    }

    func testClosingBracketOnlyAtLineStart() {
        XCTAssertNil(rules("  x ").dedentForClosingBracket("}", caret: 4))
        XCTAssertNil(rules("").dedentForClosingBracket("}", caret: 0))
        XCTAssertNil(rules("    ").dedentForClosingBracket("a", caret: 4))
        XCTAssertNil(rules("    ", language: nil).dedentForClosingBracket("}", caret: 4), "needs a known language")
    }

    // MARK: Conversion (FR-10)

    private func convert(_ s: String, to target: IndentStyle, unit: Int = 4, tabWidth: Int = 4) -> String {
        let t = NSMutableString(string: s)
        rules(s, tabWidth: tabWidth).convertLeadingBlanks(to: target, unitWidth: unit).apply(to: t)
        return t as String
    }

    func testConvertsOnlyLeadingBlanks() {
        XCTAssertEqual(convert("\tif\ta\n\t\tb\n", to: .spaces(4)), "    if\ta\n        b\n")
        XCTAssertEqual(convert("    if    a\n        b\n", to: .tabs), "\tif    a\n\t\tb\n")
        XCTAssertEqual(convert("      x\n", to: .tabs), "\t  x\n", "remainder stays as spaces")
        XCTAssertEqual(convert("  x\n", to: .tabs, unit: 2), "\tx\n")
    }

    func testConvertHandlesMixedAndBlankLines() {
        XCTAssertEqual(convert("  \tx\n   \n\ty", to: .spaces(4)), "    x\n   \n    y")
        XCTAssertEqual(convert("x\n  y", to: .spaces(4)), "x\n  y")
    }

    // MARK: Whole lines (AC-2)

    func testCoversWholeLines() {
        let s = "alpha\nbeta\n"
        let ops = LineOperations(text: ns(s), lines: LineIndex(ns(s)))
        XCTAssertTrue(ops.coversWholeLines(NSRange(location: 0, length: 5)))
        XCTAssertTrue(ops.coversWholeLines(NSRange(location: 0, length: 6)))
        XCTAssertFalse(ops.coversWholeLines(NSRange(location: 1, length: 4)))
        XCTAssertFalse(ops.coversWholeLines(NSRange(location: 0, length: 3)))
        XCTAssertFalse(ops.coversWholeLines(NSRange(location: 0, length: 0)))
    }

    // MARK: Settings migration (FR-1, AC-7)

    private func tempFile(_ content: String?) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-indent-\(UUID()).json")
        if let content { try Data(content.utf8).write(to: url) }
        return url
    }

    func testDefaultIsFourSpaces() {
        let s = AppSettings()
        XCTAssertTrue(s.indentWithSpaces)
        XCTAssertEqual(s.defaultIndent, .spaces(4))
        XCTAssertEqual(s.settingsVersion, AppSettings.currentVersion)
    }

    func testMigrationReplacesOldTabDefaultOnce() throws {
        let url = try tempFile(#"{"fontSize": 15, "indentWithSpaces": false, "terminal": {"shell": "/bin/zsh"}, "custom": [1, 2]}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(AppSettings.migrate(at: url))
        let s = AppSettings.load(from: url)
        XCTAssertTrue(s.indentWithSpaces)
        XCTAssertEqual(s.fontSize, 15)
        XCTAssertEqual(s.terminal.shell, "/bin/zsh")
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(raw?["settingsVersion"] as? Int, AppSettings.currentVersion)
        XCTAssertNotNil(raw?["custom"], "keys we do not know are kept")

        // The user goes back to tabs: the choice is kept on the next start.
        var back = s
        back.indentWithSpaces = false
        back.save(to: url)
        XCTAssertFalse(AppSettings.migrate(at: url))
        XCTAssertFalse(AppSettings.load(from: url).indentWithSpaces)
    }

    func testMigrationLeavesBrokenAndMissingFilesAlone() throws {
        let broken = try tempFile("{ not json")
        defer { try? FileManager.default.removeItem(at: broken) }
        XCTAssertFalse(AppSettings.migrate(at: broken))
        XCTAssertEqual(try String(contentsOf: broken, encoding: .utf8), "{ not json")
        let missing = try tempFile(nil)
        XCTAssertFalse(AppSettings.migrate(at: missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testTabWidthKeepsMeaningOfDefaultIndent() {
        var s = AppSettings()
        s.tabWidth = 2
        XCTAssertEqual(s.defaultIndent, .spaces(2))
        s.indentWithSpaces = false
        XCTAssertEqual(s.defaultIndent, .tabs)
    }

    // MARK: Session

    func testTabStateKeepsIndentAndReadsOldSessions() throws {
        var tab = TabState(filePath: "/tmp/a.go")
        tab.indent = .tabs
        let back = try JSONDecoder().decode(TabState.self, from: JSONEncoder().encode(tab))
        XCTAssertEqual(back.indent, .tabs)
        var plain = TabState(filePath: "/tmp/b.txt")
        plain.indent = nil
        let data = try JSONEncoder().encode(plain)
        XCTAssertNil(try JSONDecoder().decode(TabState.self, from: data).indent)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["indent"] = nil
        let old = try JSONDecoder().decode(TabState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.indent, "a session written before this field existed")
    }
}
