import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// With wrapping on, a new width of the text gives every line other rows. The row at the top of the screen stays there.
final class TextWidthTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-width-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        EditorToolbarTests.keepAlive.append(wc!)
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func settle(_ seconds: Double = 0.03) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        wc.window?.displayIfNeeded()
    }

    /// Opens the text scrolled to its middle, `above` points into a row.
    private func open(_ text: String, above: CGFloat = 5) -> EditorController {
        let d = app.makeUntitledDocument(text: text)
        EditorToolbarTests.keepAlive.append(d)
        wc.addDocument(d)
        wc.showWindow(nil)
        settle()
        let e = d.editor!
        e.scroll(toY: (e.textView.frame.height - e.scrollView.contentView.bounds.height) / 2)
        settle(0.1)
        e.scroll(toY: top(e).minY + above)
        settle(0.1)
        return e
    }

    private func top(_ e: EditorController) -> DrawnRow { e.textView.visibleRows().first! }

    private func resize(_ width: CGFloat) {
        var f = wc.window!.frame
        f.size.width = width
        wc.window!.setFrame(f, display: true)
    }

    /// Runs `change` and checks that the character that began the top row is in the top row, at once and later.
    private func check(_ e: EditorController, _ offset: Int, _ what: String, file: StaticString = #filePath, line: UInt = #line,
                       after change: () -> Void) {
        change()
        for wait in [0, 0.03, 0.2] {
            settle(wait)
            let row = top(e)
            guard NSLocationInRange(offset, row.range) else {
                let (was, now) = (e.lineIndex.line(at: offset), e.lineIndex.line(at: row.range.location))
                return XCTFail("\(what), \(wait) s later: line \(now + 1) instead of \(was + 1) (\(row.range), \(offset))", file: file, line: line)
            }
        }
    }

    private func forBothTexts(above: CGFloat = 5, _ body: (EditorController, String) -> Void) {
        for (name, text) in [("html", ViewportTests.html), ("big", ViewportTests.big)] { body(open(text, above: above), "\(name), \(above) above") }
    }

    func testWindowWidth() {
        forBothTexts { e, name in
            let offset = top(e).range.location
            for width in [600, 1000, 420, 800] as [CGFloat] { check(e, offset, "\(name), \(width)") { resize(width) } }
        }
    }

    /// The edge of the window is dragged: many small steps there and back. No step may move the text by a row, or they add up.
    /// The top row is seen whole, by a half, or only its last points: then a small error loses it.
    func testWindowWidthInManySmallSteps() {
        for above in [0, 7, 13] as [CGFloat] { manySmallSteps(above) }
    }

    private func manySmallSteps(_ points: CGFloat) {
        forBothTexts(above: points) { e, name in
            let offset = top(e).range.location, above = e.scrollView.contentView.bounds.minY - top(e).minY
            var widths = Array(stride(from: 797, through: 503, by: -7))
            widths += widths.reversed()
            for (i, width) in widths.enumerated() {
                resize(CGFloat(width))
                if i % 5 == 0 { settle(0.01) }
                let row = top(e)
                guard NSLocationInRange(offset, row.range) else {
                    return XCTFail("\(name), step \(i), \(width): line \(e.lineIndex.line(at: row.range.location) + 1) instead of \(e.lineIndex.line(at: offset) + 1)")
                }
            }
            check(e, offset, "\(name), at the end") { resize(800) }
            XCTAssertEqual(e.scrollView.contentView.bounds.minY - top(e).minY, above, accuracy: 1.5, "\(name): the place inside the row")
        }
    }

    func testLineNumbers() {
        forBothTexts { e, name in
            let offset = top(e).range.location
            for i in 1...4 { check(e, offset, "\(name), switch \(i)") { app.toggleLineNumbers(nil) } }
        }
    }

    func testFolderPanelOpensAndCloses() {
        forBothTexts { e, name in
            let offset = top(e).range.location
            for i in 1...4 { check(e, offset, "\(name), switch \(i)") { wc.toggleTree(nil) } }
        }
    }

    func testFolderPanelIsDragged() {
        wc.toggleTree(nil)
        forBothTexts { e, name in
            let offset = top(e).range.location
            let widths = Array(stride(from: 200, through: 400, by: 7))
            for width in widths + widths.reversed() {
                wc.treeSplit.setPosition(CGFloat(width), ofDividerAt: 0)
                wc.window?.displayIfNeeded()
                let row = top(e)
                guard NSLocationInRange(offset, row.range) else {
                    return XCTFail("\(name), \(width): line \(e.lineIndex.line(at: row.range.location) + 1) instead of \(e.lineIndex.line(at: offset) + 1)")
                }
            }
            check(e, offset, "\(name), at the end") {}
        }
    }

    func testOnlyTheVisibleTextIsLaidOut() {
        forBothTexts { e, name in
            let counts = [780, 790, 600, 1000, 800].map { width -> Int in
                let before = InvisiblesLayoutFragment.layouts
                resize(CGFloat(width))
                settle()
                return InvisiblesLayoutFragment.layouts - before
            }
            XCTAssertLessThanOrEqual(counts.max()!, 2_000, "\(name): \(counts)")
        }
    }

    // MARK: What must not change

    /// Without wrapping the rows do not depend on the width: the height stays to the point.
    func testWithoutWrappingNothingMoves() {
        app.toggleWrapLines(nil)
        forBothTexts { e, name in
            let y = e.scrollView.contentView.bounds.minY, offset = top(e).range.location
            for width in [600, 1000, 800] as [CGFloat] {
                check(e, offset, "\(name), \(width)") { resize(width) }
                XCTAssertEqual(e.scrollView.contentView.bounds.minY, y, accuracy: 0.5, "\(name), \(width)")
            }
            check(e, offset, "\(name), numbers") { app.toggleLineNumbers(nil) }
            XCTAssertEqual(e.scrollView.contentView.bounds.minY, y, accuracy: 0.5, "\(name), numbers")
        }
    }

    func testTheStartOfTheFileStays() {
        let e = open(ViewportTests.html)
        e.scroll(toY: 0)
        settle()
        for width in [600, 800] as [CGFloat] {
            resize(width)
            settle()
            XCTAssertEqual(e.scrollView.contentView.bounds.minY, 0)
        }
        wc.toggleTree(nil)
        settle()
        XCTAssertEqual(e.scrollView.contentView.bounds.minY, 0)
    }

    /// At the end of the file a wider text has fewer rows: the old top row cannot stay, and nothing empty is shown below.
    func testNothingEmptyBelowTheEndOfTheFile() {
        func paragraphs(_ count: Int) -> String {
            (0..<count).map { "paragraph \($0) " + String(repeating: "some words ", count: 40) }.joined(separator: "\n")
        }
        func toTheEnd(_ e: EditorController) {
            for _ in 0..<3 {
                e.scroll(toY: max(0, e.textView.frame.height - e.scrollView.contentView.bounds.height))
                settle()
            }
        }
        func checkEnd(_ e: EditorController, _ what: String) {
            for wait in [0, 0.03, 0.2] {
                settle(wait)
                let clip = e.scrollView.contentView
                XCTAssertLessThanOrEqual(clip.bounds.maxY, max(e.textView.frame.maxY + clip.contentInsets.bottom, clip.bounds.height) + 1, "\(what), \(wait) s later")
                // The height of the view is an estimate: the last row that is drawn counts, too.
                let last = e.textView.visibleRows().last!
                XCTAssertEqual(NSMaxRange(last.range), e.textView.text.length, "\(what): the end is on the screen")
                XCTAssertLessThanOrEqual(clip.bounds.maxY - last.maxY, 40, "\(what), \(wait) s later: empty below the text")
            }
        }
        for (name, text, narrow, wide) in [("12 paragraphs", paragraphs(12), 420, 1300), ("2000 paragraphs", paragraphs(2_000), 420, 1300),
                                           ("html", ViewportTests.html + "end", 500, 1000)] as [(String, String, CGFloat, CGFloat)] {
            resize(narrow)
            let e = open(text)
            toTheEnd(e)
            resize(wide)
            checkEnd(e, "\(name), wider")
        }
        resize(800)
        wc.toggleTree(nil)
        wc.treeSplit.setPosition(400, ofDividerAt: 0)
        let e = open(paragraphs(14))
        toTheEnd(e)
        wc.toggleTree(nil)
        checkEnd(e, "the folder panel is closed")
    }

    /// The row kept for the last width is forgotten when the user scrolls.
    func testAfterScrollingTheNewRowStays() {
        let e = open(ViewportTests.html)
        resize(600)
        settle()
        e.scroll(toY: e.scrollView.contentView.bounds.minY + 40)
        settle()
        check(e, top(e).range.location, "scrolled a little") { resize(700) }
        e.goTo(line: 7_000)
        settle()
        check(e, top(e).range.location, "another place") { resize(800) }
    }

    /// The line somebody asks for right after the change of the width is shown, not the old place.
    func testGoToAfterTheChangeWins() {
        let e = open(ViewportTests.html)
        var f = wc.window!.frame
        f.size.width = 600
        wc.window!.setFrame(f, display: false)
        e.goTo(line: 7_000)
        settle(0.2)
        XCTAssertTrue(TestHooks.linesOnScreen(e).contains { $0.line == 6_999 })
    }

    // MARK: The line numbers get one digit more or less in the middle of an edit

    /// `count` lines; some of them take several rows.
    private static func lines(_ count: Int) -> String {
        (0..<count).map { "line \($0) " + String(repeating: "abc def ", count: $0 * 7 % 23) }.joined(separator: "\n")
    }

    /// Every edit that takes the number of lines over a power of ten: the text around the caret stays on the screen.
    private func checkEdits(lines count: Int, wrap: Bool, file: StaticString = #filePath, line: UInt = #line) {
        if app.settings.wrapLines != wrap { app.toggleWrapLines(nil) }
        let e = open(Self.lines(count)), tv = e.textView
        wc.window?.makeFirstResponder(tv)
        func edit(_ what: String, to lines: Int, _ change: () -> Void) {
            let offset = top(e).range.location, thickness = e.ruler.ruleThickness
            let name = "\(count) lines, wrap \(wrap), \(what)"
            check(e, offset, name, file: file, line: line, after: change)
            XCTAssertEqual(e.lineIndex.lineCount, lines, name, file: file, line: line)
            if wrap { XCTAssertEqual(tv.frame.width, tv.visibleWidth, "\(name): the text reaches the right edge", file: file, line: line) }
            if lines > 1_000 || thickness > 40 { XCTAssertNotEqual(e.ruler.ruleThickness, thickness, name, file: file, line: line) }
            let caret = tv.selectedRange().location
            XCTAssertTrue(tv.visibleRows().contains { NSLocationInRange(caret, $0.range) || caret == NSMaxRange($0.range) },
                          "\(name): the caret is on the screen", file: file, line: line)
        }
        let rows = Array(tv.visibleRows())
        tv.setSelectedRange(NSRange(location: NSMaxRange(rows[rows.count / 2].paragraph) - 1, length: 0))
        settle()
        edit("Enter", to: count + 1) { tv.insertNewline(nil) }
        edit("Backspace", to: count) { tv.deleteBackward(nil) }
        tv.breakUndoCoalescing()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("\npasted\nlines", forType: .string)
        tv.pasteboard = pasteboard
        edit("paste", to: count + 2) { tv.paste(nil) }
        edit("undo", to: count) { e.document.undoManager.undo() }
        edit("redo", to: count + 2) { e.document.undoManager.redo() }
        edit("second undo", to: count) { e.document.undoManager.undo() }
    }

    func testOneMoreDigitInTheLineNumbers999() { for wrap in [true, false] { checkEdits(lines: 999, wrap: wrap) } }
    func testOneMoreDigitInTheLineNumbers9999() { for wrap in [true, false] { checkEdits(lines: 9_999, wrap: wrap) } }
    func testOneMoreDigitInTheLineNumbers99999() { for wrap in [true, false] { checkEdits(lines: 99_999, wrap: wrap) } }

    /// The narrower text has more rows above the caret: in the last row of the screen it must not get below the edge.
    func testOneMoreDigitWithTheCaretInTheLastRow() {
        func lines(_ count: Int, _ length: Int) -> String { [String](repeating: String(repeating: "x", count: length), count: count).joined(separator: "\n") }
        // A window in which one more digit takes the place of the last character of a row.
        let before = open(lines(9_999, 300)), after = open(lines(10_000, 300))
        func inRow(_ e: EditorController) -> Int {
            wc.activate(wc.documents.firstIndex { $0 === e.document }!)
            settle()
            return top(e).range.length
        }
        let width = stride(from: 800, to: 812, by: 1).first { resize($0); return inRow(before) > inRow(after) }
        XCTAssertNotNil(width)
        // One row each, full to the last character: with one more digit every line takes two.
        for text in [Self.lines(9_999), lines(9_999, inRow(before))] {
            let e = open(text), tv = e.textView
            wc.window?.makeFirstResponder(tv)
            // Enter takes the caret to the last row that is seen whole.
            let row = tv.visibleRows().filter { $0.maxY <= tv.visibleRect.maxY }.suffix(2).first!
            tv.setSelectedRange(NSRange(location: row.range.location, length: 0))
            tv.insertNewline(nil)
            for wait in [0.01, 0.03, 0.2] {
                settle(wait)
                XCTAssertEqual(e.lineIndex.lineCount, 10_000)
                let caret = tv.selectedRange().location
                guard let row = tv.visibleRows().first(where: { NSLocationInRange(caret, $0.range) }) else {
                    XCTFail("the caret is off the screen, \(wait) s later")
                    continue
                }
                XCTAssertLessThanOrEqual(row.maxY, tv.visibleRect.maxY + 1, "\(wait) s later")
                XCTAssertGreaterThanOrEqual(row.minY, tv.visibleRect.minY - 1, "\(wait) s later")
            }
        }
    }
}
