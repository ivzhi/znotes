import AppKit
import CSoftText
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Without wrapping, a jump to a place far to the right shows it, even when its line was never on the screen.
final class RevealTests: XCTestCase {
    var support: URL!
    var app: AppController!
    var wc: MainWindowController!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-reveal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        EditorToolbarTests.keepAlive.append(wc!)
        app.toggleWrapLines(nil)
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func open(_ lines: [String]) {
        let d = app.makeUntitledDocument(text: lines.joined(separator: "\n"))
        EditorToolbarTests.keepAlive.append(d)
        wc.addDocument(d)
        wc.showWindow(nil)
        editor = d.editor!
        settle()
    }

    private func settle(_ seconds: Double = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        wc.window?.displayIfNeeded()
    }

    private func location(line: Int, column: Int) -> Int { editor.lineIndex.start(ofLine: line - 1) + column - 1 }

    /// The character at `location` is on the screen, right of the line numbers.
    private func assertShown(_ location: Int, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        settle()
        guard let place = tv.caretRect(at: location) else { return XCTFail("no place \(what)", file: file, line: line) }
        let clip = editor.scrollView.contentView
        // The text view does not always start at the clip view's zero.
        let r = clip.convert(place, from: tv)
        let left = clip.bounds.minX + clip.contentInsets.left, right = clip.bounds.maxX - clip.contentInsets.right
        XCTAssertGreaterThanOrEqual(r.minX, left, "left of the screen \(what)", file: file, line: line)
        XCTAssertLessThanOrEqual(r.minX, right - 1, "right of the screen \(what)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(r.midY, clip.bounds.minY, "above \(what)", file: file, line: line)
        XCTAssertLessThanOrEqual(r.midY, clip.bounds.maxY, "below \(what)", file: file, line: line)
    }

    /// The view is scrolled to the start of the lines.
    private func assertAtLineStart(file: StaticString = #filePath, line: UInt = #line) {
        let clip = editor.scrollView.contentView
        XCTAssertEqual(clip.bounds.minX, tv.frame.minX - clip.contentInsets.left, accuracy: 0.5, file: file, line: line)
    }

    private func short(_ count: Int) -> [String] { Array(repeating: "short", count: count) }
    private func long(_ count: Int, _ tail: String = "needle") -> String { String(repeating: "x", count: count) + tail + " end" }

    /// The line was never on the screen.
    func testGoToAPlaceInALineNotShownYet() {
        open(short(200) + [long(3_000)] + short(200))
        editor.goTo(line: 201, column: 3_001)
        assertShown(location(line: 201, column: 3_001))
        // Back to the start of that line: it is all there, not under the numbers.
        editor.goTo(line: 201, column: 1)
        assertShown(location(line: 201, column: 1))
        assertAtLineStart()
        // And from the top of the text again.
        editor.goTo(line: 1)
        assertShown(0)
        editor.goTo(line: 201, column: 3_001)
        assertShown(location(line: 201, column: 3_001))
    }

    /// The widest line is gone, and the other long one has been shown only before that.
    func testGoToAnotherLongLineAfterTheWidestWasDeleted() {
        open(short(10) + [long(5_000)] + short(200) + [long(3_000)] + short(200))
        editor.goTo(line: 212, column: 1)
        settle()
        editor.goTo(line: 11, column: 1)
        settle()
        XCTAssertGreaterThan(tv.frame.width, tv.caretRect(at: location(line: 11, column: 5_001))?.minX ?? .infinity)
        let widest = editor.lineIndex.start(ofLine: 10)
        tv.apply([TextEdit(NSRange(location: widest, length: editor.lineIndex.start(ofLine: 11) - widest), "")])
        settle()
        editor.goTo(line: 211, column: 3_001)
        assertShown(location(line: 211, column: 3_001))
    }

    private func find(forward: Bool) {
        let task = wc.findBar.find(forward: forward)
        var done = false
        Task { @MainActor in await task?.value; done = true }
        let deadline = Date().addingTimeInterval(5)
        while !done && Date() < deadline { settle(0.01) }
        settle()
    }

    /// As in the editor shown at the first launch: the view starts under the line numbers, at minus their width.
    func testAMatchUnderTheNumbersIsShownWhenTheTextViewStartsThere() {
        open([String(repeating: "needle xx ", count: 100)])
        let clip = editor.scrollView.contentView, width = clip.contentInsets.left
        XCTAssertGreaterThan(width, 0)
        tv.setFrameOrigin(NSPoint(x: -width, y: 0))
        editor.goTo(line: 1, column: 801)
        assertShown(800)
        wc.findBar.show(replace: false)
        wc.findBar.findField.stringValue = "needle"
        // The match starts in the strip of the clip view that the line numbers cover.
        guard let place = tv.caretRect(at: 500) else { return XCTFail("no place") }
        clip.scroll(to: NSPoint(x: clip.convert(place, from: tv).minX - width / 2, y: clip.bounds.minY))
        tv.setSelectedRange(NSRange(location: 510, length: 0))
        find(forward: false)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 500, length: 6))
        assertShown(500, "its start")
        assertShown(506, "its end")
        XCTAssertEqual(tv.frame.minX, -width)
    }

    func testFindShowsMatchesFarToTheRight() {
        open(short(100) + [long(2_000)] + short(100) + ["needle"] + short(100) + [long(4_000)] + short(100))
        let text = tv.text
        var matches: [NSRange] = [], from = 0
        while true {
            let m = text.range(of: "needle", range: NSRange(location: from, length: text.length - from))
            if m.location == NSNotFound { break }
            matches.append(m)
            from = NSMaxRange(m)
        }
        XCTAssertEqual(matches.count, 3)
        let bar = wc.findBar
        bar.show(replace: false)
        bar.findField.stringValue = "needle"
        func find(_ forward: Bool, _ expected: Int) {
            self.find(forward: forward)
            XCTAssertEqual(tv.selectedRange(), matches[expected])
            assertShown(matches[expected].location, "match \(expected), its start")
            assertShown(NSMaxRange(matches[expected]), "match \(expected), its end")
        }
        find(true, 0)
        find(true, 1)
        assertAtLineStart()
        find(true, 2)
        find(false, 1)
        find(false, 0)
    }

    /// One line of 10 MB: the jump lays out only the pieces around the place.
    func testAJumpIntoAHugeLineDoesNotLayOutAllOfIt() {
        let line = String(repeating: "abcd efgh ", count: 1_000_000)
        open([line])
        let pieces = (tv.textStorage as! ZSoftTextStorage).boundaries.count
        XCTAssertGreaterThan(pieces, 2_000)
        let before = InvisiblesLayoutFragment.layouts
        editor.goTo(line: 1, column: 5_000_000)
        assertShown(4_999_999)
        XCTAssertLessThanOrEqual(InvisiblesLayoutFragment.layouts - before, 100)
    }

    func testShortLinesDoNotScrollSideways() {
        open(short(400))
        editor.goTo(line: 300, column: 6)
        assertShown(location(line: 300, column: 6))
        assertAtLineStart()
        XCTAssertLessThanOrEqual(tv.frame.width, tv.visibleWidth + 0.5)
    }
}
