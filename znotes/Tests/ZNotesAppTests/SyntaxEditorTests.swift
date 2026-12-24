import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Languages and syntax colors in the real editor.
final class SyntaxEditorTests: XCTestCase {
    private var doc: Document!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }
    private var window: NSWindow!

    private func make(_ text: String, name: String? = "a.js", settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        doc = Document(text: text, fileURL: name.map { URL(fileURLWithPath: "/tmp/\($0)") }, untitledNumber: name == nil ? 1 : nil)
        editor = doc.makeEditorIfNeeded(settings: settings)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
        spin()
    }

    override func tearDown() {
        window?.close()
        super.tearDown()
    }

    private func spin(_ seconds: Double = 0.03) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        window.displayIfNeeded()
    }

    private func spin(until timeout: Double, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { spin(0.01) }
    }

    private func type(_ s: String, at location: Int, replacing length: Int = 0) {
        tv.insertText(s, replacementRange: NSRange(location: location, length: length))
    }

    /// Kind of the color at `location`, whichever way it got there.
    private func kind(_ location: Int) -> TokenKind? {
        guard let tlm = tv.textLayoutManager, let loc = tlm.location(tlm.documentRange.location, offsetBy: location) else { return nil }
        var color: NSColor?
        if let p = tlm.textLayoutFragment(for: loc)?.textElement as? ColoredParagraph, let start = p.elementRange?.location {
            color = p.attributedString.attribute(.foregroundColor, at: tlm.offset(from: start, to: loc), effectiveRange: nil) as? NSColor
        } else {
            tlm.enumerateRenderingAttributes(from: loc, reverse: false) { _, attributes, range in
                if range.contains(loc) { color = attributes[.foregroundColor] as? NSColor }
                return false
            }
        }
        return [TokenKind.keyword, .string, .comment, .number, .tag, .attribute].first { Theme.color(for: $0) == color }
    }

    // MARK: Colors

    /// Up to 1 000 characters colors are rendering attributes, then a part of the paragraph; both follow an edit above.
    func testCommentOpenedAboveRecolorsLongLines() {
        let long = "let a = 1; " + String(repeating: "f(1); ", count: 1_000)
        make("x\nlet b\n\(long)\nlet c", name: "a.js")
        let starts = [2, 8, tv.text.length - 5]
        func wait(shift: Int, _ expected: TokenKind) {
            let want = [TokenKind?](repeating: expected, count: 3)
            spin(until: 5) { starts.map { kind($0 + shift) } == want }
            XCTAssertEqual(starts.map { kind($0 + shift) }, want)
        }
        wait(shift: 0, .keyword)
        type("/*", at: 1)
        wait(shift: 2, .comment)
        type("*/", at: 3)
        wait(shift: 4, .keyword)
        XCTAssertEqual(kind(8 + 4 + 13), .number)
    }

    /// The colors may be updated before TextKit has laid out the text after an edit.
    func testVisibleRangeRightAfterAnEditReachesTheEndOfTheScreen() {
        make("x\nlet b\n" + "let a = 1; " + String(repeating: "f(1); ", count: 1_000) + "\nlet c")
        type("/*", at: 1)
        XCTAssertEqual(editor.visibleCharacterRange(), NSRange(location: 0, length: tv.text.length))
        make(String(repeating: "let b\n", count: 20_000))
        type("/*\n", at: 0)
        let r = editor.visibleCharacterRange(margin: 0) ?? NSRange()
        XCTAssertGreaterThan(r.length, 6 * 20, "the window shows at least 20 lines")
        XCTAssertLessThan(r.length, 6 * 100, "only the visible part")
    }

    func testSwitchingHighlightingOffAndOnReachesLongLines() {
        make("let a = 1; " + String(repeating: "f(1); ", count: 1_000))
        XCTAssertEqual(kind(0), .keyword)
        var s = AppSettings()
        s.syntaxHighlighting = false
        editor.apply(settings: s)
        spin()
        XCTAssertNil(kind(0))
        s.syntaxHighlighting = true
        editor.apply(settings: s)
        spin()
        XCTAssertEqual(kind(0), .keyword)
    }

    /// The end of a big file after the background scan (FR-13).
    func testEndOfABigFileIsColoredAfterTheScan() {
        make("/*\n" + String(repeating: "let a = 1;\n", count: 200_000))
        let end = tv.text.length
        tv.setSelectedRange(NSRange(location: end, length: 0))
        tv.scrollRangeToVisible(tv.selectedRange())
        spin(until: 20) { kind(end - 11) == .comment }
        XCTAssertEqual(kind(end - 11), .comment)
    }

    // MARK: Language (FR-14)

    func testLanguageChoiceWinsOverTheExtension() {
        make("select if", name: "a.js")
        XCTAssertEqual(doc.language?.id, "javascript")
        XCTAssertEqual([kind(0), kind(7)], [nil, .keyword])
        doc.languageOverride = .language("sql")
        spin()
        XCTAssertEqual(kind(0), .keyword)
        XCTAssertEqual(tv.options.language?.id, "sql")
        doc.fileURL = URL(fileURLWithPath: "/tmp/b.py")
        XCTAssertEqual(doc.language?.id, "sql", "still the user's choice")
        doc.languageOverride = .plainText
        spin()
        XCTAssertEqual([kind(0), kind(7)], [nil, nil])
        XCTAssertNil(tv.options.language)
        doc.languageOverride = nil
        spin()
        XCTAssertEqual(doc.language?.id, "python")
        XCTAssertEqual([kind(0), kind(7)], [nil, .keyword])
    }

    func testUntitledTabAndSaveAs() {
        make("fn f() {}", name: nil)
        XCTAssertNil(doc.language)
        XCTAssertNil(kind(0))
        doc.languageOverride = .language("rust")
        spin()
        XCTAssertEqual(kind(0), .keyword)
        doc.languageOverride = nil
        spin()
        XCTAssertNil(kind(0))
        doc.fileURL = URL(fileURLWithPath: "/tmp/new.rs")
        spin()
        XCTAssertEqual(kind(0), .keyword, "the saved file has an extension")
    }

    func testZoomKeepsTheHighlighter() throws {
        make("let a = 1;")
        let before = try XCTUnwrap(editor.highlighter)
        editor.setFontSize(20)
        var s = editor.settings
        s.showInvisibles.toggle()
        editor.apply(settings: s)
        XCTAssertTrue(editor.highlighter === before)
        doc.languageOverride = .language("typescript")
        XCTAssertFalse(editor.highlighter === before)
    }

    func testStatusBarAndMenu() {
        make("if\n" + String(repeating: "x", count: 10_001), name: "a.js")
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 1_000, height: StatusBarView.height))
        func update() { bar.update(line: 1, column: 1, selected: 0, document: doc) }
        update()
        XCTAssertEqual(bar.languageButton.title, "JavaScript")
        doc.languageOverride = .plainText
        update()
        XCTAssertEqual(bar.languageButton.title, LanguageMenu.plainTitle)
        let tokens = LanguageMenu.items().filter { !$0.isSeparatorItem }.map { $0.representedObject as? String }
        XCTAssertEqual(tokens, [nil, "plain"] + SyntaxLanguage.all.map(\.id))
        for id in ["html", "javascript", "typescript", "rust", "go", "python", "sql", "json"] { XCTAssertTrue(tokens.contains(id), id) }

        XCTAssertFalse(editor.caretLineHasNoColors)
        tv.setSelectedRange(NSRange(location: 10, length: 0))
        XCTAssertFalse(editor.caretLineHasNoColors, "plain text has no colors anywhere")
        doc.languageOverride = nil
        XCTAssertTrue(editor.caretLineHasNoColors)
    }
}
