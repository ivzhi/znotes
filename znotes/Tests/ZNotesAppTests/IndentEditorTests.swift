import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Tab, ⇧Tab, Enter and Backspace in the real editor (IVZH-26, PR A): AC-1…6 and FR-3, 6, 8, 9.
final class IndentEditorTests: XCTestCase {
    var doc: Document!
    var editor: EditorController!
    var tv: ZTextView { editor.textView }
    var window: NSWindow!

    private func make(_ text: String, ext: String? = nil, settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        doc = Document(text: text, fileURL: ext.map { URL(fileURLWithPath: "/tmp/znotes-indent-test.\($0)") })
        doc.undoManager.groupsByEvent = false
        editor = doc.makeEditorIfNeeded(settings: settings)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
    }

    override func tearDown() {
        window?.close()
        super.tearDown()
    }

    private var text: String { tv.string }
    private var caret: Int { tv.selectedRange().location }

    private func type(_ s: String) {
        doc.undoManager.beginUndoGrouping()
        for ch in s { tv.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        doc.undoManager.endUndoGrouping()
    }

    /// Native edits register undo and need an open group (the test undo manager does not group by event).
    private func grouped(_ body: () -> Void) {
        doc.undoManager.beginUndoGrouping()
        body()
        doc.undoManager.endUndoGrouping()
    }

    private func tab() { grouped { tv.insertTab(nil) } }
    private func backtab() { grouped { tv.insertBacktab(nil) } }
    private func enter() { grouped { tv.doCommand(by: #selector(NSResponder.insertNewline(_:))) } }
    private func backspace() { grouped { tv.doCommand(by: #selector(NSResponder.deleteBackward(_:))) } }

    // AC-1
    func testTabTwiceIndentsEveryLineAndBacktabRestores() {
        make("a\nb\nc")
        tv.setSelectedRange(NSRange(location: 0, length: 5))
        tab()
        tab()
        XCTAssertEqual(text, "        a\n        b\n        c")
        XCTAssertEqual(tv.selectedRange().length, text.utf16.count, "the selection stays on the shifted lines")
        backtab()
        backtab()
        XCTAssertEqual(text, "a\nb\nc")
    }

    // AC-2
    func testTabOnOneFullySelectedLineShiftsIt() {
        make("first\nsecond\nthird")
        tv.setSelectedRange(NSRange(location: 6, length: 6))
        tab()
        XCTAssertEqual(text, "first\n    second\nthird")
    }

    func testTabOnPartialSelectionStillReplacesIt() {
        make("abcdef")
        tv.setSelectedRange(NSRange(location: 1, length: 2))
        tab()
        XCTAssertEqual(text, "a   def", "spaces up to the next level, replacing the selection")
    }

    // AC-3
    func testGoFileWithTabsInsertsTabAndShowsIt() {
        make("package main\n\nfunc main() {\n\tx()\n\ty()\n}\n", ext: "go")
        XCTAssertEqual(editor.indent, .tabs)
        XCTAssertEqual(editor.indent.statusTitle, L("Табуляция", "Tabs"))
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tab()
        XCTAssertTrue(text.hasPrefix("\tpackage"))
        XCTAssertEqual(doc.effectiveIndent(settings: AppSettings(), text: tv.text), .tabs)
    }

    func testTwoSpaceFileInsertsTwoSpaces() {
        make("a:\n  b:\n    c: 1\n  d: 2\n", ext: "yml")
        XCTAssertEqual(editor.indent, .spaces(2))
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tab()
        XCTAssertTrue(text.hasPrefix("  a:"))
    }

    func testOpeningDoesNotChangeText() {
        let src = "x\n\ty\n"
        make(src)
        XCTAssertEqual(text, src)
        XCTAssertFalse(doc.isDirty)
    }

    // AC-4
    func testEnterKeepsIndent() {
        make("    foo", ext: "txt")
        tv.setSelectedRange(NSRange(location: 7, length: 0))
        enter()
        XCTAssertEqual(text, "    foo\n    ")
        XCTAssertEqual(caret, 12)
    }

    func testEnterInsideIndentCopiesOnlyPartBeforeCaret() {
        make("        foo")
        tv.setSelectedRange(NSRange(location: 4, length: 0))
        enter()
        XCTAssertEqual(text, "    \n        foo")
    }

    // AC-5
    func testEnterBetweenBracesInJS() {
        make("{}", ext: "js")
        tv.setSelectedRange(NSRange(location: 1, length: 0))
        enter()
        XCTAssertEqual(text, "{\n    \n}")
        XCTAssertEqual(caret, 6, "caret in the middle line after the indent")
        doc.undoManager.undo()
        XCTAssertEqual(text, "{}")
    }

    // FR-6
    func testEnterAfterOpeningBracketAndPythonColon() {
        make("function f() {", ext: "js")
        tv.setSelectedRange(NSRange(location: 14, length: 0))
        enter()
        XCTAssertEqual(text, "function f() {\n    ")
        make("if x:", ext: "py")
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        enter()
        XCTAssertEqual(text, "if x:\n    ")
        make("note:", ext: "txt")
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        enter()
        XCTAssertEqual(text, "note:\n", "plain text knows no blocks")
    }

    // AC-6
    func testBackspaceRemovesWholeLevel() {
        make("        x")
        doc.indentOverride = .spaces(4) // the file alone would read as 8-space indent (FR-2)
        editor.refreshIndent()
        tv.setSelectedRange(NSRange(location: 8, length: 0))
        backspace()
        XCTAssertEqual(text, "    x")
        XCTAssertEqual(caret, 4)
        backspace()
        XCTAssertEqual(text, "x")
        backspace()
        XCTAssertEqual(text, "x", "nothing before the caret")
    }

    func testBackspaceAfterTextDeletesOneCharacter() {
        make("    ab")
        tv.setSelectedRange(NSRange(location: 6, length: 0))
        backspace()
        XCTAssertEqual(text, "    a")
    }

    // FR-8
    func testClosingBracketTypedFirstOnLineOutdents() {
        make("function f() {", ext: "js")
        tv.setSelectedRange(NSRange(location: 14, length: 0))
        enter()
        type("x")
        enter()
        type("}")
        XCTAssertEqual(text, "function f() {\n    x\n}")
        XCTAssertEqual(caret, text.utf16.count)
        make("    }", ext: "txt")
        tv.setSelectedRange(NSRange(location: 4, length: 0))
        type(")")
        XCTAssertEqual(text, "    )}", "no change outside known languages")
    }

    // FR-9
    func testEnterWorksAtEveryCaret() {
        make("  a\n  b\nc", ext: "txt")
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        tv.addCaret(at: 7)
        enter()
        XCTAssertEqual(text, "  a\n  \n  b\n  \nc")
        XCTAssertEqual(tv.selectedRange().location, 6)
        XCTAssertEqual(tv.extraRanges.map(\.location), [13])
        type("x")
        XCTAssertEqual(text, "  a\n  x\n  b\n  x\nc")
    }

    // Paste is not reformatted; block selection Tab works as before.
    func testPasteIsNotReformatted() {
        make("    ")
        tv.setSelectedRange(NSRange(location: 4, length: 0))
        let pb = NSPasteboard(name: NSPasteboard.Name("znotes-indent-\(UUID().uuidString)"))
        tv.pasteboard = pb
        pb.setString("a\n\tb\n", forType: .string)
        grouped { tv.paste(nil) }
        XCTAssertEqual(text, "    a\n\tb\n")
        pb.releaseGlobally()
    }

    func testTabInBlockSelectionTypesAtColumn() {
        make("abcd\nefgh")
        tv.setBlock(BlockSelection(lines: 0...1, column: 1))
        tab()
        XCTAssertEqual(text, "a   bcd\ne   fgh")
    }

    // FR-3: the choice belongs to one tab
    func testChoiceChangesOnlyThisTab() {
        make("x")
        let other = Document(text: "y")
        let otherEditor = other.makeEditorIfNeeded(settings: AppSettings())
        doc.indentOverride = .tabs
        editor.refreshIndent()
        XCTAssertEqual(editor.indent, .tabs)
        XCTAssertEqual(otherEditor.indent, .spaces(4))
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tab()
        XCTAssertEqual(text, "\tx")
    }

    func testChoiceBeatsFileAndSurvivesReload() {
        make("a\n\tb\n\tc\n")
        XCTAssertEqual(editor.indent, .tabs)
        doc.indentOverride = .spaces(2)
        editor.refreshIndent()
        doc.apply(DecodedText(text: "a\n\tb\n", encoding: .utf8, hasBOM: false, lineEnding: .lf, mixedLineEndings: false))
        XCTAssertEqual(editor.indent, .spaces(2))
    }

    func testSettingsDefaultAppliesWhereFileShowsNothing() {
        var s = AppSettings()
        s.indentWithSpaces = false
        make("one\ntwo", settings: s)
        XCTAssertEqual(editor.indent, .tabs)
        s.indentWithSpaces = true
        s.tabWidth = 2
        editor.apply(settings: s)
        XCTAssertEqual(editor.indent, .spaces(2))
    }

    // FR-10
    func testConvertIndentation() {
        make("\tif x:\n\t\ty\n  z\n")
        XCTAssertTrue(tv.convertIndentation(to: .spaces(4)))
        XCTAssertEqual(text, "    if x:\n        y\n  z\n")
        doc.undoManager.undo()
        XCTAssertEqual(text, "\tif x:\n\t\ty\n  z\n", "one undo step")
        XCTAssertFalse(tv.convertIndentation(to: .tabs), "nothing to change")
        XCTAssertEqual(text, "\tif x:\n\t\ty\n  z\n")
    }
}
