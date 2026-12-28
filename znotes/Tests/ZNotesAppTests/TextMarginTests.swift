import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The setting `textMargin`: the room between the text and the edges, the same on the left and on the right.
final class TextMarginTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-margin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        EditorToolbarTests.keepAlive.append(wc!)
    }

    override func tearDown() {
        app.settingsWindow?.window?.close()
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func settle(_ seconds: Double = 0.03) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        wc.window?.displayIfNeeded()
    }

    private func open(_ text: String, as name: String? = nil) -> EditorController {
        let d = app.makeUntitledDocument(text: text)
        if let name { d.fileURL = support.appendingPathComponent(name) }
        EditorToolbarTests.keepAlive.append(d)
        wc.addDocument(d)
        wc.showWindow(nil)
        settle()
        return d.editor!
    }

    private func set(_ margin: Int) {
        app.setSetting("textMargin", .number(Double(margin)))
        settle()
    }

    private func resize(_ width: CGFloat) {
        var f = wc.window!.frame
        f.size.width = width
        wc.window!.setFrame(f, display: true)
        settle()
    }

    /// Where the text begins, from the edge or from the line numbers, and how much is left for it with wrapping on.
    private func place(_ e: EditorController) throws -> (left: CGFloat, right: CGFloat, text: CGFloat) {
        let tv = e.textView, clip = e.scrollView.contentView
        let edge = clip.bounds.minX + clip.contentInsets.left - tv.frame.minX
        let left = try XCTUnwrap(tv.caretRect(at: 0)).minX - edge
        let container = try XCTUnwrap(tv.textContainer)
        let text = container.size.width - 2 * container.lineFragmentPadding
        return (left, tv.visibleWidth - left - text, text)
    }

    private func check(_ e: EditorController, _ margin: CGFloat, _ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let p = try place(e)
        XCTAssertEqual(p.left, margin, accuracy: 0.01, "left, \(what)", file: file, line: line)
        let tv = e.textView, scroll = e.scrollView, clip = scroll.contentView
        let views = "text \(tv.frame), clip \(clip.frame) \(clip.bounds), insets \(clip.contentInsets), scroll view \(scroll.frame)"
        XCTAssertEqual(p.right, margin, accuracy: 0.01, "right, \(what): \(views)", file: file, line: line)
        // The right margin is inside the window: `visibleWidth` counts nothing that cannot be seen.
        XCTAssertLessThanOrEqual(tv.convert(tv.bounds, to: scroll).maxX, scroll.bounds.maxX + 0.01, "\(what): \(views)", file: file, line: line)
    }

    /// One long word: it fills the rows up to their last point that has room for a character.
    private let row = String(repeating: "m", count: 2_000)

    /// The view is as it was before the setting: 4 points of the inset and 5 of TextKit, at every width.
    func testDefaultLooksAsBefore() throws {
        for name in ["a.txt", "a.swift", "a.md"] {
            let e = open(row, as: name)
            for numbers in [true, false] {
                if e.scrollView.rulersVisible != numbers { app.toggleLineNumbers(nil) }
                for width in [800, 420, 1200] as [CGFloat] {
                    resize(width)
                    try check(e, 9, "\(name), numbers \(numbers), \(width)")
                    XCTAssertEqual(e.textView.textContainerInset, NSSize(width: 4, height: 6))
                    XCTAssertEqual(e.textView.textContainer?.lineFragmentPadding, 5)
                }
            }
        }
    }

    func testMarginsOfAllFiles() throws {
        let editors = ["a.txt", "a.json", "a.md"].map { (name: String) in (name, open(row, as: name)) }
        for margin in [60, 3, 0, 9, 400, 60] {
            set(margin)
            if margin == 400 { resize(1200) }
            for (i, (name, e)) in editors.enumerated() {
                wc.activate(i)
                settle()
                for _ in 0..<2 {
                    // Without margins the caret still needs a point on both sides, see `effectiveTextMargin`.
                    try check(e, max(1, CGFloat(margin)), "\(name), \(margin)")
                    app.toggleLineNumbers(nil)
                    settle()
                }
            }
        }
        // The next launch reads it from the file.
        app.settingsStore.flush()
        XCTAssertEqual(AppSettings.load().textMargin, 60)
    }

    /// The command of the menu is for all tabs with formatted text, and only for Markdown.
    func testMarkdownWidthCommand() {
        let editors = ["a.md", "b.markdown", "c.txt"].map { open(row, as: $0) }
        for e in editors.dropLast() { e.document.setTextColumn(true, plugin: "test") }
        let item = NSMenuItem(title: "", action: #selector(AppController.toggleMarkdownWidthLimit(_:)), keyEquivalent: "")
        for on in [true, false] {
            wc.activate(0)
            app.toggleMarkdownWidthLimit(nil)
            for (i, e) in editors.enumerated() {
                wc.activate(i)
                settle()
                XCTAssertEqual(e.textView.column != nil, on && i < 2, "tab \(i), \(on)")
                XCTAssertEqual(app.validateMenuItem(item), i < 2)
                XCTAssertEqual(item.state, on ? .on : .off)
            }
        }
        // A file of another type with a plugin that formats it.
        editors[2].document.setTextColumn(true, plugin: "test")
        XCTAssertTrue(app.validateMenuItem(item))
    }

    func testNarrowWindowShrinksTheMargins() throws {
        let e = open(row)
        resize(1200)
        set(400)
        try check(e, 400 - (e.textView.visibleWidth < 960 ? 1000 : 0), "wide")
        resize(500)
        let p = try place(e)
        XCTAssertGreaterThanOrEqual(p.text, 160)
        XCTAssertLessThan(p.text, 162)
        XCTAssertEqual(p.left, p.right, accuracy: 0.01)
        XCTAssertEqual(app.settings.textMargin, 400)
        resize(1200)
        try check(e, 400, "wide again")
        // Switching the wrapping there and back changes nothing.
        for _ in 0..<2 { app.toggleWrapLines(nil); settle() }
        try check(e, 400, "wrapped again")
    }

    func testWithoutWrapping() throws {
        app.toggleWrapLines(nil)
        let e = open("start\n" + row + "\nend\n"), tv = e.textView
        for margin in [60, 0, 400, 60] {
            set(margin)
            resize(1200)
            XCTAssertEqual(try place(e).left, max(1, CGFloat(margin)), accuracy: 0.01, "margin \(margin)")
            let last = "start\n".utf16.count + row.utf16.count
            tv.setSelectedRange(NSRange(location: last, length: 0))
            tv.scrollRangeToVisible(tv.selectedRange())
            settle()
            let caret = try XCTUnwrap(tv.caretRect(at: last))
            XCTAssertGreaterThan(caret.minX, 5_000)
            XCTAssertLessThanOrEqual(caret.minX + 2, tv.visibleRect.maxX, "margin \(margin)")
            tv.scrollRangeToVisible(NSRange())
            settle()
            XCTAssertEqual(try place(e).left, max(1, CGFloat(margin)), accuracy: 0.01, "back at the start, margin \(margin)")
        }
        set(400)
        resize(500)
        XCTAssertEqual(try place(e).left, ((tv.visibleWidth - 160) / 2).rounded(.down), accuracy: 0.01)
        resize(1200)
        XCTAssertEqual(try place(e).left, 400, accuracy: 0.01)
    }

    /// The row at the top stays, the text and its history too, and only what is on the screen is laid out.
    func testTopRowStays() throws {
        for wraps in [true, false] {
            if app.settings.wrapLines != wraps { app.toggleWrapLines(nil) }
            let e = open(ViewportTests.html), document = e.document
            e.scroll(toY: (e.textView.frame.height - e.scrollView.contentView.bounds.height) / 2)
            settle(0.1)
            let offset = e.textView.visibleRows().first!.range.location
            var layouts: [Int] = []
            func step(_ what: String, _ change: () -> Void) {
                let before = InvisiblesLayoutFragment.layouts
                change()
                for wait in [0, 0.03, 0.2] {
                    settle(wait)
                    let top = e.textView.visibleRows().first!.range
                    XCTAssertTrue(NSLocationInRange(offset, top), "wraps \(wraps), \(what), \(wait) s later: \(top) instead of \(offset)")
                }
                layouts.append(InvisiblesLayoutFragment.layouts - before)
            }
            for margin in [60, 0, 400, 3, 9] {
                step("margin \(margin)") { set(margin) }
                for width in [500, 1100, 800] as [CGFloat] { step("margin \(margin), width \(width)") { resize(width) } }
            }
            XCTAssertLessThanOrEqual(layouts.max()!, 2_000, "\(layouts)")
            XCTAssertFalse(document.isDirty)
            XCTAssertFalse(document.undoManager.canUndo)
            XCTAssertEqual(e.textView.string, ViewportTests.html)
        }
    }

    /// Scrolled to the right, the same letters stay at the edge. Smaller margins do not hide the start of the lines.
    func testUnwrappedTextScrolledSideways() throws {
        app.toggleWrapLines(nil)
        let e = open(row), clip = e.scrollView.contentView
        func scroll(_ x: CGFloat) {
            clip.scroll(to: NSPoint(x: e.textView.frame.minX - clip.contentInsets.left + x, y: clip.bounds.minY))
            settle()
        }
        scroll(1_000)
        let left = try place(e).left
        set(300)
        XCTAssertEqual(try place(e).left, left, accuracy: 1)
        scroll(400) // 100 points of the text are hidden
        set(60)
        XCTAssertEqual(try place(e).left, -100, accuracy: 1)
        for (hidden, margin) in [(30, 300), (200, 60), (6, 9)] { // only a part of the margin is
            scroll(CGFloat(hidden))
            set(margin)
            XCTAssertEqual(try place(e).left, CGFloat(margin), accuracy: 0.01)
        }
    }

    func testSettingsWindow() throws {
        app.showSettings(nil)
        let window = try XCTUnwrap(app.settingsWindow)
        for wrong in ["-1", "401", "", "9,5"] {
            window.type(wrong, into: "textMargin")
            XCTAssertFalse(window.row("textMargin").message.isHidden, wrong)
            XCTAssertTrue(window.row("textMargin").message.stringValue.contains("400"), wrong)
            XCTAssertEqual(app.settings.textMargin, 9, wrong)
        }
        window.type("60", into: "textMargin")
        XCTAssertEqual(app.settings.textMargin, 60)
        XCTAssertTrue(window.row("textMargin").message.isHidden)
    }
}
