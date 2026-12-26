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
}
