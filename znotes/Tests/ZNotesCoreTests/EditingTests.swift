import XCTest
@testable import ZNotesCore

final class LineIndexTests: XCTestCase {
    func testLookup() {
        let idx = LineIndex("ab\ncd\n\nef")
        XCTAssertEqual(idx.lineCount, 4)
        XCTAssertEqual(idx.line(at: 0), 0)
        XCTAssertEqual(idx.line(at: 2), 0)
        XCTAssertEqual(idx.line(at: 3), 1)
        XCTAssertEqual(idx.line(at: 6), 2)
        XCTAssertEqual(idx.line(at: 9), 3)
        XCTAssertEqual(idx.contentRange(ofLine: 3), NSRange(location: 7, length: 2))
    }

    /// Random edits: the incrementally updated index always equals a rebuilt one.
    func testIncrementalUpdateMatchesRebuild() {
        var rng = SystemRandomNumberGenerator()
        let s = NSMutableString(string: "one\ntwo\nthree\n\nfour")
        let idx = LineIndex(s)
        let pieces = ["", "x", "\n", "a\nb", "\n\n", "long text\nwith\nlines"]
        for _ in 0..<500 {
            let loc = Int.random(in: 0...s.length, using: &rng)
            let len = Int.random(in: 0...min(6, s.length - loc), using: &rng)
            let piece = pieces.randomElement(using: &rng)!
            s.replaceCharacters(in: NSRange(location: loc, length: len), with: piece)
            let newLen = (piece as NSString).length
            idx.update(s, editedRange: NSRange(location: loc, length: newLen), changeInLength: newLen - len)
            XCTAssertEqual(idx.starts, LineIndex(s).starts)
        }
    }
}

final class LineOperationsTests: XCTestCase {
    private func run(_ text: String, _ sel: NSRange, _ f: (LineOperations) -> LineOperations.Result?) -> (String, NSRange)? {
        let s = NSMutableString(string: text)
        guard let r = f(LineOperations(text: s, lines: LineIndex(s))) else { return nil }
        [r.edit].apply(to: s)
        return (s as String, r.selection)
    }

    func testDuplicateLine() {
        let r = run("a\nbc\nd", NSRange(location: 3, length: 0)) { $0.duplicate(NSRange(location: 3, length: 0)) }
        XCTAssertEqual(r?.0, "a\nbc\nbc\nd")
        XCTAssertEqual(r?.1, NSRange(location: 6, length: 0))
    }

    func testDuplicateLastLine() {
        XCTAssertEqual(run("a\nb", NSRange(location: 2, length: 0)) { $0.duplicate(NSRange(location: 2, length: 0)) }?.0, "a\nb\nb")
    }

    func testDeleteLines() {
        XCTAssertEqual(run("a\nb\nc", NSRange()) { $0.delete(NSRange(location: 2, length: 0)) }?.0, "a\nc")
        XCTAssertEqual(run("a\nb\nc", NSRange()) { $0.delete(NSRange(location: 4, length: 0)) }?.0, "a\nb")
        XCTAssertEqual(run("a\nb\nc", NSRange()) { $0.delete(NSRange(location: 0, length: 3)) }?.0, "c")
    }

    func testMoveLines() {
        XCTAssertEqual(run("a\nb\nc", NSRange()) { $0.moveUp(NSRange(location: 2, length: 0)) }?.0, "b\na\nc")
        XCTAssertEqual(run("a\nb\nc", NSRange()) { $0.moveDown(NSRange(location: 2, length: 0)) }?.0, "a\nc\nb")
        XCTAssertNil(run("a\nb", NSRange()) { $0.moveUp(NSRange(location: 0, length: 0)) })
        let moved = run("a\nb\nc\nd", NSRange()) { $0.moveDown(NSRange(location: 0, length: 3)) }
        XCTAssertEqual(moved?.0, "c\na\nb\nd")
        XCTAssertEqual(moved?.1, NSRange(location: 2, length: 3))
    }

    /// The selected break stays behind when its line comes to the end of a text that has none (IVZH-253).
    func testMovingSelectedLinesDownToTheEnd() {
        for (text, sel, result, selection) in [
            ("a\nb\nc", NSRange(location: 2, length: 2), "a\nc\nb", NSRange(location: 4, length: 1)),
            ("a\r\nb\r\nc", NSRange(location: 3, length: 3), "a\r\nc\r\nb", NSRange(location: 6, length: 1)),
            ("a\nb\nc", NSRange(location: 0, length: 4), "c\na\nb", NSRange(location: 2, length: 3)),
            // A break at the end of the text stays selected.
            ("a\nb\nc\n", NSRange(location: 2, length: 2), "a\nc\nb\n", NSRange(location: 4, length: 2)),
        ] {
            let moved = run(text, sel) { $0.moveDown(sel) }
            XCTAssertEqual(moved?.0, result, text.debugDescription)
            XCTAssertEqual(moved?.1, selection, text.debugDescription)
        }
    }

    func testIndentAndOutdent() {
        let sel = NSRange(location: 0, length: 5)
        XCTAssertEqual(run("a\n\nb\nc", sel) { $0.indent(sel, unit: "\t") }?.0, "\ta\n\n\tb\nc")
        XCTAssertEqual(run("\ta\n      b", NSRange()) { $0.outdent(NSRange(location: 0, length: 9), tabWidth: 4) }?.0, "a\n  b")
    }

    func testChangeCase() {
        XCTAssertEqual(run("hello World", NSRange()) { $0.changeCase(NSRange(location: 0, length: 11), to: .upper) }?.0, "HELLO WORLD")
        XCTAssertEqual(run("Привет мир", NSRange()) { $0.changeCase(NSRange(location: 0, length: 10), to: .title) }?.0, "Привет Мир")
        XCTAssertEqual(run("aBc", NSRange()) { $0.changeCase(NSRange(location: 0, length: 3), to: .invert) }?.0, "AbC")
        // No selection: the word at the caret.
        XCTAssertEqual(run("foo bar", NSRange()) { $0.changeCase(NSRange(location: 5, length: 0), to: .upper) }?.0, "foo BAR")
    }
}

final class TextSearchTests: XCTestCase {
    func testPlainCaseInsensitiveByDefault() throws {
        let t = try TextSearch(pattern: "ab", options: SearchOptions())
        XCTAssertEqual(t.count(in: "ab AB aB x"), 3)
        XCTAssertEqual(try TextSearch(pattern: "ab", options: SearchOptions(caseSensitive: true)).count(in: "ab AB"), 1)
    }

    func testPlainTextIsNotARegex() throws {
        XCTAssertEqual(try TextSearch(pattern: "a.c", options: SearchOptions()).count(in: "abc a.c"), 1)
    }

    func testWholeWord() throws {
        let t = try TextSearch(pattern: "cat", options: SearchOptions(wholeWord: true))
        XCTAssertEqual(t.matches(in: "cat concat cat_ cat. кот cat"), [NSRange(location: 0, length: 3), NSRange(location: 16, length: 3),
                                                                        NSRange(location: 25, length: 3)])
    }

    func testRegexReplaceAllWithGroupsIsOneEdit() throws {
        let s = NSMutableString(string: "x: 2024-01-31, y: 1999-12-01; z")
        let t = try TextSearch(pattern: "(\\d{4})-(\\d{2})-(\\d{2})", replacement: "$3.$2.\\1", options: SearchOptions(regex: true))
        let r = t.replaceAll(in: s)
        XCTAssertEqual(r.count, 2)
        [r.edit!].apply(to: s)
        XCTAssertEqual(s as String, "x: 31.01.2024, y: 01.12.1999; z")
    }

    func testReplaceAllPlainTextTreatsDollarLiterally() throws {
        let s = NSMutableString(string: "a a")
        let r = try TextSearch(pattern: "a", replacement: "$1", options: SearchOptions()).replaceAll(in: s)
        [r.edit!].apply(to: s)
        XCTAssertEqual(s as String, "$1 $1")
    }

    func testReplaceAllInSelectionOnly() throws {
        let s = NSMutableString(string: "aaa|aaa|aaa")
        let r = try TextSearch(pattern: "a", replacement: "b", options: SearchOptions()).replaceAll(in: s, range: NSRange(location: 4, length: 3))
        [r.edit!].apply(to: s)
        XCTAssertEqual(s as String, "aaa|bbb|aaa")
    }

    func testPlacesAfterReplaceAll() throws {
        let s: NSString = "ab--cd--ef"
        func places(_ replacement: String, _ range: NSRange? = nil) throws -> [Int] {
            let r = try TextSearch(pattern: "--", replacement: replacement, options: SearchOptions()).replaceAll(in: s, range: range)
            XCTAssertNotNil(r.edit)
            return (0...s.length).map(r.places.moved)
        }
        XCTAssertEqual(try places("12345"), [0, 1, 2, 3, 7, 8, 9, 10, 14, 15, 16])
        XCTAssertEqual(try places("1"), [0, 1, 2, 3, 3, 4, 5, 6, 6, 7, 8])
        XCTAssertEqual(try places(""), [0, 1, 2, 2, 2, 3, 4, 4, 4, 5, 6])
        XCTAssertEqual(try places("", NSRange(location: 4, length: 6)), [0, 1, 2, 3, 4, 5, 6, 6, 6, 7, 8], "only in the selection")
        // Matches next to each other.
        let r = try TextSearch(pattern: "a", replacement: "xyz", options: SearchOptions()).replaceAll(in: "aaa")
        XCTAssertEqual((0...3).map(r.places.moved), [0, 3, 6, 9])
    }

    func testNextAndPreviousWrap() throws {
        let s: NSString = "foo bar foo baz foo"
        let t = try TextSearch(pattern: "foo", options: SearchOptions())
        XCTAssertEqual(t.next(in: s, from: 1), NSRange(location: 8, length: 3))
        XCTAssertEqual(t.next(in: s, from: 17), NSRange(location: 0, length: 3))
        XCTAssertEqual(t.previous(in: s, before: 8), NSRange(location: 0, length: 3))
        XCTAssertEqual(t.previous(in: s, before: 0), NSRange(location: 16, length: 3))
        XCTAssertNil(t.next(in: s, from: 17, wrap: false))
    }

    func testRegexAnchorsInPartialRange() throws {
        let s: NSString = "ab\nab\nab"
        let t = try TextSearch(pattern: "^ab", options: SearchOptions(regex: true))
        // A range starting mid-line must not treat its start as a line start.
        XCTAssertEqual(t.matches(in: s, range: NSRange(location: 1, length: 7)), [NSRange(location: 3, length: 2), NSRange(location: 6, length: 2)])
    }

    func testLineAnchorsIgnoreRangeBoundsMidLine() throws {
        let s: NSString = "xfoo\nfoo"
        let t = try TextSearch(pattern: "^foo", replacement: "Z", options: SearchOptions(regex: true))
        // Range starts mid-line right before "foo": that is not a line start.
        XCTAssertEqual(t.matches(in: s, range: NSRange(location: 1, length: 3)), [])
        XCTAssertEqual(t.next(in: s, from: 1, wrap: false), NSRange(location: 5, length: 3))
        XCTAssertNil(t.replacement(forMatchAt: NSRange(location: 1, length: 3), in: s))
        XCTAssertEqual(t.replacement(forMatchAt: NSRange(location: 5, length: 3), in: s), "Z")

        let end = try TextSearch(pattern: "fo$", options: SearchOptions(regex: true))
        // Range ends mid-line right after "fo": that is not a line end.
        XCTAssertEqual(end.matches(in: s, range: NSRange(location: 0, length: 3)), [])
    }

    func testReplaceAllInSelectionStartingMidLineHonoursAnchors() throws {
        let s = NSMutableString(string: "xxab ab\nab")
        let t = try TextSearch(pattern: "^ab", replacement: "Z", options: SearchOptions(regex: true))
        let r = t.replaceAll(in: s, range: NSRange(location: 2, length: s.length - 2))
        XCTAssertEqual(r.count, 1)
        [try XCTUnwrap(r.edit)].apply(to: s)
        XCTAssertEqual(s as String, "xxab ab\nZ")
        // Whole-text search still anchors at every line.
        let all = try TextSearch(pattern: "^(\\w+)$", replacement: "<$1>", options: SearchOptions(regex: true))
        let whole = NSMutableString(string: "ab\ncd")
        let full = all.replaceAll(in: whole)
        XCTAssertEqual(full.count, 2)
        [try XCTUnwrap(full.edit)].apply(to: whole)
        XCTAssertEqual(whole as String, "<ab>\n<cd>")
    }

    func testWholeWordAtRangeBoundaryLooksOutsideRange() throws {
        let s: NSString = "foobar bar"
        let t = try TextSearch(pattern: "bar", options: SearchOptions(wholeWord: true))
        XCTAssertEqual(t.matches(in: s, range: NSRange(location: 3, length: 7)), [NSRange(location: 7, length: 3)])
    }

    func testReplacementForSingleMatch() throws {
        let s: NSString = "key=value"
        let t = try TextSearch(pattern: "(\\w+)=(\\w+)", replacement: "$2=$1", options: SearchOptions(regex: true))
        XCTAssertEqual(t.replacement(forMatchAt: NSRange(location: 0, length: 9), in: s), "value=key")
    }

    func testInvalidRegex() {
        XCTAssertThrowsError(try TextSearch(pattern: "(", options: SearchOptions(regex: true)))
        XCTAssertThrowsError(try TextSearch(pattern: "", options: SearchOptions()))
    }
}

final class MiscEditingTests: XCTestCase {
    func testLineBreakLabels() throws {
        let newline = try XCTUnwrap(Invisibles.kind(of: 0x0A))
        for ending in LineEnding.allCases {
            XCTAssertEqual(Invisibles.symbol(for: newline, lineEnding: ending), ending.displayName)
            for code: unichar in [0x2028, 0x2029] {
                let separator = try XCTUnwrap(Invisibles.kind(of: code))
                XCTAssertEqual(Invisibles.symbol(for: separator, lineEnding: ending), "¬")
            }
        }
    }

    func testInvisibleKinds() {
        XCTAssertEqual(Invisibles.kind(of: 0x20), .space)
        XCTAssertEqual(Invisibles.kind(of: 0x09), .tab)
        XCTAssertEqual(Invisibles.kind(of: 0xA0), .noBreakSpace)
        XCTAssertEqual(Invisibles.kind(of: 0x200B), .zeroWidth)
        XCTAssertNil(Invisibles.kind(of: 0x41))
    }

    func testBracketMatch() {
        let s: NSString = "f(a[1], {b})"
        XCTAssertEqual(BracketMatcher.match(in: s, caret: 2)?.1, 11)  // after "("
        XCTAssertEqual(BracketMatcher.match(in: s, caret: 12)?.1, 1)  // after ")"
        XCTAssertEqual(BracketMatcher.match(in: s, caret: 8)?.1, 10)  // before "{"
        XCTAssertNil(BracketMatcher.match(in: "(()", caret: 1))
    }

    func testHighlighter() {
        let s: NSString = "let x = \"hi\" // note\n/* a\nb */ 42"
        let h = SyntaxHighlighter(language: SyntaxLanguage.forExtension("swift")!)
        let kinds = h.tokens(in: s, range: NSRange(location: 0, length: s.length)).map { s.substring(with: $0.range) + ":" + "\($0.kind)" }
        XCTAssertEqual(kinds, ["let:keyword", "\"hi\":string", "// note:comment", "/* a\nb */:comment", "42:number"])
        // Range starting inside the block comment.
        let inner = h.tokens(in: s, range: NSRange(location: 26, length: s.length - 26))
        XCTAssertEqual(inner.first?.kind, .comment)
    }

    func testSettingsDecodeNewKeysWithDefaults() throws {
        let old = #"{"fontSize": 14, "askToSaveOnQuit": true}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        XCTAssertEqual(s.fontSize, 14)
        XCTAssertEqual(s.tabWidth, 4)
        XCTAssertFalse(s.showInvisibles)
        XCTAssertEqual(s.theme, .system)
        let custom = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"theme": "dark", "indentWithSpaces": true, "tabWidth": 2}"#.utf8))
        XCTAssertEqual(custom.theme, .dark)
        XCTAssertEqual(custom.indentUnit, "  ")
    }

    func testSettingsSaveRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-settings-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var s = AppSettings()
        s.showInvisibles = true
        s.wrapLines = false
        s.save(to: url)
        XCTAssertEqual(AppSettings.load(from: url), s)
    }
}

final class LongLineCoreTests: XCTestCase {
    /// Columns are read in blocks: tabs and surrogate pairs at the edge of a block count as before.
    func testColumnsAcrossBlocks() {
        let c = Columns(tabWidth: 4)
        for prefix in 16_380...16_386 {
            let s = String(repeating: "a", count: prefix) + "\t😀b\t" as NSString
            let tab = prefix + 4 - prefix % 4
            XCTAssertEqual(c.column(of: prefix + 1, lineStart: 0, in: s), tab)
            XCTAssertEqual(c.column(of: prefix + 3, lineStart: 0, in: s), tab + 1)
            XCTAssertEqual(c.location(forColumn: tab, lineStart: 0, lineEnd: s.length, in: s).location, prefix + 1)
            XCTAssertEqual(c.location(forColumn: tab + 1, lineStart: 0, lineEnd: s.length, in: s).location, prefix + 3)
            let end = c.column(of: s.length, lineStart: 0, in: s)
            let past = c.location(forColumn: end + 5, lineStart: 0, lineEnd: s.length, in: s)
            XCTAssertEqual(past.location, s.length)
            XCTAssertEqual(past.virtual, 5)
        }
    }

    func testRangesWithoutLongLines() {
        let text = "ab\ncd\n" + String(repeating: "x", count: 11) + "\nef\n" as NSString
        let index = LineIndex(text)
        let all = NSRange(location: 0, length: text.length)
        XCTAssertEqual(index.ranges(in: all, withoutLinesLongerThan: 11), [all])
        XCTAssertEqual(index.ranges(in: all, withoutLinesLongerThan: 10), [NSRange(location: 0, length: 6), NSRange(location: 17, length: 4)])
        XCTAssertEqual(index.ranges(in: NSRange(location: 8, length: 4), withoutLinesLongerThan: 10), [])
        XCTAssertEqual(index.ranges(in: NSRange(location: 4, length: 5), withoutLinesLongerThan: 10), [NSRange(location: 4, length: 2)])
    }

    func testStartsLine() {
        let s = "ab\ncd" as NSString
        XCTAssertEqual((0...5).map { s.startsLine(at: $0) }, [true, false, false, true, false, false])
    }
}
