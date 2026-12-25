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
        XCTAssertEqual(run(.toggle(.numbered), "- a\n  - b\n  - c\n- d"), "1. a\n  1. b\n  2. c\n2. d")
        XCTAssertEqual(run(.toggle(.numbered), "1. a\n   1. x\nb\n\nc", [2]), "1. a\n   1. x\n2. b\n\nc")
    }

    func testIndentedContinuationLinesDoNotEndTheList() {
        XCTAssertEqual(run(.toggle(.numbered), "1. a\n   more\nb", [2]), "1. a\n   more\n2. b")
    }

    func testNumbersWithMoreDigits() {
        let source = (1...11).map { "item \($0)" }.joined(separator: "\n")
        XCTAssertEqual(run(.toggle(.numbered), source), (1...11).map { "\($0). item \($0)" }.joined(separator: "\n"))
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
