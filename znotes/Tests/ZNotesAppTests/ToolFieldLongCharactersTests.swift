import AppKit
import CSoftText
import XCTest
import ZNotesCore

@testable import ZNotesApp

/// The fields of the regex editor and of the encoding sheet with very long composed characters: TextKit gets the text in
/// pieces, and the text itself stays what it was.
@MainActor
final class ToolFieldLongCharactersTests: XCTestCase {
    private var root: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-fields-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        try? FileManager.default.removeItem(at: root)
    }

    /// Each one shorter than a long line: only the composed character makes it need pieces.
    private let texts: [(name: String, text: String)] = [
        ("virama", String(repeating: "\u{915}\u{94D}", count: 4_900)),
        ("flags", String(repeating: "\u{1F1E6}", count: 4_900)),
        ("accents", "a" + String(repeating: "\u{301}", count: 9_800)),
        ("jamo", String(repeating: "\u{1100}", count: 9_800)),
        ("joined emoji", String(repeating: "\u{1F468}\u{200D}", count: 3_200)),
        ("marks", String(repeating: "\u{94D}\u{200C}", count: 4_900)),
    ]

    private func makeWindow() -> RegexWindowController {
        let wc = RegexWindowController(stateURL: root.appendingPathComponent("regex-editor.json"))
        if let w = wc.window {
            windows.append(w)
            w.orderFrontRegardless()
            w.undoManager?.groupsByEvent = false
        }
        return wc
    }

    private func layOut(_ view: NSTextView) {
        view.window?.contentView?.layoutSubtreeIfNeeded()
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        view.window?.displayIfNeeded()
    }

    /// One undo step.
    private func edit(_ view: NSTextView, _ change: () -> Void) {
        view.undoManager?.beginUndoGrouping()
        change()
        view.undoManager?.endUndoGrouping()
        view.breakUndoCoalescing()
        layOut(view)
    }

    private func paste(_ text: String, into view: NSTextView) {
        let board = NSPasteboard(name: .init("znotes-fields-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString(text, forType: .string)
        edit(view) { XCTAssertTrue(view.readSelection(from: board)) }
    }

    private func copied(from view: NSTextView) -> String? {
        let board = NSPasteboard(name: .init("znotes-fields-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        view.selectAll(nil)
        XCTAssertTrue(view.writeSelection(to: board, types: view.writablePasteboardTypes))
        return board.string(forType: .string)
    }

    /// TextKit 2 sees paragraphs shorter than the text, and the text has nothing added.
    private func assertInPieces(_ view: NSTextView, _ text: String, _ name: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(view.textLayoutManager, "\(name): TextKit 2", file: file, line: line)
        XCTAssertTrue(view.textStorage is ZSoftTextStorage, name, file: file, line: line)
        XCTAssertEqual(Array(view.string.utf16), Array(text.utf16), name, file: file, line: line)
        XCTAssertFalse((view.textStorage as? ZSoftTextStorage)?.boundaries.isEmpty ?? true, name, file: file, line: line)
    }

    func testPastedTextIsInPiecesAndStaysTheSame() async throws {
        for c in texts {
            let wc = makeWindow()
            wc.apply(RegexEditorState())
            let view = wc.testView
            layOut(view)
            let value = "key=1 " + c.text + " key=2"
            wc.patternField.stringValue = #"key=(\d)"#
            wc.replacementField.stringValue = "n=$1"
            let start = Date()
            paste(value, into: view)
            XCTAssertLessThan(Date().timeIntervalSince(start), 1, c.name)
            await wc.evaluateNow().value
            layOut(view)
            assertInPieces(view, value, c.name)
            assertInPieces(wc.previewView, "n=1 " + c.text + " n=2", c.name)
            XCTAssertEqual(wc.table.numberOfRows, 2, c.name)
            XCTAssertEqual(wc.cellText(row: 1, column: "g1"), "«2»", c.name)
            let storage = try XCTUnwrap(view.textStorage)
            for location in [0, (value as NSString).length - 5] {
                XCTAssertNotNil(storage.attribute(.backgroundColor, at: location, effectiveRange: nil), c.name)
            }
            XCTAssertEqual(copied(from: view), value, c.name)

            view.setSelectedRange(NSRange(location: 0, length: 0))
            edit(view) { view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            XCTAssertEqual(view.selectedRange(), NSRange(location: 1, length: 0), c.name)
            view.undoManager?.undo()
            XCTAssertEqual(Array(view.string.utf16), Array(value.utf16), c.name)
            view.undoManager?.redo()
            XCTAssertEqual(Array(view.string.utf16), Array(("x" + value).utf16), c.name)
            XCTAssertNotNil(view.textLayoutManager, c.name)
            wc.window?.close()
        }
    }

    /// The caret stays behind what is typed although the boundaries after it move.
    func testCaretStaysWhereTheTextIsTyped() {
        let wc = makeWindow()
        wc.apply(RegexEditorState())
        let view = wc.testView
        paste(String(repeating: "\u{1F1E6}", count: 6_000), into: view)
        var caret = 4_000
        view.setSelectedRange(NSRange(location: caret, length: 0))
        view.undoManager?.beginUndoGrouping()
        defer { view.undoManager?.endUndoGrouping() }
        for i in 0..<300 {
            view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
            caret += 1
            guard view.selectedRange() == NSRange(location: caret, length: 0) else {
                return XCTFail("letter \(i): \(view.selectedRange()) instead of \(caret)")
            }
        }
    }

    /// An ordinary text looks and grows as before.
    func testOrdinaryTextKeepsTheLookOfTheFields() async throws {
        let wc = makeWindow()
        var state = RegexEditorState()
        state.pattern = "line"
        state.testText = String(repeating: "line\n", count: 200)
        wc.apply(state)
        await wc.evaluateNow().value
        for view in [wc.testView, wc.previewView] {
            layOut(view)
            let clip = try XCTUnwrap(view.enclosingScrollView?.contentView)
            XCTAssertEqual(view.frame.width, clip.bounds.width, accuracy: 0.5)
            XCTAssertGreaterThan(view.frame.height, clip.bounds.height)
            let storage = try XCTUnwrap(view.textStorage)
            XCTAssertEqual(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
                           NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
            XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .textColor)
        }
    }

    /// Long enough to take many seconds as one piece.
    private let longTexts: [String] = [
        String(repeating: "\u{915}\u{94D}", count: 30_000),
        String(repeating: "\u{1F1E6}", count: 30_000),
        "a" + String(repeating: "\u{301}", count: 60_000),
        String(repeating: "\u{1100}", count: 60_000),
        String(repeating: "\u{1F468}\u{200D}", count: 20_000),
        String(repeating: "\u{94D}\u{200C}", count: 30_000),
    ]

    private func assertQuick(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ work: () -> Void) {
        let start = Date()
        work()
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, what, file: file, line: line)
    }

    private func show(_ window: NSWindow?) {
        window?.contentView?.layoutSubtreeIfNeeded()
        window?.displayIfNeeded()
        CATransaction.flush()
    }

    private func editor(of field: NSTextField) throws -> NSTextView {
        XCTAssertTrue(field.window?.makeFirstResponder(field) ?? false)
        return try XCTUnwrap(field.currentEditor() as? NSTextView)
    }

    func testOneLineFieldsTakeLongTextAtOnce() throws {
        let wc = makeWindow()
        wc.apply(RegexEditorState())
        for (n, text) in longTexts.enumerated() {
            for field in [wc.patternField, wc.replacementField] {
                let name = "text \(n) in \(field.accessibilityLabel() ?? "")"
                field.stringValue = ""
                var view = try editor(of: field)
                assertQuick("paste " + name) { paste(text, into: view); show(wc.window) }
                assertQuick("type " + name) {
                    edit(view) { view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0)) }
                    show(wc.window)
                }
                assertQuick("leave " + name) { wc.window?.makeFirstResponder(nil); show(wc.window) }
                XCTAssertEqual(Array(field.stringValue.utf16), Array((text + "x").utf16), name)
                assertQuick("enter " + name) {
                    view = (try? editor(of: field)) ?? view
                    show(wc.window)
                }
                XCTAssertEqual(copied(from: view), text + "x", name)
                wc.window?.makeFirstResponder(nil)
                assertQuick("set " + name) { field.stringValue = text; show(wc.window) }
            }
        }
    }

    /// The field stays edited while the window reads its value, lays it out again and gets wider. The limit is well under
    /// what one measuring of the whole value takes (1.5 s).
    func testLongTextStaysQuickWhileTheFieldIsEdited() throws {
        for (n, text) in longTexts.enumerated() {
            let wc = makeWindow()
            wc.apply(RegexEditorState())
            let window = try XCTUnwrap(wc.window)
            for field in [wc.patternField, wc.replacementField] {
                let name = "text \(n) in \(field.accessibilityLabel() ?? "")"
                var view = try editor(of: field)
                func step(_ what: String, _ work: () -> Void) {
                    let start = Date()
                    work()
                    _ = wc.evaluateNow()
                    show(window)
                    XCTAssertLessThan(Date().timeIntervalSince(start), 0.7, "\(what) \(name)")
                }
                func type() { edit(view) { view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0)) } }
                func widen(by width: CGFloat) {
                    var frame = window.frame
                    frame.size.width += width
                    window.setFrame(frame, display: true)
                }
                step("paste") { paste(text, into: view) }
                step("type") { type() }
                step("wider") { widen(by: 40) }
                XCTAssertTrue(field.currentEditor() === view, name)
                XCTAssertEqual(Array(field.stringValue.utf16), Array((text + "x").utf16), name)
                // ↩ ends the editing and starts it again.
                step("Return") { view.insertNewline(nil) }
                view = try XCTUnwrap(field.currentEditor() as? NSTextView, name)
                view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
                step("type after Return") { type() }
                step("narrower") { widen(by: -40) }
                XCTAssertEqual(Array(field.stringValue.utf16), Array((text + "xx").utf16), name)
                window.makeFirstResponder(nil)
                XCTAssertEqual(Array(field.stringValue.utf16), Array((text + "xx").utf16), name)
                field.stringValue = ""
            }
            window.close()
        }
    }

    func testSavedLongTextDoesNotDelayTheWindow() throws {
        for (n, text) in longTexts.enumerated() {
            var state = RegexEditorState()
            state.pattern = text
            state.replacement = text
            state.save(to: root.appendingPathComponent("regex-editor.json"))
            assertQuick("text \(n)") {
                let wc = makeWindow()
                show(wc.window)
                XCTAssertEqual((wc.patternField.stringValue as NSString).length, (text as NSString).length)
                wc.window?.close()
            }
        }
    }

    /// The cell that draws a long value itself is only for the time the value is long.
    func testOneLineFieldLooksAsBeforeAfterALongValue() throws {
        let wc = makeWindow()
        wc.apply(RegexEditorState())
        let field = wc.patternField
        wc.window?.makeFirstResponder(nil)
        show(wc.window)
        func drawers() -> [String] { field.subviews.map { String(describing: type(of: $0)) }.sorted() }
        let before = drawers(), label = field.accessibilityLabel(), placeholder = field.placeholderString
        for text in longTexts.prefix(2) {
            field.stringValue = text
            show(wc.window)
            XCTAssertEqual(field.accessibilityLabel(), label)
            field.stringValue = "a"
            show(wc.window)
            XCTAssertEqual(drawers(), before)
            XCTAssertEqual(field.accessibilityLabel(), label)
            XCTAssertEqual(field.placeholderString, placeholder)

            let view = try editor(of: field)
            view.selectAll(nil)
            paste(text, into: view)
            assertQuick("Return") { view.insertNewline(nil); show(wc.window) }
            assertQuick("Tab") { (field.currentEditor() as? NSTextView)?.insertTab(nil); show(wc.window) }
            XCTAssertEqual((field.stringValue as NSString).length, (text as NSString).length)
            wc.window?.makeFirstResponder(nil)
            field.stringValue = ""
        }
    }

    func testOneLineFieldKeepsItsUndoAndLineBreaks() throws {
        let wc = makeWindow()
        wc.apply(RegexEditorState())
        let view = try editor(of: wc.patternField)
        view.undoManager?.groupsByEvent = false
        paste("a\nb\r\nc", into: view)
        XCTAssertEqual(wc.patternField.stringValue, "a b  c")
        edit(view) { view.insertText("d", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        XCTAssertTrue(NSApp.sendAction(Selector(("undo:")), to: view, from: nil))
        XCTAssertEqual(wc.patternField.stringValue, "a b  c")
        XCTAssertTrue(NSApp.sendAction(Selector(("redo:")), to: view, from: nil))
        XCTAssertEqual(view.string, "a b  cd")
    }

    func testPreviewOfTheEncodingSheetIsInPieces() async throws {
        let repaired = String(repeating: "\u{1F1E6}", count: 4_900)
        let broken = try XCTUnwrap(String(data: Data(repaired.utf8), encoding: .windowsCP1251))
        let document = Document(text: broken)
        let editor = document.makeEditorIfNeeded(settings: AppSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        windows.append(window)
        window.orderFrontRegardless()
        let session = try XCTUnwrap(MojibakeSession(document: document, view: editor.textView))
        MojibakePanel.present(session, in: window)
        let sheet = try XCTUnwrap(window.attachedSheet)
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let views = all(try XCTUnwrap(sheet.contentView))
        let preview = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let start = Date()
        await session.select(readAs: .windows1251, actual: .utf8).value
        layOut(preview)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        assertInPieces(preview, repaired, "flags")
        let cancel = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\u{1b}" })
        cancel.performClick(nil)
    }
}
