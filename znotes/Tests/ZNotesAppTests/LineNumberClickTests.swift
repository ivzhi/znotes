import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

extension DecorationTestCase {
    /// Clicks at the line numbers next to `y` of the text view, as the window would: at the view under the pointer, and
    /// a double click after a single one.
    func clickNumbers(y: CGFloat, clicks: Int = 2, flags: NSEvent.ModifierFlags = [], file: StaticString = #filePath, line: UInt = #line) throws {
        let ruler = editor.ruler, content = try XCTUnwrap(window.contentView)
        let place = ruler.convert(NSPoint(x: 12, y: ruler.convert(NSPoint(x: 0, y: y), from: tv).y), to: nil)
        for n in 1...clicks {
            let hit = try XCTUnwrap(content.hitTest(content.superview!.convert(place, from: nil)), file: file, line: line)
            XCTAssertTrue(hit === ruler, "\(hit) is under the pointer", file: file, line: line)
            func event(_ type: NSEvent.EventType) -> NSEvent { mouse(type, tv.convert(place, from: nil), clicks: n, flags: flags) }
            window.events = [event(.leftMouseUp)]
            hit.mouseDown(with: event(.leftMouseDown))
            window.events = []
        }
        settle()
    }

    /// The rows on the screen that belong to the line and take place.
    func rows(ofLine line: Int) -> [DrawnRow] {
        tv.visibleRows().filter { $0.height >= 1 && editor.lineIndex.line(at: $0.range.location) == line }
    }

    /// Double-clicks next to the n-th row of the line.
    func clickNumber(ofLine l: Int, row: Int = 0, clicks: Int = 2, flags: NSEvent.ModifierFlags = [], file: StaticString = #filePath, line: UInt = #line) throws {
        let rows = rows(ofLine: l)
        guard rows.indices.contains(row) else { return XCTFail("line \(l) has \(rows.count) rows on the screen", file: file, line: line) }
        try clickNumbers(y: (rows[row].minY + rows[row].maxY) / 2, clicks: clicks, flags: flags, file: file, line: line)
    }

    var selectedText: String { tv.text.substring(with: tv.selectedRange()) }
    var scrollY: CGFloat { editor.scrollView.contentView.bounds.minY }

    func scroll(to y: CGFloat) {
        let clip = editor.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: y))
        editor.scrollView.reflectScrolledClipView(clip)
        settle()
    }
}

/// A double click at a line number selects the line.
final class LineNumberClickTests: DecorationTestCase {
    func testSelectsTheLineWithItsBreak() throws {
        for (name, br) in [("LF", "\n"), ("CRLF", "\r\n"), ("CR", "\r")] {
            make(["one", "two", "", "last"].joined(separator: br))
            try clickNumber(ofLine: 1)
            XCTAssertEqual(tv.selectedRange(), NSRange(location: 3 + br.utf16.count, length: 3 + br.utf16.count), name)
            try clickNumber(ofLine: 2)
            XCTAssertEqual(selectedText, br, "\(name): an empty line")
            try clickNumber(ofLine: 3)
            XCTAssertEqual(selectedText, "last", "\(name): no break at the end")
            try clickNumber(ofLine: 0)
            XCTAssertEqual(selectedText, "one" + br, name)
        }
    }

    func testEmptyLastLineGetsTheCaret() throws {
        make("one\ntwo\n")
        try clickNumber(ofLine: 2)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 8, length: 0))
    }

    func testEveryRowOfAWrappedLine() throws {
        let long = String(repeating: "word ", count: 60) + "\n"
        make("one\n" + long + "end")
        let count = rows(ofLine: 1).count
        XCTAssertGreaterThan(count, 2)
        for row in 0..<count {
            select(0)
            try clickNumber(ofLine: 1, row: row)
            XCTAssertEqual(selectedText, long, "row \(row)")
        }
    }

    func testVeryLongLine() throws {
        let long = String(repeating: "word ", count: 5_000) + "\n"
        make("one\n" + long + "end")
        try clickNumber(ofLine: 1)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 4, length: long.utf16.count))
        // In the middle no number is on the screen, and TextKit has another piece of the line there.
        select(0)
        scroll(to: tv.frame.height / 2)
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [])
        let y = scrollY
        try clickNumbers(y: tv.visibleRect.midY)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 4, length: long.utf16.count))
        XCTAssertEqual(scrollY, y)
    }

    func testScrolledFileStaysInPlace() throws {
        for wrap in [true, false] {
            var settings = AppSettings()
            settings.wrapLines = wrap
            make((0..<3_000).map { "line \($0) " + String(repeating: "abc ", count: $0 * 7 % 60) + "\n" }.joined(), settings: settings)
            scroll(to: 20_005)
            let y = scrollY, shown = tv.visibleRows().filter { $0.minY >= tv.visibleRect.minY && $0.maxY <= tv.visibleRect.maxY }
            XCTAssertGreaterThan(y, 10_000)
            for row in [try XCTUnwrap(shown.first), try XCTUnwrap(shown.last)] {
                let l = editor.lineIndex.line(at: row.range.location)
                try clickNumbers(y: (row.minY + row.maxY) / 2)
                XCTAssertTrue(selectedText.hasPrefix("line \(l) ") && selectedText.hasSuffix("\n"), selectedText)
                XCTAssertEqual(tv.selectedRange().location, editor.lineIndex.start(ofLine: l))
                XCTAssertEqual(scrollY, y, "wrap \(wrap)")
            }
        }
    }

    func testTextGetsTheFocus() throws {
        make("one\ntwo\nthree")
        tv.pasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        defer { tv.pasteboard.releaseGlobally() }
        window.makeFirstResponder(nil)
        XCTAssertFalse(window.firstResponder === tv)
        try clickNumber(ofLine: 1)
        XCTAssertTrue(window.firstResponder === tv)
        XCTAssertTrue(tv.writeSelection(to: tv.pasteboard, types: tv.writablePasteboardTypes))
        XCTAssertEqual(tv.pasteboard.string(forType: .string), "two\n")
        type("x")
        XCTAssertEqual(tv.string, "one\nxthree")
        try clickNumber(ofLine: 0)
        grouped { tv.deleteForward(nil) }
        XCTAssertEqual(tv.string, "xthree")
    }

    func testOtherSelectionsAreGone() throws {
        make("one\ntwo\nthree\nfour")
        tv.setSelections([NSRange(location: 0, length: 0), NSRange(location: 5, length: 1)])
        XCTAssertTrue(tv.hasMultiSelection)
        try clickNumber(ofLine: 2)
        XCTAssertFalse(tv.hasMultiSelection)
        XCTAssertEqual(tv.allSelectionRanges, [NSRange(location: 8, length: 6)])
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 2, headColumn: 3))
        try clickNumber(ofLine: 1)
        XCTAssertNil(tv.block)
        XCTAssertEqual(tv.allSelectionRanges, [NSRange(location: 4, length: 4)])
    }

    /// The letters an input method has not finished stay, and the line is the one with them.
    func testUnfinishedInput() throws {
        make("one\ntwo\n", caret: 1)
        grouped { tv.setMarkedText("ab", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        settle()
        try clickNumber(ofLine: 1)
        XCTAssertFalse(tv.hasMarkedText())
        XCTAssertEqual(tv.string, "oabne\ntwo\n")
        XCTAssertEqual(selectedText, "two\n")
    }

    func testNothingUnderTheLastLine() throws {
        make("one\ntwo", caret: 1)
        window.makeFirstResponder(nil)
        let focus = window.firstResponder
        try clickNumbers(y: try XCTUnwrap(tv.visibleRows().last).maxY + 30)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertTrue(window.firstResponder === focus)
    }

    func testOtherClicksChangeNothing() throws {
        make("one\ntwo\nthree", caret: 1)
        try clickNumber(ofLine: 1, clicks: 1)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 1, length: 0))
        for flags in [NSEvent.ModifierFlags.shift, .command, .option] {
            try clickNumber(ofLine: 1, flags: flags)
            XCTAssertEqual(tv.selectedRange(), NSRange(location: 1, length: 0))
        }
        // The third click of a triple one keeps what the second selected.
        try clickNumber(ofLine: 1, clicks: 3)
        XCTAssertEqual(selectedText, "two\n")
    }

    /// A line that a plugin hides has no row: the click goes to the one that is seen there.
    func testHiddenLine() throws {
        make("one\nsecret\nthree\n")
        set([Decoration(.hide, range("secret"), reveal: .never)])
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [0, 2])
        try clickNumber(ofLine: 2)
        XCTAssertEqual(selectedText, "three\n")
        try clickNumber(ofLine: 0)
        XCTAssertEqual(selectedText, "one\n")
    }
}

/// The same in the WYSIWYG mode of the Markdown plugin: the line of the source with its markup.
final class LineNumberClickWysiwygTests: TableTestCase {
    func testLineWithMarkup() throws {
        try open("one\n\n## **Title** *x*\n\n- [ ] item\n\nend\n")
        XCTAssertTrue(isHidden(range("## ").location))
        try clickNumber(ofLine: 2)
        XCTAssertEqual(selectedText, "## **Title** *x*\n")
        try clickNumber(ofLine: 4)
        XCTAssertEqual(selectedText, "- [ ] item\n")
    }

    func testOtherModes() throws {
        for mode in ["mode-source", "mode-split"] {
            try open("one\n\n## **Title** *x*\n\nend\n")
            run(mode)
            XCTAssertEqual(shownText, tv.string, mode)
            try clickNumber(ofLine: 2)
            XCTAssertEqual(selectedText, "## **Title** *x*\n", mode)
        }
    }

    func testScrolledTextStaysInPlace() throws {
        try open(String(repeating: "## **Title**\n\nSome *text* here.\n\n", count: 300))
        scroll(to: 4_000)
        let l = try XCTUnwrap(editor.ruler.visibleLines().first { editor.lineIndex.contentRange(ofLine: $0.line).length > 0 && $0.row.minY > tv.visibleRect.minY + 50 }).line
        let before = y(ofLine: l)
        try clickNumber(ofLine: l)
        XCTAssertEqual(tv.selectedRange().location, editor.lineIndex.start(ofLine: l))
        XCTAssertEqual(y(ofLine: l), before, accuracy: 1)
    }

    func testTable() throws {
        try open(Self.text)
        let grid = try XCTUnwrap(grid), frame = grid.frame
        for y in [frame.minY + grid.headerHeight / 2, frame.maxY - 6] {
            select(0)
            try clickNumbers(y: y)
            XCTAssertEqual(selectedText, "| a | b |\n", "the number of a table is that of its first line")
            XCTAssertNil(self.grid, "a selection wider than a cell shows the source of the table")
            XCTAssertTrue(window.firstResponder === tv)
        }
        try clickNumber(ofLine: 7)
        XCTAssertEqual(selectedText, "end\n")
    }

    func testOpenCell() throws {
        try open(Self.text)
        enter(after: "| c")
        try clickNumber(ofLine: 0)
        XCTAssertEqual(selectedText, "one\n")
        XCTAssertNil(cellEditor)
        XCTAssertTrue(window.firstResponder === tv)
        // The line of the table itself.
        enter(after: "| c")
        try clickNumber(ofLine: 2)
        XCTAssertEqual(selectedText, "| a | b |\n")
        XCTAssertTrue(window.firstResponder === tv)
        // Unfinished letters go into the cell and move the lines under it.
        enter(after: "| c")
        try compose("xy")
        doc.undoManager.beginUndoGrouping()
        try clickNumber(ofLine: 7)
        doc.undoManager.endUndoGrouping()
        XCTAssertTrue(tv.string.contains("| cxy | d |"))
        XCTAssertEqual(selectedText, "end\n")
        try write("z")
        XCTAssertTrue(tv.string.hasSuffix("\n\nz"))
    }
}
