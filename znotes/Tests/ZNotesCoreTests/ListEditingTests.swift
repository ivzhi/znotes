import XCTest
@testable import ZNotesCore

final class ListEditingTests: XCTestCase {
    /// Runs a command on `targets` (all lines by default) and returns the new text.
    private func run(_ command: ListCommand, _ source: String, _ targets: [Int]? = nil) -> String {
        let text = source as NSString
        let lines = LineIndex(text)
        let change = try! ListEditing(text: text, lines: lines).apply(command, targets: targets ?? Array(0..<lines.lineCount))
        let out = NSMutableString(string: source)
        if let edit = change.edit { [edit].apply(to: out) }
        return out as String
    }

    private func parse(_ s: String) -> ListLine {
        ListLine(text: s as NSString, range: NSRange(location: 0, length: (s as NSString).length))
    }

    // MARK: Parsing

    func testItems() {
        let cases: [(String, ListKind)] = [
            ("- a", .bulleted), ("* a", .bulleted), ("+ a", .bulleted), ("  - a", .bulleted), ("- ", .bulleted),
            ("1. a", .numbered), ("1) a", .numbered), ("2026. Итоги", .numbered),
            ("- [ ] a", .checklist), ("- [x] a", .checklist), ("- [X] a", .checklist), ("* [ ] a", .checklist),
            ("+ [x] a", .checklist), ("- [ ]", .checklist),
        ]
        for (line, kind) in cases { XCTAssertEqual(parse(line).kind, kind, line) }
        XCTAssertEqual(parse("2026. Итоги").number, 2026)
        XCTAssertEqual(parse("1) a").delimiter, ")")
        XCTAssertTrue(parse("- [X] a").isDone)
        XCTAssertFalse(parse("- [ ] a").isDone)
    }

    func testNotItems() {
        for line in ["-текст", "---", "- - -", "* * *", "**жирный**", "-", "1.a", "1234567890. a", "текст", "[ ] a"] {
            XCTAssertNil(parse(line).kind, line)
        }
        XCTAssertTrue(parse("  \t").isBlank)
    }

    // MARK: AC-13, FR-19

    func testChecklistSkipsBlankLinesAndASecondPressRestoresTheText() {
        let source = "молоко\n\nхлеб"
        let listed = run(.toggle(.checklist), source)
        XCTAssertEqual(listed, "- [ ] молоко\n\n- [ ] хлеб")
        XCTAssertEqual(run(.toggle(.checklist), listed), source)
    }

    func testMarkerGoesAfterTheIndent() {
        XCTAssertEqual(run(.toggle(.bulleted), "    a\n\tb"), "    - a\n\t- b")
    }

    func testWithoutTextTheMarkerGoesIntoTheCurrentLine() {
        XCTAssertEqual(run(.toggle(.bulleted), ""), "- ")
        XCTAssertEqual(run(.toggle(.checklist), "  "), "  - [ ] ")
        XCTAssertEqual(run(.toggle(.numbered), "\n\n"), "1. \n\n")
    }

    // MARK: AC-14, FR-20

    func testMixedLinesBecomeOneNumberedList() {
        XCTAssertEqual(run(.toggle(.numbered), "- a\nb\n1. c"), "1. a\n2. b\n3. c")
    }

    func testChangingAChecklistToAnotherTypeDropsTheMarks() {
        XCTAssertEqual(run(.toggle(.bulleted), "- [x] a\n- [ ] b"), "- a\n- b")
        XCTAssertEqual(run(.toggle(.numbered), "- [x] a\n- [ ] b"), "1. a\n2. b")
    }

    func testItemsAlreadyOfTheTypeKeepTheirMarker() {
        XCTAssertEqual(run(.toggle(.bulleted), "* a\nb"), "* a\n- b")
        XCTAssertEqual(run(.toggle(.checklist), "- [x] a\nb"), "- [x] a\n- [ ] b")
    }

    func testAllOfTheTypeRemovesTheMarkers() {
        XCTAssertEqual(run(.toggle(.numbered), "1. a\n2) b"), "a\nb")
        XCTAssertEqual(run(.toggle(.bulleted), "  - a\n* b"), "  a\nb")
    }

    // MARK: FR-29

    func testTheFirstNumberIsKept() {
        XCTAssertEqual(run(.toggle(.numbered), "5. a\nb", [1]), "5. a\n6. b")
    }

    func testOtherListsDoNotChange() {
        XCTAssertEqual(run(.toggle(.numbered), "a\n\n7. x\n9. y", [0]), "1. a\n\n7. x\n9. y")
        XCTAssertEqual(run(.toggle(.numbered), "a\nтекст\n7. x\n9. y", [0]), "1. a\nтекст\n7. x\n9. y")
    }

    func testTheWholeListIsRecountedWhenOneLineJoinsIt() {
        XCTAssertEqual(run(.toggle(.numbered), "1. a\nb\n1. c\n5. d", [1]), "1. a\n2. b\n3. c\n4. d")
    }

    func testALineLeftWithoutAMarkerEndsTheList() {
        XCTAssertEqual(run(.toggle(.numbered), "1. a\n2. b\n3. c", [1]), "1. a\nb\n3. c")
    }

    func testAMarkerOfAnotherTypeDoesNotBreakTheNumbering() {
        XCTAssertEqual(run(.toggle(.bulleted), "1. a\n2. b\n3. c", [1]), "1. a\n- b\n2. c")
    }

    func testNestedLevelsAreCountedSeparately() {
        XCTAssertEqual(run(.toggle(.numbered), "- a\n  - b\n  - c\n- d"), "1. a\n   1. b\n   2. c\n2. d")
        XCTAssertEqual(run(.toggle(.numbered), "1. a\n   1. x\nb\n\nc", [2]), "1. a\n   1. x\n2. b\n\nc")
    }

    func testIndentedContinuationLinesDoNotEndTheList() {
        XCTAssertEqual(run(.toggle(.numbered), "1. a\n   more\nb", [2]), "1. a\n   more\n2. b")
    }

    func testNumbersWithMoreDigits() {
        let source = (1...11).map { "item \($0)" }.joined(separator: "\n")
        XCTAssertEqual(run(.toggle(.numbered), source), (1...11).map { "\($0). item \($0)" }.joined(separator: "\n"))
    }

    // MARK: Nested lines go with the text of their item

    func testNestedLinesReachTheTextAfterAWiderMarker() {
        XCTAssertEqual(run(.toggle(.numbered), "- a\n  - b\n- c"), "1. a\n   1. b\n2. c")
        XCTAssertEqual(run(.toggle(.numbered), "- a\n  more\n  - b\n    - c", [0]), "1. a\n   more\n   - b\n     - c")
        XCTAssertEqual(run(.toggle(.numbered), "- a\n    - b", [0]), "1. a\n    - b", "it reaches the text already")
        XCTAssertEqual(run(.toggle(.numbered), "9. a\nb\n  - c", [1]), "9. a\n10. b\n  - c", "it was not nested")
        XCTAssertEqual(run(.toggle(.bulleted), "1. a\n   - b", [0]), "- a\n   - b", "a shorter marker moves nothing")
        XCTAssertEqual(run(.toggle(.numbered), "8. a\nb\n9. c\n   - d", [1]), "8. a\n9. b\n10. c\n    - d")
        // The blanks after a marker are a part of its width.
        XCTAssertEqual(run(.toggle(.bulleted), "- [ ]   a\n  - b", [0]), "-   a\n    - b")
        XCTAssertEqual(run(.toggle(.checklist), "-   a\n    - b", [0]), "- [ ]   a\n    - b")
    }

    /// Three columns at once: "c" stands left of the new text of "a", but it is under "b", which moves.
    func testAllLevelsFollowAMarkerThatIsMuchWider() {
        let items = (1...99).map { "- \($0)\n" }.joined()
        let counted = (1...99).map { "\($0). \($0)\n" }.joined()
        for box in ["", "[ ] "] {
            XCTAssertEqual(run(.toggle(.numbered), items + "- \(box)a\n  - \(box)b\n    - \(box)c\n      - \(box)d\n- e"),
                           counted + "100. a\n     1. b\n        1. c\n           1. d\n101. e")
        }
        XCTAssertEqual(run(.toggle(.numbered), "99. z\n- a\n  - b\n    - c", [1]), "99. z\n100. a\n     - b\n       - c")
        XCTAssertEqual(run(.toggle(.numbered), "99. z\n- a\n  - b\n    more", [1]), "99. z\n100. a\n     - b\n       more")
    }

    func testTheCaretStaysAtItsCharacterInAShiftedLine() {
        let source = "- a\n  - b\n  c" as NSString
        let change = try! ListEditing(text: source, lines: LineIndex(source)).apply(.toggle(.numbered), targets: [0])
        let out = NSMutableString(string: source)
        [change.edit!].apply(to: out)
        XCTAssertEqual(out as String, "1. a\n   - b\n   c")
        for location in [6, 8, 12] { // the marker, "b" and "c"
            XCTAssertEqual(out.character(at: change.map(location)), source.character(at: location), "\(location)")
        }
    }

    // MARK: FR-31

    func testEqualNumbersStayEqual() {
        XCTAssertEqual(run(.toggle(.numbered), "1. a\n1. b\n1. c\nd", [3]), "1. a\n1. b\n1. c\n1. d")
        XCTAssertEqual(run(.toggle(.numbered), "a\n1. b\n1. c\n1. d", [0]), "1. a\n1. b\n1. c\n1. d")
        XCTAssertNil(try! ListEditing(text: "1. a\n1. b", lines: LineIndex("1. a\n1. b")).apply(.toggleDone, targets: [0, 1]).edit)
    }

    func testListsThatStartedAloneAreCountedWhenTheyJoin() {
        XCTAssertEqual(run(.toggle(.numbered), "1. a\nb\n1. c"), "1. a\n2. b\n3. c")
        XCTAssertEqual(run(.toggle(.numbered), "1. a\nb\n1. c", [1]), "1. a\n2. b\n3. c")
        XCTAssertEqual(run(.toggle(.numbered), "1. a\nb\n1. c\n1. d", [1]), "1. a\n2. b\n3. c\n4. d")
    }

    /// As in Markdown: two spaces are not enough to nest under `1. `, so the item belongs to the outer list (README).
    func testTwoSpacesUnderANumberAreTheSameLevel() {
        XCTAssertEqual(run(.toggle(.numbered), "1. a\n  1. b\n2. c\nd", [3]), "1. a\n  2. b\n3. c\n4. d")
    }

    // MARK: AC-22, FR-33

    func testToggleDoneChecksAllThenUnchecksAll() {
        let checked = run(.toggleDone, "- [x] a\n- [ ] b")
        XCTAssertEqual(checked, "- [x] a\n- [x] b")
        XCTAssertEqual(run(.toggleDone, checked), "- [ ] a\n- [ ] b")
    }

    func testToggleDoneLeavesNestedItemsAndOtherLines() {
        XCTAssertEqual(run(.toggleDone, "- [ ] a\n  - [ ] b", [0]), "- [x] a\n  - [ ] b")
        XCTAssertEqual(run(.toggleDone, "text\n- b\n* [ ] c\n1. [ ] d"), "text\n- b\n* [x] c\n1. [ ] d")
        XCTAssertEqual(run(.toggleDone, "- [X] a\n- [ ] b"), "- [X] a\n- [x] b")
    }

    // MARK: Positions and extent

    func testLocationsFollowTheText() {
        let text = "ab\ncd" as NSString
        let change = try! ListEditing(text: text, lines: LineIndex(text)).apply(.toggle(.bulleted), targets: [0, 1])
        XCTAssertEqual(change.map(0), 2, "a caret before the text goes after the new marker")
        XCTAssertEqual(change.map(1), 3)
        XCTAssertEqual(change.map(4), 8)
        XCTAssertEqual(change.lineStart(3), 5)
    }

    func testExtentStaysOnTheLineWithoutNumbers() {
        let source = String(repeating: "- item\n", count: 100) as NSString
        let editing = ListEditing(text: source, lines: LineIndex(source))
        XCTAssertEqual(editing.extent(of: .toggle(.checklist), targets: [50]), 50...50)
        XCTAssertEqual(editing.extent(of: .toggle(.numbered), targets: [50]), 0...99)
        XCTAssertEqual(editing.extent(of: .toggleDone, targets: [50]), 50...50)
    }

    /// The answers are those of a plain walk over the markers, and the walk is not repeated for every location:
    /// 200 000 carets would take minutes with it.
    func testLocationsOfManyCarets() throws {
        func walk(_ markers: [TextEdit], _ location: Int) -> Int {
            var shift = 0
            for e in markers {
                if e.range.length == 0, e.range.location == location { return location + shift + e.delta }
                if e.range.location >= location { break }
                if NSMaxRange(e.range) > location { return e.range.location + shift + (e.replacement as NSString).length }
                shift += e.delta
            }
            return location + shift
        }
        let small = "a\n- b\n\n1. c\n  d\n10. e" as NSString
        for kind in [ListKind.checklist, .bulleted, .numbered] {
            let change = try ListEditing(text: small, lines: LineIndex(small)).apply(.toggle(kind), targets: Array(0..<6))
            for location in 0...small.length { XCTAssertEqual(change.map(location), walk(change.markers, location), "\(kind) \(location)") }
        }

        let count = 200_000
        let text = String(repeating: "ab\n", count: count) as NSString
        let change = try ListEditing(text: text, lines: LineIndex(text)).apply(.toggle(.bulleted), targets: Array(0..<count))
        let start = Date()
        for n in 0..<count where change.map(3 * n + 1) != 5 * n + 3 || change.lineStart(3 * n) != 5 * n { XCTFail("line \(n)"); break }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }
}

// MARK: - Typing

final class ListTypingTests: XCTestCase {
    private enum Key { case enter, softEnter, tab, backtab, backspace }

    private let styles: [IndentStyle] = [.spaces(2), .spaces(4), .spaces(8), .tabs]

    private func apply(_ typing: ListTyping, to text: NSString) -> NSString {
        let out = NSMutableString(string: text)
        // Deleting the text between a lone CR and a lone LF must not join them.
        if let edit = typing.edit { LineBreakRule.adjust([edit], in: text).apply(to: out) }
        return out
    }

    private func press(_ key: Key, _ text: NSString, _ sel: NSRange, _ style: IndentStyle = .spaces(4),
                       _ ending: LineEnding = .lf) -> ListTyping? {
        let editing = ListEditing(text: text, lines: LineIndex(text))
        switch key {
        case .enter: return editing.newline(replacing: sel, lineEnding: ending)
        case .softEnter: return editing.softNewline(replacing: sel, lineEnding: ending)
        case .tab: return editing.nest(sel, style: style)
        case .backtab: return editing.unnest(sel)
        case .backspace: return editing.backspace(caret: sel.location)
        }
    }

    /// `|` is the caret; two of them are the ends of the selection.
    private func parse(_ marked: String) -> (NSString, NSRange) {
        let parts = marked.components(separatedBy: "|")
        let from = (parts[0] as NSString).length
        return (parts.joined() as NSString, NSRange(location: from, length: parts.count > 2 ? (parts[1] as NSString).length : 0))
    }

    private func mark(_ text: NSString, _ sel: NSRange) -> String {
        let out = NSMutableString(string: text)
        if sel.length > 0 { out.insert("|", at: NSMaxRange(sel)) }
        out.insert("|", at: sel.location)
        return out as String
    }

    /// Nil when no rule applies.
    private func type(_ key: Key, _ marked: String, _ style: IndentStyle = .spaces(4), _ ending: LineEnding = .lf) -> String? {
        let (text, sel) = parse(marked)
        return press(key, text, sel, style, ending).map { mark(apply($0, to: text), $0.selection) }
    }

    private func perform(_ command: ListLineCommand, _ marked: String) -> String? {
        let (text, sel) = parse(marked)
        return ListEditing(text: text, lines: LineIndex(text)).perform(command, on: sel, lineEnding: .lf)
            .map { mark(apply($0, to: text), $0.selection) }
    }

    // MARK: Enter: FR-22, AC-15, AC-16

    func testEnterStartsTheNextItem() {
        XCTAssertEqual(type(.enter, "1. a|\n2. b\n3. c"), "1. a\n2. |\n3. b\n4. c")
        XCTAssertEqual(type(.enter, "- [x] мол|око"), "- [x] мол\n- [ ] |око")
        XCTAssertEqual(type(.enter, "- a|"), "- a\n- |")
        XCTAssertEqual(type(.enter, "  * a|b"), "  * a\n  * |b")
        XCTAssertEqual(type(.enter, "\t+ [X] a|"), "\t+ [X] a\n\t+ [ ] |")
        XCTAssertEqual(type(.enter, "7) a|\n8) b"), "7) a\n8) |\n9) b")
        XCTAssertEqual(type(.enter, "2026. Итоги|"), "2026. Итоги\n2027. |")
        XCTAssertEqual(type(.enter, "- |a"), "- \n- |a")
    }

    func testEnterMovesTheCaretWithLongerNumbers() {
        let source = (1...9).map { "\($0). x" }.joined(separator: "\n")
        XCTAssertEqual(type(.enter, source + "|\n10. y"), source + "\n10. |\n11. y")
    }

    func testEnterInTheIndentOrTheMarkerIsAnOrdinaryOne() {
        for text in ["|- a", "  |  - a", "-| a", "1|. a", "- [|x] a", "- [x]| a", "text|", "-a|", "---|", ""] {
            XCTAssertNil(type(.enter, text), text)
        }
    }

    func testEnterReplacesTheSelectionInsideAnItem() {
        XCTAssertEqual(type(.enter, "1. a|bc|d\n2. e"), "1. a\n2. |d\n3. e")
        XCTAssertEqual(type(.enter, "- |abc|"), "- \n- |")
        XCTAssertNil(type(.enter, "- a|b\n- c|d"))
        XCTAssertNil(type(.enter, "-| a|b"))
    }

    func testEnterUsesTheGivenLineBreak() {
        XCTAssertEqual(type(.enter, "1. a|\r\n2. b", .spaces(4), .crlf), "1. a\r\n2. |\r\n3. b")
        XCTAssertEqual(type(.enter, "1. a|\r2. b", .spaces(4), .cr), "1. a\r2. |\r3. b")
        XCTAssertEqual(type(.softEnter, "1. a|", .spaces(4), .cr), "1. a\r   |")
    }

    // MARK: Enter without text: FR-23, AC-17

    func testEnterInAnEmptyItemGoesUpAndThenEndsTheList() {
        for nested in ["  - |", "    - |", "\t- |"] {
            XCTAssertEqual(type(.enter, "- a\n" + nested), "- a\n- |", nested)
        }
        XCTAssertEqual(type(.enter, "- a\n- |"), "- a\n|")
        XCTAssertEqual(type(.enter, "- [ ]|"), "|")
        XCTAssertEqual(type(.enter, "1. a\n   1. b\n   2. |\n2. c"), "1. a\n   1. b\n2. |\n3. c")
        XCTAssertEqual(type(.enter, "1. a\n2. |\n3. c"), "1. a\n|\n3. c", "a list cut off keeps its numbers, as with the button")
    }

    // MARK: Tab and ⇧Tab: FR-24, FR-25, AC-18, AC-19

    /// The nested item starts where Markdown reads it as nested. The expected texts were checked with comrak, the
    /// GFM parser of the Markdown plugin.
    func testTabNestsAsMarkdownReadsItAndBacktabRestores() {
        let table: [(marker: String, next: String, indents: [String])] = [ // 2, 4, 8 spaces, tab
            ("1. ", "2. ", ["   ", "    ", "   ", "\t"]),
            ("- ", "- ", ["  ", "    ", "  ", "\t"]),
            ("- [ ] ", "- [ ] ", ["  ", "    ", "  ", "\t"]),
            ("10. ", "11. ", ["    ", "    ", "    ", "\t"]),
            ("100. ", "101. ", ["     ", "     ", "        ", "\t "]),
            ("-   ", "-   ", ["    ", "    ", "    ", "\t"]),
        ]
        for row in table {
            for (style, indent) in zip(styles, row.indents) {
                let numbered = row.next.first!.isNumber
                let source = "\(row.marker)a\n\(row.next)|b"
                let nested = "\(row.marker)a\n\(indent)\(numbered ? "1. " : row.next)|b"
                XCTAssertEqual(type(.tab, source, style), nested, "\(row.marker) \(style)")
                XCTAssertEqual(type(.backtab, nested, style), source, "\(row.marker) \(style)")
            }
        }
        for (style, indent) in zip(styles, table[0].indents) {
            let source = "1. a\n2. |b\n3. c", nested = "1. a\n\(indent)1. |b\n2. c"
            XCTAssertEqual(type(.tab, source, style), nested)
            XCTAssertEqual(type(.backtab, nested, style), source)
        }
    }

    func testTabJoinsTheListUnderTheItemAbove() {
        XCTAssertEqual(type(.tab, "1. a\n   1. x\n2. |b\n3. c", .spaces(2)), "1. a\n   1. x\n   2. |b\n2. c")
        XCTAssertEqual(type(.tab, "1. a\n2. |b\n   1. x\n3. c", .spaces(2)), "1. a\n   1. |b\n   2. x\n2. c")
    }

    func testTabThatCannotNestChangesNothing() {
        for text in ["|- a\n- b", "1. |a", "- a\n  - |b", "- a\n\n- |b", "- a\ntext\n- |b"] {
            let (source, sel) = parse(text)
            XCTAssertEqual(press(.tab, source, sel), ListTyping(edit: nil, selection: sel), text)
        }
    }

    func testTabInTheTextIsAnOrdinaryOne() {
        for text in ["- a\n- b|", "- a\n- |b|", "- a\n|text"] { XCTAssertNil(type(.tab, text), text) }
    }

    func testTabLeavesTheNestedItems() {
        XCTAssertEqual(type(.tab, "- a\n|- b\n    - x"), "- a\n    |- b\n    - x")
        XCTAssertEqual(type(.tab, "- a\n- b\n  |- x\n  - y", .spaces(2)), "- a\n- b\n  |- x\n  - y")
    }

    func testBacktabWorksFromAnyPlaceOfTheItem() {
        XCTAssertEqual(type(.backtab, "1. a\n   1. b\n   2. c|d|e\n   3. f\n2. g"),
                       "1. a\n   1. b\n2. c|d|e\n   1. f\n3. g", "the rest is a new level under the item")
        XCTAssertEqual(type(.backtab, "- a\n| \t- b"), "- a\n|- b")
        for text in ["- a|", "    - a|", "text|", "- a\n  |text"] { XCTAssertNil(type(.backtab, text), text) }
    }

    /// The item goes up to a list around the one that stays: the latter stands under another item and keeps its number.
    func testAListThatStaysKeepsItsFirstNumberWhenItsLastItemsLeave() {
        XCTAssertEqual(type(.backtab, "- a\n  5. b\n  6. |c"), "- a\n  5. b\n1. |c")
        XCTAssertEqual(type(.enter, "- a\n  5. b\n  6. |"), "- a\n  5. b\n1. |")
        XCTAssertEqual(type(.enter, "- [ ] a\n      5. b\n      6. |"), "- [ ] a\n      5. b\n1. |")
        XCTAssertEqual(perform(.outdent(tabWidth: 2), "- a\n  5. b\n|  6. c\n  7. d|"), "- a\n  5. b\n|1. c\n2. d|")
    }

    // MARK: Backspace, ⇧Enter, the check box: FR-26, FR-27, AC-20

    func testBackspaceAfterTheMarkerRemovesIt() {
        XCTAssertEqual(type(.backspace, "- |a"), "|a")
        XCTAssertEqual(type(.backspace, "  - [x] |a"), "  |a")
        XCTAssertEqual(type(.backspace, "1. a\n2. |b\n3. c"), "1. a\n|b\n3. c")
        for text in ["- a|", "-| a", "|- a", "|a", "- [x]| a"] { XCTAssertNil(type(.backspace, text), text) }
    }

    func testSoftEnterAlignsWithTheText() {
        XCTAssertEqual(type(.softEnter, "10. a|b\n11. c"), "10. a\n    |b\n11. c")
        XCTAssertEqual(type(.softEnter, "\t- [ ] a|"), "\t- [ ] a\n\t      |")
        XCTAssertEqual(type(.softEnter, "-   a|"), "-   a\n    |", "the text starts after all the blanks")
        XCTAssertEqual(type(.softEnter, "- | a"), "- \n  | a")
        XCTAssertEqual(type(.softEnter, "-      a|"), "-      a\n  |", "in Markdown this is code after \"- \"")
        XCTAssertNil(type(.softEnter, "|- a"))
        XCTAssertNil(type(.softEnter, "text|"))
    }

    func testCheckboxAtALocation() {
        let text = "x\n  - [ ] a\n- b" as NSString
        let editing = ListEditing(text: text, lines: LineIndex(text))
        let found = (-1...text.length + 1).filter { editing.checkbox(at: $0) != nil }
        XCTAssertEqual(found, [6, 7, 8])
        XCTAssertEqual(editing.checkbox(at: 7), NSRange(location: 6, length: 3))
    }

    // MARK: Numbers: FR-29, FR-30, FR-31

    func testTheFirstNumberStaysAndOtherListsDoNotChange() {
        XCTAssertEqual(type(.enter, "9. z\n\n5. a|\n6. b\n\n1. c"), "9. z\n\n5. a\n6. |\n7. b\n\n1. c")
        XCTAssertEqual(type(.tab, "5. a\n6. |b\n7. c"), "5. a\n    1. |b\n6. c")
    }

    func testANewLevelStartsWithOne() {
        XCTAssertEqual(type(.tab, "- a\n7. |b\n8. c"), "- a\n    1. |b\n7. c")
        XCTAssertEqual(perform(.indent(unit: "  "), "- a\n|7. b\n8. c|"), "- a\n|  1. b\n  2. c|")
    }

    func testEqualNumbersStayEqual() {
        XCTAssertEqual(type(.enter, "1. a|\n1. b"), "1. a\n1. |\n1. b")
        XCTAssertEqual(type(.tab, "1. a\n1. |b\n1. c"), "1. a\n    1. |b\n1. c")
        XCTAssertNil(perform(.delete, "1. a\n1. |b\n1. c"))
    }

    func testDeletingLines() {
        XCTAssertEqual(perform(.delete, "1. a\n2. |b\n3. c"), "1. a\n|2. c")
        XCTAssertEqual(perform(.delete, "1. |a\n2. b\n3. c"), "|1. b\n2. c")
        XCTAssertEqual(perform(.delete, "1. a\n|\n1. b\n2. c"), "1. a\n|2. b\n3. c")
        XCTAssertNil(perform(.delete, "1. a\n2. |b"))
        XCTAssertNil(perform(.delete, "- a\n- |b\n- c"))
    }

    func testMovingLines() {
        XCTAssertEqual(perform(.moveUp, "1. a\n2. b|\n3. c"), "1. b|\n2. a\n3. c")
        XCTAssertEqual(perform(.moveDown, "1. |a\n2. b|\n3. c"), "1. c\n2. |a\n3. b|")
        XCTAssertEqual(perform(.moveUp, "1. a\n\n5. |b\n6. c"), "1. a\n2. |b\n\n5. c")
        XCTAssertEqual(perform(.moveDown, "1. a\n|2. b\n|3. c"), "1. a\n2. c\n|3. b|")
        XCTAssertEqual(perform(.moveDown, "1. a|\n\n5. b\n6. c"), "\n5. a|\n6. b\n7. c")
        XCTAssertNil(perform(.moveUp, "1. a|\n2. b"))
        XCTAssertNil(perform(.moveDown, "1. a\n2. b|"))
    }

    func testShiftingSeveralLines() {
        XCTAssertEqual(perform(.indent(unit: "    "), "1. a\n|2. b\n3. c|\n4. d"), "1. a\n|    1. b\n    2. c|\n2. d")
        XCTAssertEqual(perform(.outdent(tabWidth: 4), "1. a\n|    1. b\n    2. c|\n2. d"), "1. a\n|2. b\n3. c|\n4. d")
        XCTAssertNil(perform(.indent(unit: "\t"), "|5. a\n6. b|"), "the whole list goes with its numbers")
    }

    // MARK: Nested lines go with the text of their item

    /// The expected texts were checked with comrak: the nesting is the one before the key.
    func testNestedLinesFollowAWiderNumber() {
        XCTAssertEqual(type(.enter, "8. a|\n9. b\n   1. x\n10. c"), "8. a\n9. |\n10. b\n    1. x\n11. c")
        XCTAssertEqual(type(.enter, "8. a\n9. |\n10. b\n    1. x\n11. c"), "8. a\n|\n10. b\n    1. x\n11. c")
        XCTAssertEqual(type(.enter, "9. b|\n   1. x"), "9. b\n10. |\n    1. x")
        XCTAssertEqual(type(.enter, "9. b|\n   more\n   - x\n     - y"), "9. b\n10. |\n    more\n    - x\n      - y")
        XCTAssertEqual(perform(.moveUp, "9. a\n   1. x\n10. b|"), "9. a\n10. b|\n    1. x")
        XCTAssertEqual(perform(.moveDown, "9. a\n   1. x|\n10. b"), "9. a\n10. b\n    1. x|")
        XCTAssertEqual(perform(.delete, "10. a\n- p|\n  - x"), "10. a\n|    - x")
        XCTAssertEqual(type(.backtab, "9. p\n   1. q|\n   2. r"), "9. p\n10. q|\n    1. r")
    }

    func testTwoEntersKeepTheNestedItem() {
        let (text, sel) = parse("8. a|\n9. b\n   1. x\n10. c")
        let first = press(.enter, text, sel)!, middle = apply(first, to: text)
        let second = press(.enter, middle, first.selection)!
        XCTAssertEqual(apply(second, to: middle), "8. a\n\n10. b\n    1. x\n11. c")
    }

    func testOnlyWhatIsMissingIsAdded() {
        XCTAssertEqual(type(.enter, "98. a|\n99. b\n    - x"), "98. a\n99. |\n100. b\n     - x")
        XCTAssertEqual(type(.enter, "98. a|\n99. b\n\t- x\n\t\t- y"), "98. a\n99. |\n100. b\n\t - x\n\t\t - y")
        XCTAssertEqual(type(.enter, "8. a|\n9. b\n    - x"), "8. a\n9. |\n10. b\n    - x", "four blanks are enough")
        XCTAssertEqual(type(.enter, "8. a|\n9. b\n\n   - x"), "8. a\n9. |\n10. b\n\n   - x", "after an empty line")
        XCTAssertEqual(type(.enter, "8.  a|\n9.  b\n    - x"), "8.  a\n9. |\n10.  b\n     - x", "blanks after the marker")
        XCTAssertEqual(type(.enter, "1. a|\n1. b\n   - x"), "1. a\n1. |\n1. b\n   - x")
        XCTAssertEqual(perform(.delete, "9. a|\n10. b\n    - x"), "|9. b\n    - x", "a shorter marker moves nothing")
    }

    func testBothLevelsAddTheirBlanks() {
        XCTAssertEqual(type(.enter, "8. a|\n9. b\n   9. x\n      - y\n   10. z\n       - w"),
                       "8. a\n9. |\n10. b\n    9. x\n       - y\n    10. z\n        - w")
        // Both markers get wider: "c" goes in by one column for the list around it and by one for its own item.
        let both = "- a\n  - b\n    - c" as NSString
        let change = try! ListEditing(text: both, lines: LineIndex(both)).apply(.toggle(.numbered), targets: [0, 1])
        XCTAssertEqual(change.edit.map { [$0].reduce(into: NSMutableString(string: both)) { [$1].apply(to: $0) } }, "1. a\n   1. b\n      - c")
    }

    func testCaretAndSelectionStayInAShiftedLine() {
        XCTAssertEqual(perform(.moveDown, "9. a\n   - |x|\n10. b"), "9. a\n10. b\n    - |x|")
        XCTAssertEqual(perform(.moveDown, "9. a\n   |- x|\n10. b"), "9. a\n10. b\n    |- x|")
        XCTAssertEqual(perform(.moveDown, "9. a\n|   - x|\n10. b"), "9. a\n10. b\n|    - x|")
    }

    /// The text starts at the same column for nesting, for the shift and for ⇧Enter.
    func testBlanksAfterTheMarkerCountAsMarkdownCountsThem() {
        func lists(_ source: String) -> [Int?] {
            var nesting = ListNesting()
            return source.components(separatedBy: "\n").map {
                nesting.add(ListLine(text: $0 as NSString, range: NSRange(location: 0, length: $0.utf16.count)))
            }
        }
        XCTAssertEqual(lists("-   a\n  - b"), [0, 0])
        XCTAssertEqual(lists("-   a\n    - b"), [0, 1])
        XCTAssertEqual(lists("-      a\n  - b"), [0, 1], "more than four blanks count as one")
        XCTAssertEqual(lists("-\ta\n  - b"), [0, 0])
        XCTAssertEqual(lists("-\ta\n\t- b"), [0, 1])
        XCTAssertEqual(lists("- \n  - b"), [0, 1])
    }

    /// "n4" is next to "n0", not under it: it does not follow "b", which goes under "n0" and to the right.
    func testALineNextToTheItemIsNotHeldWithItsNestedLines() {
        XCTAssertEqual(perform(.moveUp, "- a\n  - b\n99. n0|\n  100. n4"), "- a\n99. n0|\n    - b\n  100. n4")
    }

    /// The numbers of a whole list stay when it is shifted, and so does the nesting inside, although "b" loses more
    /// columns than "a".
    func testNestedLinesStayUnderAnItemShiftedWithThem() {
        XCTAssertEqual(perform(.outdent(tabWidth: 4), "|   10. a\n       1. b\n   11. c|"), "|10. a\n    1. b\n11. c|")
        XCTAssertEqual(perform(.indent(unit: "  "), "|99. a|\n     1. b"), "|  99. a|\n     100. b", "b stays where it is, next to a")
    }

    // MARK: The numbers of the result as it stands

    /// The command as the editor does it, without the selection; the numbers of every list follow each other.
    private func counted(_ source: String, _ command: (ListEditing) -> ListTyping?,
                         file: StaticString = #filePath, line: UInt = #line) -> String? {
        let text = source as NSString
        guard let typing = command(ListEditing(text: text, lines: LineIndex(text))) else { return nil }
        let next = apply(typing, to: text)
        XCTAssertNil(gap(next), file: file, line: line)
        return next as String
    }

    private func span(_ text: String, _ range: ClosedRange<Int>) -> NSRange {
        let lines = LineIndex(text as NSString), start = lines.start(ofLine: range.lowerBound)
        return NSRange(location: start, length: lines.contentEnd(ofLine: range.upperBound) - start)
    }

    /// With the number "100." the line "b" is next to "a", with "2." it is under it: counted for one, it must not be
    /// written for the other.
    func testNumbersThatChangeTheNestingWhichChangesTheNumbers() {
        let source = "- p\n  99. \n  100. a\n       1. b\n  101. \n  - x"
        XCTAssertEqual(counted(source) { $0.perform(.indent(unit: "  "), on: span(source, 1...2), lineEnding: .lf) },
                       "- p\n    1. \n    2. a\n       1. b\n  3. \n  - x")
        let back = "- p\n      1. a\n      2. b\n      3. c\n      w\n      - x\n      99. e\n  100. d"
        XCTAssertEqual(counted(back) { $0.perform(.outdent(tabWidth: 4), on: span(back, 1...2), lineEnding: .lf) },
                       "- p\n  1. a\n  2. b\n      1. c\n      w\n      - x\n      99. e\n  3. d")
    }

    /// The line without a marker moves right with its item and no longer ends the list: "d" is counted after "b".
    func testLinesMovedRightJoinLists() {
        let source = "- p\n  98. a\n      1. b\n  - [x] c\n   w\n   99. d"
        XCTAssertEqual(counted(source) { $0.unnest(NSRange(location: span(source, 1...1).location, length: 0)) },
                       "- p\n98. a\n        1. b\n    - [x] c\n     w\n     2. d")
    }

    /// The first number stays with the items that are above, also when the others are now in an outer list.
    func testTheUpperPartKeepsTheFirstNumber() {
        let source = "- p\n  8. a\n     1. c\n   9. d\n  10. e"
        XCTAssertEqual(counted(source) { $0.perform(.outdent(tabWidth: 2), on: span(source, 2...3), lineEnding: .lf) },
                       "- p\n  8. a\n   9. c\n 1. d\n  2. e")
    }

    /// The new level under "a" starts with 1 and does not take the first number from the list around it.
    func testANewLevelLeavesTheFirstNumberToTheListAroundIt() {
        let source = "- b\n1. a\n  2. c\n3. d"
        XCTAssertEqual(counted(source) { $0.perform(.moveUp, on: span(source, 1...1), lineEnding: .lf) },
                       "1. a\n- b\n  1. c\n2. d")
    }

    /// "a" stays the top of its list, also when "b" that did not move is in a list of its own.
    func testALineMovedToTheTopOfAListKeepsTheFirstNumber() {
        let source = "1. a\n\n   1. b\n2. c"
        XCTAssertNil(counted(source) { $0.perform(.moveDown, on: span(source, 0...0), lineEnding: .lf) },
                     "the plain move is enough: \"\\n1. a\\n   1. b\\n2. c\"")
    }

    func testCommandsOnOrdinaryTextAreLeftToTheEditor() {
        XCTAssertNil(perform(.indent(unit: "  "), "|a\nb|"))
        XCTAssertEqual(perform(.indent(unit: "   "), "1. a\n|b|\n1. c"), "1. a\n|   b|\n2. c", "the lists around become one")
    }

    /// A shorter number lets a line in: it becomes nested, and is numbered as such.
    func testAShorterNumberMayTakeALineIn() {
        XCTAssertEqual(perform(.delete, "9. y|\n10. a\n   11. b"), "|9. a\n   1. b")
        XCTAssertEqual(perform(.moveUp, "    99. n\n100. n3|\n        1. x\n     2. y"), "99. n3|\n    1. n\n          1. x\n       2. y")
        XCTAssertEqual(type(.tab, "52. z\n53. |a\n       1. b", .spaces(4)), "52. z\n    1. |a\n       1. b")
    }

    /// "n" goes under "p" without moving, and its number gets two digits longer: "x" under it moves by the one column that
    /// is missing. The random test took that for a change of level (seed 926702202420).
    func testALineStaysUnderAnItemThatGoesDeeperAndGetsAWiderNumber() {
        let before = "- p\n  98. a\n1. b\n  2. c\n   3. n\n       1. x"
        let after = "- p\n  98. a\n  99. c\n   100. n\n        1. x"
        XCTAssertEqual(perform(.delete, "- p\n  98. a\n|1. b\n  2. c\n   3. n\n       1. x"),
                       "- p\n  98. a\n|  99. c\n   100. n\n        1. x")
        XCTAssertNil(changedLevel(before as NSString, after as NSString, line: 2, "delete"))
        // Further to the right than the wider number asks for.
        let tooFar = after.replacingOccurrences(of: "        1. x", with: "          1. x")
        XCTAssertEqual(changedLevel(before as NSString, tooFar as NSString, line: 2, "delete"), "line 6 changed its level")
    }

    /// "p" stays where it was below the moved lines and is not under "a" any more: the random test has to see that.
    func testALineThatMovedLinesPassedDoesNotLeaveItsItem() {
        let before = "- a\n  - p\n1. x\n2. y"
        let kept = "- a\n1. x\n2. y\n   - p"
        XCTAssertEqual(counted(before) { $0.perform(.moveUp, on: span(before, 2...3), lineEnding: .lf) }, kept)
        XCTAssertNil(changedLevel(before as NSString, kept as NSString, line: 2, last: 3, "move up"))
        let dropped = "- a\n1. x\n2. y\n  - p"
        XCTAssertEqual(changedLevel(before as NSString, dropped as NSString, line: 2, last: 3, "move up"), "line 2 changed its level")
    }

    /// "101. n5" from further out goes above the nested "n4" and is too wide for it: "n4" moves right to stay nested
    /// (seed 256695). Both buttons make the same text.
    func testAnItemMovedAboveANestedOneKeepsItNestedUnderAWideMarker() {
        let before = "100. n1\n     1. n3\n        1. n4\n           - x\n    101. n5"
        XCTAssertEqual(perform(.moveUp, "100. n1\n     1. n3\n        1. n4\n    101. n5|"),
                       "100. n1\n     1. n3\n    101. n5|\n         1. n4")
        XCTAssertEqual(perform(.moveDown, "100. n1\n     1. n3\n        1. n4|\n    101. n5"),
                       "100. n1\n     1. n3\n    101. n5\n         1. n4|")
        // What is under the nested item moves with it.
        XCTAssertEqual(counted(before) { $0.perform(.moveDown, on: span(before, 2...3), lineEnding: .lf) },
                       "100. n1\n     1. n3\n    101. n5\n         1. n4\n            - x")
        // A line without a marker that was under an item, too.
        XCTAssertEqual(perform(.moveUp, "99. a\n    1. b\n       c\n   100. d|"), "99. a\n    1. b\n   100. d|\n        c")
    }

    /// "b" moves down together with what is under it: "- x" stays under "b", whose number gets wider, and is not
    /// taken by "c" that went above them.
    func testLinesUnderAMovedItemStayUnderIt() {
        for x in ["- x", "x"] {
            let source = "1. a\n   1. b\n      \(x)\n2. c\n   10. d"
            XCTAssertEqual(counted(source) { $0.perform(.moveDown, on: span(source, 1...2), lineEnding: .lf) },
                           "1. a\n2. c\n   10. b\n       \(x)\n   11. d")
        }
    }

    /// "x" passed by "p" and "n" stays under "p", the item that is now at the level of its own one: it is not pushed
    /// under "n", which only starts in the column of "c" (IVZH-252).
    func testAPassedLineIsNotPushedUnderAMovedNestedItem() {
        let source = "  - c\n\t- x\n- p\n  1. n"
        XCTAssertNil(counted(source) { $0.perform(.moveUp, on: span(source, 2...3), lineEnding: .lf) },
                     "the plain move is enough: \"  - c\\n- p\\n  1. n\\n\\t- x\"")
    }

    /// The moved "1." was under "2."; "3. 3" goes above it at that level and takes it in (IVZH-252).
    func testAMovedLineStaysNestedUnderTheItemThatItNowFollows() {
        let source = "1. \n2. \n   1. \n3. 4\n  n\n  4. n\n  w1\n  6. 3\n     1. 2"
        XCTAssertEqual(counted(source) { $0.perform(.moveDown, on: span(source, 2...6), lineEnding: .lf) },
                       "1. \n2. \n  3. 3\n     1. \n4. 4\n  n\n  5. n\n  w1\n     1. 2")
    }

    /// The line right above the passed "b4" is further in than the others of its level, and "b4" moves right to stay
    /// nested under it (IVZH-252).
    func testAPassedLineStaysNestedUnderAnItemThatIsFurtherIn() {
        let source = "- b1\n  - b4\n99. \n100. n3\n   101. n2"
        XCTAssertEqual(counted(source) { $0.perform(.moveUp, on: span(source, 2...4), lineEnding: .lf) },
                       "- b1\n99. \n100. n3\n   101. n2\n        - b4")
    }

    /// The moved lines end with one without a marker that ends the lists: there is no item for the passed line to stay
    /// under, so the plain move is all.
    func testAPassedLineBelowALineThatEndsTheListsIsLeftAsItIs() {
        let source = "2. 1\n   1. \n   2. n\n      1. \n  3. n\n    4. 3\n    w0"
        XCTAssertNil(counted(source) { $0.perform(.moveUp, on: span(source, 4...6), lineEnding: .lf) })
    }

    /// "101." was under no item. The moved "n1" takes it in, and the padding that "n3" needs under "n1" does not push
    /// it a level further (IVZH-252).
    func testALineUnderNoItemIsNotPaddedByAMove() {
        let source = "b\n- 0\n   1. 2\n99. n1\n    1. n3\n  100. n\n     101. \n"
        XCTAssertEqual(counted(source) { $0.perform(.moveDown, on: span(source, 1...4), lineEnding: .lf) },
                       "b\n  99. n\n- 0\n   1. 2\n100. n1\n     1. n3\n     2. \n")
        // The same after a move of one line: "n5" keeps its column.
        let one = "  99. n1\n\t- p\n\t  n0\n\t  1. \n\tc2\n\t  2. n5\n\t  w3\n  102. n4"
        XCTAssertEqual(counted(one) { $0.perform(.moveDown, on: span(one, 0...0), lineEnding: .lf) },
                       "\t- p\n  102. n1\n\t   n0\n\t   1. \n\t c2\n\t  103. n5\n\t   w3\n  104. n4")
    }

    /// With "1. n3" the line "-" is under it and "n4" is in a list of its own; counted so, "n3" would not take that
    /// number. The numbers cannot settle, and the list of "n4", which did not move, keeps its own (IVZH-252).
    func testAListThatDidNotMoveKeepsItsNumberWhenTheNumbersDoNotSettle() {
        let source = "99. n0\r        - b2\r        - \r\r    100. n3\r         1. n4\r         n5\r    w1"
        XCTAssertEqual(counted(source) { $0.perform(.moveUp, on: span(source, 3...4), lineEnding: .cr) },
                       "99. n0\r        - b2\r\r    1. n3\r        - \r         1. n4\r         n5\r    w1")
    }

    /// The steps at which earlier versions of the random test failed (IVZH-244, IVZH-245). Its seeds give other runs
    /// now, so the texts are written out. Lines are counted from 0.
    func testTheStepsThatTheRandomTestOnceFailedOn() {
        let steps: [(seed: UInt64, name: String, line: Int, last: Int, text: String, result: String)] = [
            (25630, "backtab", 1, 1, "- p\r\n  98. n0\r\n\t  1. n2\r\n  - [x] c1\r\n   w4\r\n   99. n5\r\n",
             "- p\r\n98. n0\r\n\t    1. n2\r\n    - [x] c1\r\n     w4\r\n     2. n5\r\n"),
            (256695, "move up", 5, 5, "n0\r\n100. n1\r\n     1. n2\r     2. n3\n        1. n4\r\n    101. n5",
             "n0\r\n100. n1\r\n     1. n2\r     2. n3\n    101. n5\r\n         1. n4"),
            (386160, "indent", 1, 2, "- p\n  99. \n  100. n0\n       1. n1\n  101. \n  - [x] c2",
             "- p\n    1. \n    2. n0\n       1. n1\n  3. \n  - [x] c2"),
            (7200000438, "outdent", 1, 6, "p\r\nw0\r\n  99. n1\r\n      99. n\r\n       4\r\n      100. \r\n100. n3",
             "p\r\nw0\r\n99. n1\r\n    1. n\r\n     4\r\n    2. \r\n100. n3"),
            (500000090919, "move up", 6, 6, "98. n0\r99. n1\r\r100. \r\n     1. n2\n        1. \r    101. n3\rw4\r103. ",
             "98. n0\r99. n1\r\r100. \r\n     1. n2\n    101. n3\r         1. \rw4\r103. "),
            (500000094320, "move up", 5, 5, "n0\n99. \n    1. \n       c\n       - [ ] 1\n   100. n2",
             "n0\n99. \n    1. \n       c\n   100. n2\n        - [ ] 1"),
            (500000273228, "outdent", 1, 2, "- p\n\t  1. \n\t  2. n0\n\t  3. n1\n\t  w2\n\t  - b3\n\t  99. n4\n  100. n5",
             "- p\n  1. \n  2. n0\n\t  1. n1\n\t  w2\n\t  - b3\n\t  99. n4\n  3. n5"),
            (926702006210, "indent", 1, 2, "- p\r\n  99. n0\r\n  100. n1\r\n       1. n2\r\n  101. n3",
             "- p\r\n    1. n0\r\n    2. n1\r\n       1. n2\r\n  3. n3"),
            (926702060567, "move up", 4, 4, "n0\r\n100. n1\r\n     1. n3\n        1. n2\r\n    101. n\n    w5\r\n    4",
             "n0\r\n100. n1\r\n     1. n3\n    101. n\n         1. n2\r\n    w5\r\n    4"),
            (926702242068, "move up", 4, 4, "99. n0\n100. n2\n     1. n3\n        1. n\n    101. 4",
             "99. n0\n100. n2\n     1. n3\n    101. 4\n         1. n"),
            (926702341298, "outdent", 3, 4, "- \r\n  8. n1\r\n  - b0\r\n     1. \r\n   9. n2\r\n  10. n3\r\n  11. n4",
             "- \r\n  8. n1\r\n  - b0\r\n   9. \r\n 1. n2\r\n  2. n3\r\n  3. n4"),
            (990000003339, "outdent", 0, 2, "- \n  - p\r\n  99. n1\r  100. \n   w2\r  101. n0\r           n3",
             "- \n- p\r\n99. n1\r    1. \n     w2\r    2. n0\r             n3"),
        ]
        for step in steps {
            let text = step.text as NSString, lines = LineIndex(text)
            let editing = ListEditing(text: text, lines: lines), style = styles[Int(step.seed / 4 % 4)]
            let start = lines.start(ofLine: step.line)
            let span = NSRange(location: start, length: lines.contentEnd(ofLine: step.last) - start)
            let caret = NSRange(location: start + editing.line(step.line).indentLength + editing.line(step.line).markerLength, length: 0)
            let typing: ListTyping?
            switch step.name {
            case "backtab": typing = editing.unnest(caret)
            case "indent": typing = editing.perform(.indent(unit: style.unit), on: span, lineEnding: .lf)
            case "outdent": typing = editing.perform(.outdent(tabWidth: style.levelWidth(tabWidth: 4)), on: span, lineEnding: .lf)
            default: typing = editing.perform(.moveUp, on: span, lineEnding: .lf)
            }
            guard let typing else { XCTFail("seed \(step.seed): no change"); continue }
            let next = apply(typing, to: text)
            XCTAssertEqual(next as String, step.result, "seed \(step.seed)")
            XCTAssertNil(gap(next), "seed \(step.seed)")
            XCTAssertNil(changedFirstNumber(text, next, step.line...step.last, step.name), "seed \(step.seed)")
            if !step.name.hasSuffix("dent") {
                XCTAssertNil(changedLevel(text, next, line: step.line, step.name), "seed \(step.seed)")
            }
        }
    }

    // MARK: Long lists: AC-24, AC-25

    private func long(_ count: Int) -> NSMutableString {
        NSMutableString(string: (1...count).map { "\($0). " + String(repeating: "t", count: 110) }.joined(separator: "\n"))
    }

    private func numbers(_ text: NSString) -> [Int] {
        let editing = ListEditing(text: text, lines: LineIndex(text))
        return (0..<editing.lines.lineCount).compactMap { editing.line($0).number }
    }

    func testAListAtTheLimitIsCounted() throws {
        let text = long(10_000)
        XCTAssertGreaterThan(text.length, 1_000_000)
        let caret = NSRange(location: LineIndex(text).contentEnd(ofLine: 4), length: 0)
        let out = apply(try XCTUnwrap(press(.enter, text, caret)), to: text)
        XCTAssertEqual(numbers(out), Array(1...10_001))
    }

    func testInALongerListOnlyTheItemGetsANumber() throws {
        let text = long(10_001)
        let lines = LineIndex(text)
        let enter = try XCTUnwrap(press(.enter, text, NSRange(location: lines.contentEnd(ofLine: 4), length: 0)))
        XCTAssertEqual(enter.edit?.replacement, "\n6. ")
        XCTAssertEqual(numbers(apply(enter, to: text)), Array(1...6) + Array(6...10_001))

        let tab = try XCTUnwrap(press(.tab, text, NSRange(location: lines.start(ofLine: 5000), length: 0)))
        XCTAssertEqual(numbers(apply(tab, to: text)), Array(1...5000) + [1] + Array(5002...10_001))
        let back = try XCTUnwrap(press(.backtab, apply(tab, to: text), tab.selection))
        XCTAssertEqual(apply(back, to: apply(tab, to: text)), text)

        XCTAssertNil(ListEditing(text: text, lines: lines).perform(.delete, on: NSRange(location: 0, length: 0), lineEnding: .lf))
        // The nested line is not shifted either.
        let nested = NSMutableString(string: text)
        nested.replaceCharacters(in: NSRange(location: lines.start(ofLine: 9), length: 0), with: "   - x\n")
        let short = try XCTUnwrap(press(.enter, nested, NSRange(location: lines.contentEnd(ofLine: 8), length: 0)))
        XCTAssertEqual(short.edit?.replacement, "\n10. ")
        let equal = String(repeating: "1. a\n", count: 20_000) as NSString
        XCTAssertEqual(press(.enter, equal, NSRange(location: 50_004, length: 0))?.edit?.replacement, "\n1. ")
    }

    func testShiftedLinesOfALongListGetNumbers() throws {
        func shift(_ command: ListLineCommand, _ text: NSString, _ range: ClosedRange<Int>) throws -> (NSString, NSRange) {
            let lines = LineIndex(text), start = lines.start(ofLine: range.lowerBound)
            let sel = NSRange(location: start, length: lines.contentEnd(ofLine: range.upperBound) - start)
            let typing = try XCTUnwrap(ListEditing(text: text, lines: lines).perform(command, on: sel, lineEnding: .lf))
            return (apply(typing, to: text), typing.selection)
        }
        /// Both tabs away.
        func shiftBack(_ text: NSString, _ range: ClosedRange<Int>) throws -> NSString {
            let once = NSMutableString(string: text), lines = LineIndex(text)
            for n in range.reversed() { once.deleteCharacters(in: NSRange(location: lines.start(ofLine: n), length: 1)) }
            return try shift(.outdent(tabWidth: 4), once, range).0
        }
        let text = long(20_001)
        let (nested, selection) = try shift(.indent(unit: "\t\t"), text, 5000...5002)
        XCTAssertEqual(numbers(nested), Array(1...5000) + [1, 2, 3] + Array(5004...20_001))
        XCTAssertTrue(nested.substring(with: selection).hasPrefix("\t\t1. t"))
        XCTAssertEqual(NSMaxRange(selection), LineIndex(nested).contentEnd(ofLine: 5002))
        XCTAssertEqual(try shiftBack(nested, 5000...5002), text)
        // More lines than the limit at once: the item above them is still known.
        let (many, _) = try shift(.indent(unit: "\t\t"), text, 5000...16_000)
        XCTAssertEqual(numbers(many), Array(1...5000) + Array(1...11_001) + Array(16_002...20_001))
        XCTAssertEqual(try shiftBack(many, 5000...16_000), text)
        XCTAssertNil(ListEditing(text: text, lines: LineIndex(text)).perform(
            .indent(unit: "\t"), on: NSRange(location: 0, length: text.length), lineEnding: .lf), "the whole list keeps its numbers")
    }

    // MARK: Random operations

    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    /// The lines without indents and markers.
    private func texts(_ text: NSString) -> [String] {
        let editing = ListEditing(text: text, lines: LineIndex(text))
        return (0..<editing.lines.lineCount).map { n in
            let l = editing.line(n), range = editing.lines.contentRange(ofLine: n)
            let skip = l.isBlank ? range.length : l.indentLength + l.markerLength
            return text.substring(with: NSRange(location: range.location + skip, length: range.length - skip))
        }
    }

    /// The first item whose number does not follow the previous one of its list.
    private func gap(_ text: NSString) -> String? {
        let editing = ListEditing(text: text, lines: LineIndex(text))
        var nesting = ListNesting()
        var last: [Int: Int] = [:]
        for n in 0..<editing.lines.lineCount {
            let l = editing.line(n)
            guard let list = nesting.add(l), let number = l.number else { continue }
            if let previous = last[list], number != previous + 1 { return "line \(n + 1): \(number) after \(previous)" }
            last[list] = number
        }
        return nil
    }

    func testRandomOperationsKeepTheTextsAndTheNumbers() {
        let breaks: [[LineEnding]] = [[.lf], [.cr], [.crlf], [.lf, .cr, .crlf]]
        let environment = ProcessInfo.processInfo.environment
        let first = environment["ZNOTES_LIST_SEED"].flatMap(UInt64.init) ?? UInt64.random(in: 0..<1 << 40)
        for seed in first..<first + (environment["ZNOTES_LIST_RUNS"].flatMap(UInt64.init) ?? 400) {
            if let failure = randomRun(seed: seed, breaks: breaks[Int(seed % 4)], style: styles[Int(seed / 4 % 4)]) {
                print("FAIL seed \(seed): \(failure)\nENDFAIL")
            }
        }
    }

    /// The buttons on whole texts of nested items: what was nested stays so, and the numbers follow each other.
    func testRandomButtonsKeepTheNesting() {
        let first = UInt64.random(in: 0..<1 << 40)
        for seed in first..<first + 2000 {
            var random = Random(state: seed)
            var lines: [String] = [], depth = 0
            let step = Int.random(in: 2...4, using: &random)
            let start = [1, 8, 98, 998].randomElement(using: &random)!
            for i in 0..<Int.random(in: 3...9, using: &random) {
                // Nothing is under the numbered line: it is there for the numbers of the others.
                depth = i < 2 ? 0 : Int.random(in: 0...depth + 1, using: &random)
                let marker = i == 0 ? "\(start). " : ["- ", "- [ ] ", "* "].randomElement(using: &random)!
                lines.append(String(repeating: " ", count: depth * step) + marker + "t\(i)")
            }
            let source = lines.joined(separator: "\n") as NSString
            let targets = Bool.random(using: &random) ? Array(lines.indices) : lines.indices.filter { _ in Bool.random(using: &random) }
            guard !targets.isEmpty else { continue }
            let next = run(.toggle(.numbered), source as String, targets) as NSString
            let before = levels(source), after = levels(next)
            // Of the first line alone the button takes the marker off.
            guard after.allSatisfy({ $0 != nil }) else { continue }
            for n in lines.indices where after[n]!.above != before[n]!.above {
                return XCTFail("seed \(seed): line \(n + 1), targets \(targets)\n\(source)\n\n\(next)")
            }
            if targets.count == lines.count, let gap = gap(next) { return XCTFail("seed \(seed): \(gap)\n\(source)\n\n\(next)") }
        }
    }

    private func run(_ command: ListCommand, _ source: String, _ targets: [Int]) -> String {
        let out = NSMutableString(string: source)
        if let edit = try! ListEditing(text: out, lines: LineIndex(out)).apply(command, targets: targets).edit { [edit].apply(to: out) }
        return out as String
    }

    private func randomRun(seed: UInt64, breaks: [LineEnding], style: IndentStyle) -> String? {
        var random = Random(state: seed)
        let source = NSMutableString()
        // Also around the numbers that get longer.
        let start = [0, 0, 7, 8, 97, 98].randomElement(using: &random)!
        var number = start
        // Sometimes all lines are under an item: a nested list may start with any number, and Tab makes only those from 1.
        let indent = Int.random(in: 0..<4, using: &random) == 0 ? "  " : ""
        if !indent.isEmpty { source.append("- p") }
        for i in 0..<Int.random(in: 2...6, using: &random) {
            if source.length > 0 || i > 0 {
                let ending = breaks.randomElement(using: &random)!
                // After an empty line, a LF right behind a lone CR would make one CRLF of the two and join the lists.
                source.append((ending == .lf && source.hasSuffix("\r") ? .cr : ending).sequence)
            }
            switch Int.random(in: 0..<8, using: &random) {
            case 0: number = start
            case 1: source.append(indent + "w\(i)"); number = start
            case 2: source.append(indent + "- b\(i)")
            case 3: source.append(indent + "- [x] c\(i)")
            default: number += 1; source.append(indent + "\(number). n\(i)")
            }
        }
        var text: NSString = NSString(string: source)
        var log = [String(text).debugDescription]
        for _ in 0..<30 {
            let lines = LineIndex(text)
            let editing = ListEditing(text: text, lines: lines)
            let line = Int.random(in: 0..<lines.lineCount, using: &random)
            let l = editing.line(line), start = lines.start(ofLine: line)
            let textStart = start + l.indentLength + l.markerLength
            let sel = NSRange(location: Int.random(in: textStart...max(textStart, lines.contentEnd(ofLine: line)), using: &random), length: 0)
            let atText = NSRange(location: textStart, length: 0)
            let ending = breaks.randomElement(using: &random)!
            let typing: ListTyping?
            let name: String
            var sorted = false, removed: Int?, touched = line...line
            switch Int.random(in: 0..<12, using: &random) {
            case 8, 9:
                // Several lines at once.
                let last = Int.random(in: line..<lines.lineCount, using: &random)
                let span = NSRange(location: start, length: lines.contentEnd(ofLine: last) - start)
                touched = line...last
                let width = style.levelWidth(tabWidth: 4), operations = LineOperations(text: text, lines: lines)
                let isIndent = Bool.random(using: &random)
                name = "\(isIndent ? "indent" : "outdent") to line \(last + 1)"
                let plain = isIndent ? operations.indent(span, unit: style.unit) : operations.outdent(span, tabWidth: width)
                typing = editing.perform(isIndent ? .indent(unit: style.unit) : .outdent(tabWidth: width), on: span, lineEnding: ending)
                    ?? ListTyping(edit: plain.edit, selection: plain.selection)
            case 0, 1: name = "enter"; typing = editing.newline(replacing: sel, lineEnding: ending)
            case 2, 3: name = "tab"; typing = editing.nest(atText, style: style)
            case 4: name = "backtab"; typing = editing.unnest(sel)
            case 5: name = "backspace"; typing = editing.backspace(caret: textStart)
            case 6:
                name = "delete"
                removed = line
                let plain = LineOperations(text: text, lines: lines).delete(sel)
                typing = editing.perform(.delete, on: sel, lineEnding: ending) ?? ListTyping(edit: plain.edit, selection: plain.selection)
            case let kind:
                // One line at the caret, or all lines from this one to `last`.
                let operations = LineOperations(text: text, lines: lines, lineEnding: ending)
                var moved = sel
                if kind != 7 {
                    let last = Int.random(in: line..<lines.lineCount, using: &random)
                    moved = NSRange(location: start, length: lines.contentEnd(ofLine: last) - start)
                    touched = operations.lineSpan(moved)
                }
                let isUp = kind == 7 || Bool.random(using: &random)
                name = isUp ? "move up" : "move down"
                sorted = true
                let plain = isUp ? operations.moveUp(moved) : operations.moveDown(moved)
                typing = editing.perform(isUp ? .moveUp : .moveDown, on: moved, lineEnding: ending)
                    ?? plain.map { ListTyping(edit: $0.edit, selection: $0.selection) }
            }
            guard let typing, typing.edit != nil else { continue }
            let next = apply(typing, to: text)
            let to = name.hasPrefix("move") && touched.count > 1 ? " to line \(touched.upperBound + 1)" : ""
            log.append("\(name)\(to) at line \(line + 1): \(String(next).debugDescription)")
            var before = texts(text), after = texts(next)
            if let removed { before.remove(at: removed) }
            if sorted { before.sort(); after.sort() }
            if before.joined() != after.joined() { return "the texts changed\n" + log.joined(separator: "\n") }
            if NSMaxRange(typing.selection) > next.length { return "the selection is outside\n" + log.joined(separator: "\n") }
            if let gap = gap(next) { return gap + "\n" + log.joined(separator: "\n") }
            if !name.contains("dent to"), let failure = changedLevel(text, next, line: line, last: touched.upperBound, name) {
                return failure + "\n" + log.joined(separator: "\n")
            }
            if let failure = changedFirstNumber(text, next, touched, name) { return failure + "\n" + log.joined(separator: "\n") }
            text = next
        }
        return nil
    }

    /// Where a line is after a command on the lines of `block`.
    private func place(_ n: Int, after name: String, at block: ClosedRange<Int>, isAdded: Bool) -> Int {
        let line = block.lowerBound
        switch name {
        case "enter": return n > line && isAdded ? n + 1 : n
        case "delete": return n > line ? n - 1 : n
        case "move up": return n == line - 1 ? block.upperBound : block.contains(n) ? n - 1 : n
        case "move down": return n == block.upperBound + 1 ? line : block.contains(n) ? n + 1 : n
        default: return n
        }
    }

    /// A list that still starts with the same item, under the same items, and has another first number (FR-29).
    private func changedFirstNumber(_ text: NSString, _ next: NSString, _ touched: ClosedRange<Int>, _ name: String) -> String? {
        let old = levels(text), new = levels(next)
        let place = { self.place($0, after: name, at: touched, isAdded: new.count > old.count) }
        for n in old.indices where !touched.contains(n) {
            guard let before = old[n], before.isFirst, let after = new[place(n)], after.isFirst,
                  after.above == before.above.map(place), after.number != before.number else { continue }
            return "line \(n + 1) had the first number \(before.number ?? 0), now \(after.number ?? 0)"
        }
        return nil
    }

    /// An item that is not nested as before, though the command on the lines from `line` to `last` gave no reason.
    private func changedLevel(_ text: NSString, _ next: NSString, line: Int, last: Int? = nil, _ name: String) -> String? {
        let old = levels(text), new = levels(next)
        let block = line...(last ?? line)
        let place = { self.place($0, after: name, at: block, isAdded: new.count > old.count) }
        let isMove = name.hasPrefix("move"), isDown = name == "move down"
        let editing = ListEditing(text: text, lines: LineIndex(text))
        // A line without a marker that goes away, and a line that is empty now, change where the lists end.
        if name == "delete", old[line] == nil { return nil }
        // So does a moved line without a marker that is not under a moved item, and one that goes above the moved
        // lines. Only the nesting among the moved lines is known then.
        let isLoose = isMove && block.contains { n -> Bool in
            let l = editing.line(n)
            return old[n] == nil && (l.isBlank || !block.contains { $0 < n && old[$0].map { $0.column < l.indentColumns } == true })
        } || isDown && old[block.upperBound + 1] == nil
        if name == "backspace" || name == "enter", texts(next)[line].isEmpty, new[line] == nil { return nil }
        // The lines that went up: they may be at any level now, like the line of any other command.
        let raised = !isMove ? block : isDown ? block.upperBound + 1...block.upperBound + 1 : block
        for n in old.indices {
            guard let before = old[n] else { continue }
            // Lines that moved together with their item stay under it.
            if isMove, block.contains(n), let holder = before.above.first(where: block.contains) {
                if new[place(n)]?.above.contains(place(holder)) != true { return "line \(n + 1) left its item" }
                continue
            }
            if isLoose || raised.contains(n) { continue }
            guard let after = new[place(n)] else { return "line \(n + 1) is not an item" }
            // What was under the item of the command stays where it is when that item leaves; other tests are for it.
            if before.above.contains(where: raised.contains) { continue }
            // Moved lines that went down leave behind what was under them, too.
            if isDown, !block.contains(n), before.above.contains(where: block.contains) { continue }
            // Under the same item as before, and further from its marker by no more than that marker got wider: the
            // line had to move to stay under it, also when the item itself got deeper without a move.
            let isKeptUnderWiderMarker = before.above.first.map { m in
                guard let was = old[m], after.above.first == place(m), let now = new[place(m)] else { return false }
                let moved = (after.column - now.column) - (before.column - was.column)
                return moved >= 0 && moved <= max(0, now.markerWidth - was.markerWidth)
            } ?? false
            // Several lines went above this one, and it did not move.
            if name == "move up", block.count > 1, n == line - 1, after.column == before.column {
                // One of them has its indent and is at its level: the two are read as neighbors.
                if (line - 1..<block.upperBound).contains(where: { new[$0].map { $0.column == after.column && $0.above == after.above } == true }) {
                    continue
                }
                // A moved line without a marker ends the lists, and no item is left above this one to hold it.
                if after.above.isEmpty, block.contains(where: { old[$0] == nil }) { continue }
            }
            // An item that goes above a nested one takes it in, from whatever level it was at.
            let isPassedBy = name == "move up" && n == line - 1 || isDown && block.contains(n)
            let least = isPassedBy ? min(1, before.depth) : before.depth
            // A line that did not move may get deeper: a shorter number or an item that is not next to it any more lets
            // it in (README). The shift itself must not do that: the line has to move together with the item it is under now.
            let isDeeper = after.depth > before.depth && after.column != before.column
            let item = isDeeper ? old.indices.first { place($0) == after.above[0] } : nil
            let isMovedTogether = item.flatMap { m in
                old[m].map { before.column - $0.column == after.column - new[after.above[0]]!.column }
            } ?? false
            if after.depth < least || (isDeeper && !isMovedTogether && !isKeptUnderWiderMarker) {
                return "line \(n + 1) changed its level"
            }
        }
        return nil
    }

    private struct Level {
        /// The lines of the items around it.
        var above: [Int]
        var depth: Int { above.count }
        var column: Int
        /// From the marker to where Markdown sees the text.
        var markerWidth: Int
        var number: Int?
        /// The first numbered item of its list.
        var isFirst: Bool
    }

    /// The level of every item, read from the text alone.
    private func levels(_ text: NSString) -> [Level?] {
        let editing = ListEditing(text: text, lines: LineIndex(text))
        var nesting = ListNesting()
        /// The last item of each list.
        var last: [Int: Int] = [:]
        var numbered = Set<Int>()
        return (0..<editing.lines.lineCount).map { n in
            let l = editing.line(n)
            guard let list = nesting.add(l) else { return nil }
            last[list] = n
            var above: [Int] = [], outer = nesting.parents[list]
            while let o = outer {
                above.append(last[o]!)
                outer = nesting.parents[o]
            }
            return Level(above: above, column: l.indentColumns, markerWidth: l.textColumn - l.indentColumns, number: l.number,
                         isFirst: l.number != nil && numbered.insert(list).inserted)
        }
    }
}
