import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The restored place is put back for a moment while TextKit corrects its estimates, but never against the user.
final class ScrollRestoreTests: XCTestCase {
    private var doc: Document!
    private var editor: EditorController!
    private var window: NSWindow!
    private var clip: NSClipView { editor.scrollView.contentView }

    /// 5000 lines, restored at the line 3000.
    private func restore(_ top: ScrollAnchor? = ScrollAnchor(line: 3000, column: 0, dy: 4), scrollY: Double = 0, caret: Int = 0) {
        doc = Document(text: (0..<5000).map { "line \($0)" }.joined(separator: "\n"))
        doc.restoredTop = top
        doc.restoredScrollY = scrollY
        doc.restoredSelection = NSRange(location: caret, length: 0)
        doc.wasShown = true
        editor = doc.makeEditorIfNeeded(settings: AppSettings())
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        editor.restoreViewState()
        window.display()
    }

    override func tearDown() { window?.close() }

    private func spin(_ seconds: TimeInterval = 0.5) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func scroll(by points: CGFloat) { editor.scroll(toY: clip.bounds.minY + points) }

    func testTheSavedRowIsAtTheTop() throws {
        restore()
        spin()
        let top = try XCTUnwrap(doc.top)
        XCTAssertEqual([top.line, top.column], [3000, 0])
        XCTAssertEqual(top.dy, 4, accuracy: 1)
        XCTAssertTrue(editor.isAtRestoredScroll)
    }

    /// AppKit itself moves the view by a point or so: the row is put back.
    func testASmallShiftIsNotScrolling() throws {
        restore()
        scroll(by: 3)
        spin()
        XCTAssertEqual(try XCTUnwrap(doc.top).dy, 4, accuracy: 1)
    }

    func testScrollingStopsTheChecks() throws {
        restore()
        scroll(by: 200)
        let y = clip.bounds.minY
        spin()
        XCTAssertEqual(clip.bounds.minY, y)
        XCTAssertFalse(editor.isAtRestoredScroll)
        XCTAssertGreaterThan(try XCTUnwrap(doc.top).line, 3005)
    }

    /// The wheel by three points, less than a row.
    func testTheWheelStopsTheChecks() {
        restore()
        scroll(by: 3)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: editor.scrollView)
        let y = clip.bounds.minY
        spin()
        XCTAssertEqual(clip.bounds.minY, y)
        XCTAssertFalse(editor.isAtRestoredScroll)
    }

    func testTypingAndMovingTheCaretStopTheChecks() {
        for type in [true, false] {
            restore()
            let shown = editor.textView.visibleRows().first!.range.location
            editor.textView.setSelectedRange(NSRange(location: shown + 30, length: 0))
            if type { editor.textView.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            scroll(by: 3)
            let y = clip.bounds.minY
            spin()
            XCTAssertEqual(clip.bounds.minY, y, type ? "typed" : "moved")
            // After an edit the saved line may be another one: nobody goes there again, such as a panel that appears.
            XCTAssertEqual(editor.isAtRestoredScroll, !type)
            window.close()
        }
    }

    /// The start of the file is a place too, although the caret is elsewhere.
    func testTheStartOfTheFileStays() {
        restore(ScrollAnchor(line: 0, column: 0, dy: -6), caret: 30_000)
        spin()
        XCTAssertEqual(clip.bounds.minY, 0, accuracy: 1)
    }

    /// An older session at the start of a file, or a file opened just now: the caret is shown.
    func testWithoutAPlaceTheCaretIsShown() {
        restore(nil, caret: 30_000)
        spin()
        XCTAssertTrue(NSLocationInRange(30_000, doc.pluginVisibleRange()!))
    }

    /// The height of an older session turns into a row at once and stays it.
    func testAnOlderSessionHasOnlyAHeight() throws {
        restore(nil, scrollY: 2000)
        let top = try XCTUnwrap(doc.restoredTop)
        spin()
        XCTAssertEqual(try XCTUnwrap(doc.top).line, top.line)
        XCTAssertGreaterThan(top.line, 50)
    }

    /// The file could not be read at launch: the place waits for it.
    func testPlaceWaitsForAFileThatWasNotRead() {
        let doc = Document(fileURL: URL(fileURLWithPath: "/nowhere/a.txt"))
        doc.needsLoadFromDisk = true
        doc.restoredScrollY = 2000
        let editor = doc.makeEditorIfNeeded(settings: AppSettings())
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        editor.restoreViewState()
        XCTAssertNil(doc.restoredTop)
    }

    /// A plugin selects text in a tab nobody has opened yet: at the start of the text the selection wins, as before.
    func testSelectionByAPluginInATabNotShownYet() {
        let doc = Document(text: "abc")
        for (y, kept) in [(0.0, false), (500, true)] {
            doc.restoredTop = ScrollAnchor(line: 0, column: 0, dy: 0)
            doc.restoredScrollY = y
            doc.pluginSetSelection([NSRange(location: 2, length: 0)])
            XCTAssertEqual(doc.restoredTop != nil, kept)
        }
    }

    // MARK: A hidden tab

    /// A long text with lines of different lengths, scrolled to its middle and hidden the way a window hides a tab. Then
    /// TextKit estimates its heights anew: the same height is another line.
    private func hideScrolled(estimatesChange: Bool = true) throws -> ScrollAnchor {
        doc = Document(text: (0..<40_000).map { "line \($0) " + String(repeating: "abc def ", count: $0 * 7 % 17) }.joined(separator: "\n"))
        doc.wasShown = true
        editor = doc.makeEditorIfNeeded(settings: AppSettings())
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        show()
        window.display()
        editor.scroll(toY: (editor.textView.frame.height - 400) * 0.6)
        spin(0.2)
        let shown = try XCTUnwrap(doc.top)
        XCTAssertGreaterThan(shown.line, 10_000)
        editor.willHide()
        editor.scrollView.removeFromSuperview()
        if estimatesChange { try estimateAgain() }
        return shown
    }

    private func show() {
        editor.scrollView.frame = window.contentView!.bounds
        window.contentView!.addSubview(editor.scrollView)
        editor.willShow()
    }

    private func estimateAgain() throws {
        let manager = try XCTUnwrap(editor.textView.textLayoutManager), y = clip.bounds.minY
        manager.invalidateLayout(for: manager.documentRange)
        editor.textView.layoutViewport()
        XCTAssertEqual(clip.bounds.minY, y)
    }

    private func drawnTop() throws -> (line: Int, column: Int) {
        let row = try XCTUnwrap(editor.textView.visibleRows().first), line = editor.lineIndex.line(at: row.range.location)
        return (line, row.range.location - editor.lineIndex.start(ofLine: line))
    }

    func testAHiddenTabKeepsItsRow() throws {
        let shown = try hideScrolled(), drawn = try drawnTop()
        XCTAssertNotEqual(drawn.line, shown.line, "the estimates did not change: the test checks nothing")
        XCTAssertEqual(doc.top, shown)
        doc.keepViewState() // closed, or its window
        XCTAssertEqual(doc.restoredTop, shown)
    }

    func testAHiddenTabIsShownAtItsRow() throws {
        let shown = try hideScrolled()
        show()
        spin()
        XCTAssertEqual(try drawnTop().line, shown.line)
        XCTAssertEqual(try drawnTop().column, shown.column)
        XCTAssertEqual(try XCTUnwrap(doc.top).dy, shown.dy, accuracy: 1)
        // From here on the user scrolls.
        scroll(by: 400)
        XCTAssertGreaterThan(try XCTUnwrap(doc.top).line, shown.line)
    }

    /// Nothing has moved: showing the tab scrolls nothing.
    func testShowingATabDoesNotScroll() throws {
        _ = try hideScrolled(estimatesChange: false)
        let y = clip.bounds.minY
        show()
        spin(0.2)
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5) // a whole pixel
    }

    /// Lines added above by a plugin or by another program move the row down with its text.
    func testTheRowOfAHiddenTabMovesWithTheText() throws {
        let shown = try hideScrolled()
        editor.textView.textStorage!.replaceCharacters(in: NSRange(location: 0, length: 0), with: "a\nb\nc\n")
        XCTAssertEqual(try XCTUnwrap(doc.top).line, shown.line + 3)
        XCTAssertEqual(try XCTUnwrap(doc.top).column, shown.column)
    }

    private func line(_ n: Int) -> NSRange { editor.lineIndex.contentRange(ofLine: n) }

    /// Several edits at once: the storage names only the range from the first to the last, and the row is inside it.
    func testEditsAroundTheRowOfAHiddenTab() throws {
        let shown = try hideScrolled()
        doc.pluginApply([(NSRange(location: 0, length: 0), "a\nb\n"), (line(39_999), "the end")], undoName: "Edit")
        try estimateAgain()
        XCTAssertEqual(try XCTUnwrap(doc.top).line, shown.line + 2)
        XCTAssertEqual(try XCTUnwrap(doc.top).column, shown.column)
        show()
        spin()
        XCTAssertEqual(try drawnTop().line, shown.line + 2)
    }

    /// A plugin that formats a file replaces all of it.
    func testReplacingAllOfAHiddenTabKeepsTheLine() throws {
        let shown = try hideScrolled()
        doc.pluginApply([(NSRange(location: 0, length: doc.text.utf16.count), doc.text.replacingOccurrences(of: "abc", with: "xyz"))], undoName: "Format")
        try estimateAgain()
        XCTAssertEqual(try XCTUnwrap(doc.top).line, shown.line)
        XCTAssertEqual(try XCTUnwrap(doc.top).column, shown.column)
        show()
        spin()
        XCTAssertEqual(try drawnTop().line, shown.line)
        XCTAssertEqual(try drawnTop().column, shown.column)
    }

    /// The text gets so much shorter that its end is above the height the tab was scrolled to.
    func testTheRowOfAHiddenTabWhenMostOfTheTextAboveIsRemoved() throws {
        let shown = try hideScrolled(), removed = shown.line - 1_000
        doc.pluginApply([(NSRange(location: 0, length: editor.lineIndex.start(ofLine: removed)), "")], undoName: "Remove")
        XCTAssertEqual(try XCTUnwrap(doc.top).line, 1_000)
        show()
        spin()
        XCTAssertEqual(try drawnTop().line, 1_000)
    }

    func testMovingAHiddenPlaceByEdits() {
        func moved(_ offset: Int, _ edits: TextEdit...) -> Int {
            var top = HiddenTop(offset: offset, dy: 0, y: 0)
            top.move(byEdits: edits)
            return top.offset
        }
        let r = { (a: Int, b: Int) in NSRange(location: a, length: b) }
        XCTAssertEqual(moved(50, TextEdit(r(0, 10), "abc"), TextEdit(r(90, 5), "")), 43)
        XCTAssertEqual(moved(50, TextEdit(r(50, 0), "abc")), 50, "put in at the row: it starts there")
        XCTAssertEqual(moved(50, TextEdit(r(40, 10), "")), 40, "ends at the row")
        XCTAssertEqual(moved(50, TextEdit(r(0, 0), "ab"), TextEdit(r(40, 20), "123456789012345")), 52)
        XCTAssertEqual(moved(50, TextEdit(r(0, 0), "ab"), TextEdit(r(40, 20), "123")), 45, "not past the replacement")
        XCTAssertEqual(moved(0, TextEdit(r(0, 5), "")), 0)
    }

    /// Read again from the disk: the line of the same number, as in the tab on the screen.
    func testAReplacedTextOfAHiddenTabKeepsTheLine() throws {
        let shown = try hideScrolled()
        editor.replaceAllText("new\n" + doc.text)
        try estimateAgain()
        XCTAssertEqual(try XCTUnwrap(doc.top).line, shown.line)
    }

    /// A plugin scrolls the hidden tab: that is its place now.
    func testAScrolledHiddenTabGetsANewRow() throws {
        _ = try hideScrolled()
        doc.pluginScroll(to: editor.lineIndex.start(ofLine: 500), center: false)
        XCTAssertEqual(try XCTUnwrap(doc.top).line, 500)
        try estimateAgain()
        XCTAssertEqual(try XCTUnwrap(doc.top).line, 500)
        show()
        spin(0.2)
        XCTAssertEqual(try drawnTop().line, 500)
    }
}
