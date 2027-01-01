import AppKit
import CSoftText
import XCTest

@testable import ZNotesApp
@testable import ZNotesCore

/// The fields of the find bar with very long composed characters, also next to the label of a line break: the text stays
/// what it was, and every step is quick.
@MainActor
final class BreakFieldLongCharactersTests: XCTestCase {
    private var doc: Document!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }
    private var window: NSWindow!
    private var bar: FindBar!
    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        _ = NSApplication.shared
        pasteboard = NSPasteboard.withUniqueName()
    }

    override func tearDown() async throws {
        window?.close()
        pasteboard.releaseGlobally()
    }

    private func make(_ text: String, settles: Bool = true) {
        window?.close()
        doc = Document(text: text)
        editor = doc.makeEditorIfNeeded(settings: AppSettings())
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled, .resizable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        window.contentView = content
        editor.scrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        content.addSubview(editor.scrollView)
        bar = FindBar(frame: NSRect(x: 0, y: 300, width: 800, height: 60))
        bar.autoresizingMask = [.width]
        content.addSubview(bar)
        bar.editor = editor
        window.orderFrontRegardless()
        bar.show(replace: true)
        if settles { settle() }
    }

    /// The bar updates in the next turn of the run loop; then the window lays out and draws.
    private func settle() {
        let deadline = Date().addingTimeInterval(5)
        repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) } while bar.isCounting && Date() < deadline
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    private static let units: [(name: String, unit: String)] = [
        ("virama", "\u{915}\u{94D}"), ("flags", "\u{1F1E6}"), ("accents", "\u{301}"), ("jamo", "\u{1100}"),
        ("joined emoji", "\u{1F468}\u{200D}"), ("marks", "\u{94D}\u{200C}"),
    ]

    private func chain(_ unit: String, _ length: Int) -> String { "a" + String(repeating: unit, count: length / unit.utf16.count) }

    private func assertSame(_ a: String, _ b: String, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(a.utf16.elementsEqual(b.utf16), "\(name): \(a.utf16.count) and \(b.utf16.count)", file: file, line: line)
    }

    /// The limit is well under what one measuring of a whole value takes (1.5 s).
    private func step(_ name: String, file: StaticString = #filePath, line: UInt = #line, _ work: () throws -> Void) rethrows {
        let start = Date()
        try work()
        settle()
        let time = Date().timeIntervalSince(start)
        XCTAssertLessThan(time, 0.7, name, file: file, line: line)
    }

    private func focus(_ field: BreakField) throws -> BreakFieldEditor {
        XCTAssertTrue(window.makeFirstResponder(field))
        let e = try XCTUnwrap(field.currentEditor() as? BreakFieldEditor)
        e.pasteboard = pasteboard
        return e
    }

    private func type(_ s: String, into e: NSTextView) { e.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }

    private func paste(_ text: String, into e: NSTextView) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        e.paste(nil)
    }

    private func edit(_ text: String, _ name: String) throws {
        make("some text")
        for (kind, field) in [("find", bar.findField), ("replace", bar.replaceField)] {
            let name = "\(kind) \(name)"
            var e = try focus(field)
            step("paste \(name)") { paste(text, into: e) }
            step("type \(name)") { type("x", into: e) }
            assertSame(field.value, text + "x", name)
            XCTAssertTrue(e.textStorage is ZSoftTextStorage)
            step("resize \(name)") { window.setContentSize(NSSize(width: kind == "find" ? 900 : 800, height: 400)) }
            step("leave \(name)") { window.makeFirstResponder(nil) }
            assertSame(field.value, text + "x", name)
            try step("enter \(name)") { e = try focus(field) }
            e.setSelectedRange(NSRange(location: 0, length: 0))
            step("type after \(name)") { type("y", into: e) }
            assertSame(field.value, "y" + text + "x", name)
            e.selectAll(nil)
            e.copy(nil)
            assertSame(try XCTUnwrap(pasteboard.string(forType: .string)), "y" + text + "x", name)
            // The pattern would make the search slow, too: that is not about the field.
            step("clear \(name)") { field.value = "" }
        }
    }

    func testEditing() throws {
        for c in Self.units { try edit(chain(c.unit, 60_000), c.name) }
    }

    func testEditingNextToALineBreak() throws {
        for c in Self.units { try edit("\r\n" + chain(c.unit, 60_000) + "\n", "break " + c.name) }
    }

    /// The label does not keep the text next to it whole, and stays a label.
    func testTextNextToALabelIsInPieces() throws {
        make("some text")
        for c in Self.units {
            let e = try focus(bar.replaceField)
            e.selectAll(nil)
            paste("\n" + String(repeating: c.unit, count: 4_000 / c.unit.utf16.count) + "\r\n", into: e)
            let storage = try XCTUnwrap(e.textStorage as? ZSoftTextStorage)
            XCTAssertFalse(storage.boundaries.isEmpty, c.name)
            func ending(_ i: Int) -> LineEnding? {
                (storage.attribute(.attachment, at: i, effectiveRange: nil) as? LineBreakAttachment)?.ending
            }
            XCTAssertEqual(ending(0), .lf, c.name)
            XCTAssertNil(ending(1), c.name)
            XCTAssertEqual(ending(storage.length - 1), .crlf, c.name)
        }
    }

    func testMovedFromTheRegexEditor() throws {
        for c in Self.units {
            for text in [chain(c.unit, 60_000), "\n" + chain(c.unit, 60_000)] {
                make("some text")
                for time in ["first", "second"] { // the second time the field is edited already
                    step("load \(time) \(c.name)") { bar.load(pattern: text, replacement: text, caseSensitive: true) }
                    assertSame(bar.findField.value, text, c.name)
                    assertSame(bar.replaceField.value, text, c.name)
                }
                step("leave after load \(c.name)") { window.makeFirstResponder(nil) }
                assertSame(bar.findField.value, text, c.name)
            }
        }
    }

    func testSelectionBecomesThePattern() throws {
        for c in Self.units {
            for text in [chain(c.unit, 60_000), chain(c.unit, 60_000) + "\n"] {
                make("-" + text + "-")
                for focused in [true, false] {
                    tv.setSelectedRange(NSRange(location: 1, length: text.utf16.count))
                    window.makeFirstResponder(focused ? bar.findField : tv)
                    step("selection, focused \(focused) \(c.name)") { bar.useSelectionForFind() }
                    assertSame(bar.findField.value, text, c.name)
                    bar.findField.value = ""
                }
            }
        }
    }

    func testUndoOfALongValue() throws {
        make("some text")
        for c in Self.units {
            let e = try focus(bar.findField), text = "\n" + chain(c.unit, 60_000)
            bar.findField.value = "b"
            e.selectAll(nil)
            settle()
            step("paste \(c.name)") { paste(text, into: e) }
            step("undo \(c.name)") { e.undo(nil) }
            assertSame(bar.findField.value, "b", c.name)
            step("redo \(c.name)") { e.redo(nil) }
            assertSame(bar.findField.value, text, c.name)
        }
    }

    /// ⌘Z takes back the change of the field, not of the document, also after the field was left and entered again.
    func testUndoAfterComingBackToTheField() throws {
        for text in ["word", "\n" + String(repeating: "word ", count: 600)] {
            for find in [true, false] {
                make("some text")
                let field = find ? bar.findField : bar.replaceField, name = "find \(find), \(text.utf16.count)"
                tv.setSelectedRange(NSRange(location: 0, length: 0))
                window.makeFirstResponder(tv)
                type("typed ", into: tv)
                settle()
                var e = try focus(field)
                type("b", into: e)
                settle()
                e.breakUndoCoalescing()
                paste(text, into: e)
                settle()
                window.makeFirstResponder(find ? bar.replaceField : bar.findField)
                settle()
                e = try focus(field)
                settle()
                e.undo(nil)
                assertSame(field.value, "b", name)
                assertSame(tv.string, "typed some text", name)
                e.redo(nil)
                assertSame(field.value, "b" + text, name)
                assertSame(tv.string, "typed some text", name)
            }
        }
    }

    /// A value set while the field is edited is selected whatever its length: typing replaces it.
    func testValueSetWhileEditingIsSelected() throws {
        for length in [3, 3_000] {
            let text = String(repeating: "w", count: length)
            make(text)
            let e = try focus(bar.findField)
            tv.setSelectedRange(NSRange(location: 0, length: length))
            bar.useSelectionForFind()
            XCTAssertEqual(e.selectedRange(), NSRange(location: 0, length: length))
            type("x", into: e)
            assertSame(bar.findField.value, "x", "typed over \(length)")
            bar.load(pattern: text, replacement: "", caseSensitive: true)
            let loaded = try XCTUnwrap(window.firstResponder as? BreakFieldEditor)
            if loaded === e { XCTAssertEqual(e.selectedRange(), NSRange(location: 0, length: length)) }

            let field = PieceField(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
            window.contentView?.addSubview(field)
            window.makeFirstResponder(field)
            field.stringValue = text
            XCTAssertEqual(field.currentEditor()?.selectedRange, NSRange(location: 0, length: length))
        }
    }

    /// An invalid expression is red whatever its length.
    func testLongInvalidExpressionIsRed() throws {
        make("some text")
        bar.regexBox.state = .on
        let e = try focus(bar.findField)
        for (value, color) in [("(", NSColor.systemRed), ("a", .textColor)] {
            bar.findField.value = value + String(repeating: "b", count: 3_000)
            bar.refresh()
            settle()
            XCTAssertEqual(e.textStorage?.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? NSColor, color)
        }
    }

    /// The whole value is searched and substituted, not the start that is shown.
    func testSearchUsesTheWholeValue() async throws {
        let long = String(repeating: "word ", count: 600)
        make(long + "1;" + long + "2", settles: false) // in an async test a nested run loop does not update the bar
        bar.findField.value = long + "2"
        bar.replaceField.value = long + "3\n"
        await bar.startReplaceAll()?.value
        assertSame(tv.string, long + "1;" + long + "3\n", "replaced")
    }

    /// A long value may become a short one and long again, with and without the focus.
    func testValueChangesItsLength() throws {
        make("some text")
        let long = String(repeating: "word ", count: 600) + "\n"
        let field = bar.findField
        for focused in [false, true] {
            window.makeFirstResponder(focused ? field : nil)
            for value in [long, "a\nb", long, "", long + long, "c"] {
                field.value = value
                assertSame(field.value, value, "focused \(focused)")
                settle()
                XCTAssertEqual(field.currentEditor() != nil, focused)
                if let e = field.currentEditor() { XCTAssertEqual(e.string, field.stringValue) }
            }
        }
        let e = try focus(field)
        e.selectAll(nil)
        paste(long, into: e)
        window.makeFirstResponder(nil)
        XCTAssertEqual(field.cell?.accessibilityValue() as? String, String(long.dropLast()) + " " + LineBreakAttachment.spoken(.lf) + " ")
    }
}
