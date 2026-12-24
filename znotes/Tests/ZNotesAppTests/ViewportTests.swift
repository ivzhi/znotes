import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Only what is on the screen is laid out, it stays in place when the settings change, and the line numbers match it.
/// The text on the screen is taken from the views it is drawn into (`TestHooks.linesOnScreen`).
final class ViewportTests: XCTestCase {
    var support: URL!
    var app: AppController!
    var wc: MainWindowController!

    /// Lines of different lengths, about 1.2 MB: wrapped, they take from one to several rows.
    static let html = (0..<9_000).map { i in
        String(repeating: "  ", count: i % 7) + "<div class=\"c\(i)\">" + String(repeating: "word \(i % 13) ", count: i * 7 % 29) + "</div>\n"
    }.joined()
    static let big = (0..<110_000).map { i in "line \(i) " + String(repeating: "abc def ", count: i * 7 % 13) + "\n" }.joined()

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-viewport-\(UUID().uuidString)")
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

    @discardableResult
    private func add(_ text: String, to window: MainWindowController? = nil) -> EditorController {
        let d = app.makeUntitledDocument(text: text)
        EditorToolbarTests.keepAlive.append(d)
        (window ?? wc).addDocument(d)
        (window ?? wc).showWindow(nil)
        settle()
        return d.editor!
    }

    /// Lets the window draw and TextKit correct its estimates.
    private func settle(_ seconds: Double = 0.03) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        for w in app.windowControllers { w.window?.displayIfNeeded() }
    }

    private func scroll(_ e: EditorController, to y: CGFloat) {
        let clip = e.scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        e.scrollView.reflectScrolledClipView(clip)
    }

    private func jump(_ e: EditorController, to part: Double) {
        scroll(e, to: (e.textView.frame.height - e.scrollView.contentView.bounds.height) * part)
    }

    private func topLine(_ e: EditorController) -> Int { TestHooks.linesOnScreen(e).first?.line ?? -1 }

    /// Every line that starts on the screen has its number next to it, and there are no other numbers.
    private func checkNumbers(_ e: EditorController, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let visible = e.textView.visibleRect
        // Views are placed at whole pixels: a row with less than 2 points on the screen may count as visible or not.
        func inside(_ y: Double) -> Bool { y > visible.minY - 12 && y < visible.maxY - 2 }
        let text = Dictionary(uniqueKeysWithValues: TestHooks.linesOnScreen(e).map { ($0.line, $0.y) })
        let numbers = Dictionary(uniqueKeysWithValues: e.ruler.visibleLines().map {
            ($0.line, Double(e.textView.convert($0.row.origin, from: e.ruler).y))
        })
        XCTAssertGreaterThan(text.count, 2, what, file: file, line: line)
        for (l, y) in text where inside(y) {
            guard let n = numbers[l] else { return XCTFail("\(what): line \(l + 1) has no number", file: file, line: line) }
            if abs(n - y) > 1 { return XCTFail("\(what): number \(l + 1) is \(n - y) points away from its line", file: file, line: line) }
        }
        // A click goes to the line under the pointer.
        for (l, y) in text where inside(y) && y > visible.minY {
            let clicked = e.lineIndex.line(at: e.textView.characterIndexForInsertion(at: NSPoint(x: 8, y: y + 6)))
            XCTAssertEqual(clicked, l, "\(what): a click at line \(l + 1)", file: file, line: line)
        }
        for (l, y) in numbers where inside(y) && text[l] == nil {
            return XCTFail("\(what): number \(l + 1) stands next to another line", file: file, line: line)
        }
    }

    private func median(_ v: [Int]) -> Int { v.sorted()[v.count / 2] }

    /// Paragraphs laid out by each of `count` switches of line wrapping.
    private func layoutsPerWrap(_ count: Int = 8) -> [Int] {
        (0..<count).map { _ in
            let before = InvisiblesLayoutFragment.layouts
            app.toggleWrapLines(nil)
            settle()
            return InvisiblesLayoutFragment.layouts - before
        }
    }

    // MARK: Only the visible text is laid out

    func testWrapInASmallFileDoesNotLayOutTheBigTab() {
        add(Self.html)
        add("one\n")
        add("abc")
        let counts = layoutsPerWrap()
        XCTAssertLessThanOrEqual(counts.max()!, 100, "\(counts)")
    }

    func testWrapInABigFileLaysOutOnlyTheVisiblePart() {
        for text in [Self.html, Self.big] {
            let e = add(text)
            for part in [0, 0.5] {
                jump(e, to: part)
                settle()
                let counts = layoutsPerWrap()
                XCTAssertLessThanOrEqual(counts.max()!, 2_000, "at \(part): \(counts)")
            }
        }
    }

    func testTypingAndScrollingUnwrappedLayOutOnlyTheVisiblePart() {
        app.toggleWrapLines(nil)
        let e = add(Self.html)
        jump(e, to: 0.5)
        settle()
        e.textView.setSelectedRange(NSRange(location: e.lineIndex.start(ofLine: topLine(e) + 3), length: 0))
        settle()
        var counts: [Int] = []
        for i in 0..<20 {
            let before = InvisiblesLayoutFragment.layouts
            if i % 2 == 0 { e.textView.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            else { scroll(e, to: e.scrollView.contentView.bounds.minY + 48) }
            settle(0.01)
            counts.append(InvisiblesLayoutFragment.layouts - before)
        }
        XCTAssertLessThanOrEqual(median(counts), 500, "\(counts)")
    }

    // MARK: Hidden tabs

    func testHiddenTabAppliesTheLastSettingsWhenShown() {
        let hidden = add(Self.html)
        add("abc")
        let size = hidden.textView.font!.pointSize
        app.changeFontSize(by: 1)
        app.changeFontSize(by: 1)
        app.toggleWrapLines(nil)
        XCTAssertEqual(hidden.textView.font!.pointSize, size, "nobody sees it")
        XCTAssertFalse(hidden.textView.isHorizontallyResizable)
        // A change of the tab itself in between does not bring the old settings back.
        hidden.refreshIndent()
        wc.activate(0)
        XCTAssertEqual(hidden.textView.font!.pointSize, size + 2)
        XCTAssertTrue(hidden.textView.isHorizontallyResizable)
        settle()
        checkNumbers(hidden, "after the return")
    }

    func testTabVisibleInAnotherWindowChangesAtOnce() {
        let other = app.makeWindow(frame: NSRect(x: 200, y: 100, width: 500, height: 400))
        EditorToolbarTests.keepAlive.append(other)
        let e = add("first\nsecond\nthird\nfourth", to: other)
        add("abc")
        app.toggleWrapLines(nil)
        app.changeFontSize(by: 2)
        XCTAssertTrue(e.textView.isHorizontallyResizable)
        XCTAssertEqual(e.textView.font!.pointSize, CGFloat(app.effectiveSettings.fontSize))
    }

    // MARK: The text stays in place

    func testTopLineStaysWhenTheSettingsChange() {
        let e = add(Self.html)
        e.goTo(line: 5_000)
        settle()
        let changes: [(String, () -> Void)] = [
            ("no wrap", { self.app.toggleWrapLines(nil) }), ("larger font", { self.app.changeFontSize(by: 3) }),
            ("wrap", { self.app.toggleWrapLines(nil) }), ("smaller font", { self.app.changeFontSize(by: -5) }),
            ("invisibles", { self.app.toggleInvisibles(nil) }),
            ("tab width", { let i = NSMenuItem(); i.tag = 8; self.app.setTabWidth(i) }),
        ]
        // The first row on the screen may belong to a line that starts above it: compare the text of that row.
        let top = e.textView.visibleRows().first!.range.location, line = e.lineIndex.line(at: top)
        XCTAssertGreaterThan(line, 4_900)
        for (name, change) in changes {
            change()
            for wait in [0.03, 0.2] {
                settle(wait)
                let row = e.textView.visibleRows().first!
                XCTAssertEqual(e.lineIndex.line(at: row.range.location), line, "\(name), \(wait) s later")
                checkNumbers(e, name)
            }
        }
    }

    func testTopLineStaysInATabThatWasHiddenDuringTheChange() {
        let e = add(Self.html)
        e.goTo(line: 5_000)
        settle()
        let line = topLine(e)
        add("abc")
        app.toggleWrapLines(nil)
        app.changeFontSize(by: 2)
        settle()
        wc.activate(0)
        settle(0.2)
        XCTAssertEqual(Double(topLine(e)), Double(line), accuracy: 1) // the first row may be a wrapped one
        checkNumbers(e, "after the return")
    }

    // MARK: Line numbers (IVZH-84)

    private func checkNumbersEverywhere(wrap: Bool) {
        if !wrap { app.toggleWrapLines(nil) }
        let e = add(Self.big)
        var seed: UInt64 = 7
        for i in 0..<36 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            jump(e, to: Double(seed >> 40) / Double(1 << 24))
            settle(0.02)
            checkNumbers(e, "jump \(i)")
            guard i % 6 == 0 else { continue }
            for step in [48, 48, -30, 300, -500] as [CGFloat] {
                scroll(e, to: e.scrollView.contentView.bounds.minY + step)
                settle(0.01)
                checkNumbers(e, "jump \(i), scrolled by \(step)")
            }
        }
        add("abc")
        wc.activate(0)
        settle()
        checkNumbers(e, "another tab and back")
        e.textView.insertText("new\nline\n", replacementRange: NSRange(location: e.textView.visibleRows().first!.range.location, length: 0))
        settle()
        checkNumbers(e, "after an edit")
    }

    func testNumbersMatchTheTextWithWrapping() { checkNumbersEverywhere(wrap: true) }
    func testNumbersMatchTheTextWithoutWrapping() { checkNumbersEverywhere(wrap: false) }

    func testWrappedRowsAndPiecesOfALongLineHaveNoNumber() {
        let e = add("first\n" + String(repeating: "word ", count: 20_000) + "\nlast\nend\nend")
        XCTAssertEqual(e.ruler.visibleLines().map(\.line), [0, 1])
        jump(e, to: 0.5)
        settle()
        XCTAssertEqual(e.ruler.visibleLines().map(\.line), [])
        e.goTo(line: 3)
        settle()
        checkNumbers(e, "after the long line")
    }

    // MARK: Width without wrapping

    func testLongestVisibleLineCanBeScrolledToItsEnd() throws {
        app.toggleWrapLines(nil)
        let e = add(String(repeating: "short\n", count: 3_000) + String(repeating: "x", count: 900) + "\n" + String(repeating: "short\n", count: 3_000))
        e.goTo(line: 3_001)
        settle()
        let tv = e.textView, clip = e.scrollView.contentView
        let end = try XCTUnwrap(tv.caretRect(at: e.lineIndex.contentRange(ofLine: 3_000).location + 900)).maxX
        XCTAssertGreaterThan(end, clip.bounds.width)
        XCTAssertGreaterThanOrEqual(tv.frame.maxX, end)
        clip.scroll(to: NSPoint(x: tv.frame.maxX - clip.bounds.width, y: clip.bounds.minY))
        settle()
        XCTAssertGreaterThanOrEqual(clip.bounds.maxX, end)
    }
}
