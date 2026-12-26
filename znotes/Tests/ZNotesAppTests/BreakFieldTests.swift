import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Real line breaks in the fields of the find bar, over the real editor and field editor.
@MainActor
final class BreakFieldTests: XCTestCase {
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

    private func make(_ text: String, ending: LineEnding = .lf) {
        doc = Document(text: text, untitledNumber: 1, lineEnding: ending)
        doc.undoManager.groupsByEvent = false
        editor = doc.makeEditorIfNeeded(settings: AppSettings())
        tv.pasteboard = pasteboard
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        window.contentView = content
        editor.scrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        content.addSubview(editor.scrollView)
        bar = FindBar(frame: NSRect(x: 0, y: 300, width: 800, height: 60))
        content.addSubview(bar)
        bar.editor = editor
        content.layoutSubtreeIfNeeded()
    }

    private func assertSame(_ a: String, _ b: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Array(a.utf16), Array(b.utf16), file: file, line: line)
    }

    private func focus(_ field: BreakField) throws -> BreakFieldEditor {
        XCTAssertTrue(window.makeFirstResponder(field))
        let e = try XCTUnwrap(field.currentEditor() as? BreakFieldEditor)
        e.pasteboard = pasteboard
        return e
    }

    private func select(_ location: Int, _ length: Int) { tv.setSelectedRange(NSRange(location: location, length: length)) }

    /// AC-13: ⌘F with one selected LF makes it the pattern, shown as one label; the search stays in the whole text.
    func testShowWithSelectedBreak() async throws {
        make("a\nb\nc")
        select(1, 1)
        bar.show(replace: false)
        XCTAssertEqual(bar.selectionBox.state, .off)
        assertSame(bar.findField.value, "\n")
        XCTAssertEqual(bar.findField.stringValue, "\u{FFFC}")
        let shown = bar.findField.attributedStringValue
        XCTAssertEqual((shown.attribute(.attachment, at: 0, effectiveRange: nil) as? LineBreakAttachment)?.ending, .lf)
        await bar.find(forward: true)?.value
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 3, length: 1))
    }

    /// FR-28: ⌥⌘F takes breaks only, text with a break is still the scope.
    func testShowWithBreaksOnlyAndWithText() {
        make("a\r\n\rb\nc")
        select(1, 3)
        bar.show(replace: true)
        assertSame(bar.findField.value, "\r\n\r")
        XCTAssertEqual(bar.findField.stringValue.utf16.count, 2)
        XCTAssertEqual(bar.selectionBox.state, .off)
        bar.close(nil)
        select(4, 3)
        bar.show(replace: false)
        XCTAssertEqual(bar.selectionBox.state, .on)
        assertSame(bar.findField.value, "\r\n\r")
    }

    /// AC-20: a CR copied in the editor, pasted into the replacement, replaces each `;` with a CR.
    func testPasteIntoReplacement() async throws {
        make("x\ry;z;")
        select(1, 1)
        tv.copy(nil)
        bar.show(replace: true)
        bar.findField.value = ";"
        let e = try focus(bar.replaceField)
        e.selectAll(nil)
        e.paste(nil)
        assertSame(bar.replaceField.value, "\r")
        XCTAssertEqual(e.textStorage?.length, 1)
        await bar.startReplaceAll()?.value
        assertSame(tv.string, "x\ry\rz\r")
    }

    /// The label is one character; it goes back to the clipboard and to the editor as the same break.
    func testCopyCutDeleteAndUndo() throws {
        make("-", ending: .cr)
        bar.show(replace: false)
        let e = try focus(bar.findField)
        pasteboard.clearContents()
        pasteboard.setString("a\r\nb\nc\rd", forType: .string)
        e.paste(nil)
        assertSame(bar.findField.value, "a\r\nb\nc\rd")
        XCTAssertEqual(e.textStorage?.length, 7, "each break is one character")
        // The end of the event: what follows is a step of its own.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        e.setSelectedRange(NSRange(location: 1, length: 1))
        e.copy(nil)
        assertSame(try XCTUnwrap(pasteboard.string(forType: .string)), "\r\n")
        select(1, 0)
        doc.undoManager.beginUndoGrouping()
        tv.paste(nil)
        doc.undoManager.endUndoGrouping()
        assertSame(tv.string, "-\r\n")

        e.setSelectedRange(NSRange(location: 2, length: 0))
        e.breakUndoCoalescing()
        e.deleteBackward(nil)
        assertSame(bar.findField.value, "ab\nc\rd")
        e.undo(nil)
        assertSame(bar.findField.value, "a\r\nb\nc\rd")
        e.redo(nil)
        assertSame(bar.findField.value, "ab\nc\rd")
        assertSame(tv.string, "-\r\n")

        e.setSelectedRange(NSRange(location: 2, length: 3))
        e.cut(nil)
        assertSame(try XCTUnwrap(pasteboard.string(forType: .string)), "\nc\r")
        assertSame(bar.findField.value, "abd")
    }

    /// ⌘Z in a field takes back the field's own changes; after “Replace All”, and when nothing was typed there, the
    /// document's.
    func testUndoReachesTheDocument() async throws {
        make("a b a")
        let undoOfDocument = WindowUndo(doc.undoManager)
        window.delegate = undoOfDocument
        bar.show(replace: true)
        let e = try focus(bar.findField)
        func type(_ s: String) {
            e.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        bar.replaceField.value = "c"
        await Task.yield()
        e.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
        doc.undoManager.beginUndoGrouping()
        await bar.startReplaceAll()?.value
        doc.undoManager.endUndoGrouping()
        assertSame(tv.string, "c b c")
        e.undo(nil)
        assertSame(tv.string, "a b a")
        assertSame(bar.findField.value, "a")
        e.redo(nil)
        assertSame(tv.string, "c b c")
        e.undo(nil)

        // Typed after that: the field's again, and undoing all of it does not go on into the document.
        e.breakUndoCoalescing()
        type("z")
        e.undo(nil)
        e.undo(nil)
        assertSame(tv.string, "a b a")
        XCTAssertTrue(doc.undoManager.canRedo)
        withExtendedLifetime(undoOfDocument) {}
    }

    private final class WindowUndo: NSObject, NSWindowDelegate {
        let manager: UndoManager
        init(_ manager: UndoManager) { self.manager = manager }
        func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { manager }
    }

    /// ⌘E and typing next to a label keep the field's font, and the label survives losing the focus.
    func testUseSelectionAndTyping() throws {
        make("a\r\nb")
        bar.show(replace: false)
        let e = try focus(bar.findField)
        select(0, 4)
        bar.useSelectionForFind()
        assertSame(bar.findField.value, "a\r\nb")
        let current = try XCTUnwrap(bar.findField.currentEditor() as? BreakFieldEditor, "still editing")
        XCTAssertTrue(current === e)
        e.setSelectedRange(NSRange(location: 2, length: 0))
        e.insertText("z", replacementRange: NSRange(location: NSNotFound, length: 0))
        assertSame(bar.findField.value, "a\r\nzb")
        XCTAssertEqual(e.textStorage?.attribute(.font, at: 2, effectiveRange: nil) as? NSFont, bar.findField.font)
        window.makeFirstResponder(nil)
        assertSame(bar.findField.value, "a\r\nzb")
    }

    /// The label is searched and substituted literally with any mix of “Regex” and “Escapes”.
    func testLiteralWithAnyOptions() async {
        for regex in [false, true] {
            for specials in [false, true] {
                for (piece, expected) in [("\n", "a\r;b;c\r"), ("\r", "a;\nb\nc;"), ("\r\n", "a;b\nc\r")] {
                    make("a\r\nb\nc\r")
                    bar.show(replace: true)
                    if regex { bar.regexBox.performClick(nil) }
                    if specials { bar.specialsBox.performClick(nil) }
                    bar.wordBox.performClick(nil) // has no effect on line breaks
                    bar.findField.value = piece
                    bar.replaceField.value = ";"
                    await bar.startReplaceAll()?.value
                    XCTAssertEqual(Array(tv.string.utf16), Array(expected.utf16), "regex \(regex) specials \(specials) \(Array(piece.utf16))")
                    // And as the replacement.
                    bar.wordBox.performClick(nil)
                    bar.findField.value = ";"
                    bar.replaceField.value = piece
                    await bar.startReplaceAll()?.value
                    assertSame(tv.string, "a\r\nb\nc\r")
                    window.close()
                }
            }
        }
    }

    /// In a regular expression the label stays one literal before a quantifier, after `\` and with the flag `x`.
    func testLabelInsideExpression() async {
        for (before, after) in [("", "+"), ("(?x) ", " +"), ("\\", "+")] {
            make("a\r\n\r\nb")
            bar.show(replace: true)
            bar.regexBox.performClick(nil)
            let field = NSMutableString(string: before)
            field.append("\r\n")
            field.append(after)
            bar.findField.value = field as String
            bar.replaceField.value = ";"
            await bar.startReplaceAll()?.value
            assertSame(tv.string, "a;b")
            window.close()
        }
    }

    /// Inside `[…]` and `\Q…\E` there are no groups: the label adds no characters to search for.
    func testLabelInsideClassAndQuote() async {
        let cases = [
            ("[", "*]", "f(x)__y"), ("(?x)[", "]", "f(x)__y"), ("[^", "*]", "____\r\n_"),
            ("[]", "*]", "f(x)__y"), ("[\\[", "*]", "f(x)__y"), ("[[a]", "*]", "f(x)__y"), ("[\\", "*]", "f(x)__y"),
            ("(?x) # [\n", "+", "f(x)_y"), ("\\[|", "+", "f(x)_y"),
            ("\\Q", "\\E", "f(x)_y"), ("(?x)\\Q", "\\E", "f(x)_y"), ("\\Q[\\E|", "+", "f(x)_y"),
        ]
        for (before, after, expected) in cases {
            make("f(x)\r\ny")
            bar.show(replace: true)
            bar.regexBox.performClick(nil)
            // Typed text around one label of a CRLF; a raw LF ends a comment.
            let field = NSMutableAttributedString(string: before)
            field.append(LineBreakAttachment.string("\r\n", attributes: [:]))
            field.append(NSAttributedString(string: after))
            bar.findField.attributedStringValue = field
            bar.replaceField.value = "_"
            await bar.startReplaceAll()?.value
            XCTAssertEqual(Array(tv.string.utf16), Array(expected.utf16), before + "⏎" + after)
            window.close()
        }
    }

    /// VoiceOver names the break instead of reading an attachment character.
    func testVoiceOver() throws {
        make("-")
        bar.show(replace: false)
        bar.findField.value = "a\r\n"
        let spoken = "a " + LineBreakAttachment.spoken(.crlf) + " "
        XCTAssertEqual(bar.findField.cell?.accessibilityValue() as? String, spoken)
        let e = try focus(bar.findField)
        XCTAssertEqual(e.accessibilityValue(), spoken)
        XCTAssertEqual(e.accessibilityString(for: NSRange(location: 1, length: 1)), " " + LineBreakAttachment.spoken(.crlf) + " ")
        let label = e.textStorage?.attribute(.attachment, at: 1, effectiveRange: nil) as? LineBreakAttachment
        XCTAssertEqual(label?.image?.accessibilityDescription, LineBreakAttachment.spoken(.crlf))
    }

    /// An invalid expression turns the text of a rich field red, also while it is edited.
    func testInvalidExpressionIsRed() throws {
        make("-")
        bar.show(replace: false)
        bar.regexBox.performClick(nil)
        let e = try focus(bar.findField)
        e.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertNil(bar.makeSearch())
        XCTAssertEqual(e.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemRed)
    }
}
