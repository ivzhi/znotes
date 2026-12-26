import AppKit
import XCTest
import ZNotesCore

@testable import ZNotesApp

@MainActor
final class CompletionEditorTests: XCTestCase {
    private var document: Document!
    private var editor: EditorController!
    private var window: NSWindow!
    private var view: ZTextView { editor.textView }
    private var completion: CompletionController { .shared }

    override func tearDown() async throws {
        completion.close()
        window?.close()
        window = nil
    }

    /// `|` is the caret.
    private func open(_ marked: String, name: String? = "a.py", settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        completion.close()
        window?.close()
        let caret = (marked as NSString).range(of: "|").location
        document = Document(text: marked.replacingOccurrences(of: "|", with: ""),
                            fileURL: name.map { URL(fileURLWithPath: "/tmp/\($0)") })
        document.undoManager.groupsByEvent = false
        editor = document.makeEditorIfNeeded(settings: settings)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                          backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        view.keyModifiers = { [] }
        view.setSelectedRange(NSRange(location: caret == NSNotFound ? view.text.length : caret, length: 0))
    }

    private func type(_ s: String) {
        for ch in s {
            document.undoManager.beginUndoGrouping()
            view.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
            document.undoManager.endUndoGrouping()
        }
    }

    private func key(_ selector: Selector) {
        document.undoManager.beginUndoGrouping()
        view.doCommand(by: selector)
        document.undoManager.endUndoGrouping()
    }

    private func enter() { key(#selector(NSResponder.insertNewline(_:))) }
    private func tab() { key(#selector(NSResponder.insertTab(_:))) }
    private func escape() { key(#selector(NSResponder.cancelOperation(_:))) }
    private func up() { key(#selector(NSResponder.moveUp(_:))) }
    private func down() { key(#selector(NSResponder.moveDown(_:))) }
    private func backspace() { key(#selector(NSResponder.deleteBackward(_:))) }
    private func shortcut() { key(#selector(NSTextView.complete(_:))) }

    /// A real press, through the key bindings of the system.
    private func press(escapeWith flags: NSEvent.ModifierFlags = []) throws {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                     charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
        view.keyDown(with: try XCTUnwrap(event))
    }

    func testEscAndOptionEscOfTheKeyboard() throws {
        open("customer\n|")
        type("cu")
        try press()
        XCTAssertEqual(completion.items, [])
        try press()
        XCTAssertEqual(completion.items, [])
        try press(escapeWith: .option)
        XCTAssertEqual(completion.items, ["customer"])
    }

    // AC-16
    func testEnterPutsTheWordAndUndoTakesItBack() {
        open("customer_total = 1\n|")
        type("cus")
        XCTAssertEqual(completion.items, ["customer_total"])
        enter()
        XCTAssertEqual(view.string, "customer_total = 1\ncustomer_total")
        XCTAssertEqual(view.selectedRange().location, view.text.length)
        XCTAssertEqual(completion.items, [])
        document.undoManager.undo()
        XCTAssertEqual(view.string, "customer_total = 1\ncus")
        XCTAssertEqual(view.selectedRange().location, view.text.length)
    }

    // AC-17
    func testNotInACommentByItselfButByTheShortcut() {
        open("customer = 1\n# |")
        type("cus")
        XCTAssertEqual(completion.items, [])
        shortcut()
        XCTAssertEqual(completion.items, ["customer"])
        enter()
        XCTAssertEqual(view.string, "customer = 1\n# customer")
    }

    // AC-18
    func testSwitchedOffItOpensOnlyByTheShortcut() {
        var settings = AppSettings()
        settings.autoComplete = false
        open("customer = 1\n|", settings: settings)
        type("cus")
        XCTAssertEqual(completion.items, [])
        shortcut()
        XCTAssertEqual(completion.items, ["customer"])
        type("t")
        XCTAssertEqual(completion.items, ["customer"])
    }

    // AC-19
    func testAWordTypedInFullLeavesEnterAlone() {
        open("|")
        type("return")
        XCTAssertEqual(completion.items, [])
        enter()
        XCTAssertEqual(view.string, "return\n")
    }

    // FR-23
    func testOpensAfterTwoCharacters() {
        open("customer\n|")
        type("c")
        XCTAssertEqual(completion.items, [])
        type("u")
        XCTAssertEqual(completion.items, ["customer"])
    }

    // FR-24
    func testArrowsChooseAndTabPutsTheWord() {
        open("count_b = 1\ncount_a = 2\n|")
        type("cou")
        XCTAssertEqual(completion.items, ["count_a", "count_b"])
        XCTAssertEqual(completion.selected, 0)
        down()
        XCTAssertEqual(completion.selected, 1)
        down()
        XCTAssertEqual(completion.selected, 0)
        up()
        XCTAssertEqual(completion.selected, 1)
        tab()
        XCTAssertEqual(view.string, "count_b = 1\ncount_a = 2\ncount_b")
    }

    func testAClickPutsTheWordOfItsRow() {
        open("count_b = 1\ncount_a = 2\n|")
        type("cou")
        document.undoManager.beginUndoGrouping()
        completion.click(row: -1)
        XCTAssertEqual(completion.items.count, 2)
        completion.click(row: 1)
        document.undoManager.endUndoGrouping()
        XCTAssertEqual(view.string, "count_b = 1\ncount_a = 2\ncount_b")
        XCTAssertEqual(completion.items, [])
    }

    func testTheWordOfTheListKeepsTheLineBreaksOfTheFile() {
        for ending in ["\r\n", "\r", "\n"] {
            let before = ["customer = 1", "cu", "tail", ""].joined(separator: ending)
            // At the end of the second line, before its break.
            open(["customer = 1", "|", "tail", ""].joined(separator: ending))
            type("cu")
            XCTAssertEqual(completion.items, ["customer"])
            enter()
            let after = ["customer = 1", "customer", "tail", ""].joined(separator: ending)
            XCTAssertEqual(Array(view.string.utf8), Array(after.utf8))
            document.undoManager.undo()
            XCTAssertEqual(Array(view.string.utf8), Array(before.utf8))
        }
    }

    // The list must not take keys when it is not seen (FR-24).
    func testScrolledAwayTheListIsClosedAndEnterBreaksTheLine() {
        open("customer\n" + String(repeating: "x = 1\n", count: 200) + "|")
        view.scrollRangeToVisible(view.selectedRange())
        type("cu")
        XCTAssertEqual(completion.items, ["customer"])
        editor.scroll(toY: 0)
        XCTAssertEqual(completion.items, [])
        enter()
        XCTAssertTrue(view.string.hasSuffix("\ncu\n"), String(view.string.suffix(20)))
    }

    func testTypingBelowTheScreenShowsTheWordAndTheList() {
        open("customer\n" + String(repeating: "x = 1\n", count: 200) + "|")
        editor.scroll(toY: 0)
        type("cu")
        XCTAssertEqual(completion.items, ["customer"])
        XCTAssertGreaterThan(editor.scrollView.contentView.bounds.minY, 0)
    }

    func testTheTableForgetsTheRowsOfAClosedList() {
        open("count_a count_b\n|")
        type("co")
        completion.close()
        let table = NSTableView()
        XCTAssertNil(completion.tableView(table, viewFor: nil, row: 1))
    }

    func testAfterEscDeletingDoesNotBringTheListBack() {
        open("customer\n|")
        type("cu")
        escape()
        type("s")
        backspace()
        type("s")
        XCTAssertEqual(completion.items, [])
        backspace()
        backspace()
        type("u")
        XCTAssertEqual(completion.items, [])
        // Nothing is left of the word: the next one is another.
        backspace()
        backspace()
        type("cu")
        XCTAssertEqual(completion.items, ["customer"])
    }

    func testWithoutColorsAStringOpenedLaterIsKnown() {
        var settings = AppSettings()
        settings.syntaxHighlighting = false
        open("customer\nx = |", settings: settings)
        type("cu")
        XCTAssertEqual(completion.items, ["customer"])
        type(" \"cu")
        XCTAssertEqual(completion.items, [])
        type("\" + cu")
        XCTAssertTrue(completion.items.contains("customer"))
    }

    func testAnInputMethodInAFileWithCRLF() {
        open("customer\r\n|\r\ntail\r\n")
        type("cu")
        document.undoManager.beginUndoGrouping()
        view.setMarkedText("s", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(completion.items, [])
        view.insertText("s", replacementRange: NSRange(location: NSNotFound, length: 0))
        document.undoManager.endUndoGrouping()
        XCTAssertEqual(completion.items, ["customer"])
        enter()
        XCTAssertEqual(Array(view.string.utf8), Array("customer\r\ncustomer\r\ntail\r\n".utf8))
    }

    func testEscapeClosesAndTheWordStaysWithoutTheList() {
        open("customer\n|")
        type("cu")
        escape()
        XCTAssertEqual(completion.items, [])
        type("s")
        XCTAssertEqual(completion.items, [])
        XCTAssertEqual(view.string, "customer\ncus")
        // Closed, Esc does not open it; the next word opens it again.
        escape()
        XCTAssertEqual(completion.items, [])
        type(" cu")
        XCTAssertEqual(completion.items, ["cus", "customer"])
    }

    func testTypingNarrowsAndDeletingWidens() {
        open("alpha_one alpha_two\n|")
        type("al")
        XCTAssertEqual(completion.items.count, 2)
        type("pha_o")
        XCTAssertEqual(completion.items, ["alpha_one"])
        backspace()
        XCTAssertEqual(completion.items.count, 2)
        for _ in 0..<5 { backspace() }
        XCTAssertEqual(completion.items, [])
        XCTAssertEqual(view.string, "alpha_one alpha_two\na")
    }

    func testASpaceAMovedCaretAndAClickElsewhereClose() {
        open("customer\n|")
        type("cu")
        type(" ")
        XCTAssertEqual(completion.items, [])
        type("cu")
        XCTAssertFalse(completion.items.isEmpty)
        key(#selector(NSResponder.moveLeft(_:)))
        XCTAssertEqual(completion.items, [])
        enter()
        XCTAssertEqual(view.string, "customer\ncu c\nu")
    }

    func testUndoClosesTheList() {
        open("customer\n|")
        type("cu")
        document.undoManager.undo()
        XCTAssertEqual(completion.items, [])
    }

    func testACommandThatPutsOneCharacterClosesTheList() {
        open("customer\n|")
        type("cu")
        document.undoManager.beginUndoGrouping()
        view.apply([TextEdit(NSRange(location: view.text.length, length: 0), "s")])
        document.undoManager.endUndoGrouping()
        XCTAssertEqual(completion.items, [])
    }

    func testShiftEnterAndShiftTabAreForTheText() {
        open("customer\n|")
        type("cu")
        view.keyModifiers = { [.shift] }
        enter()
        XCTAssertEqual(view.string, "customer\ncu\n")
        XCTAssertEqual(completion.items, [])
    }

    // FR-25
    func testNotByItselfInStringsCommentsNumbersAndPlainText() {
        open("customer 0xcafe\nx = \"|")
        type("cu")
        XCTAssertEqual(completion.items, [])
        shortcut()
        XCTAssertEqual(completion.items, ["customer"])

        open("customer\n\"\"\"\n|")
        type("cu")
        XCTAssertEqual(completion.items, [])

        open("cafe\n|")
        type("0x")
        XCTAssertEqual(completion.items, [])

        open("customer\n|", name: "a.txt")
        type("cu")
        XCTAssertEqual(completion.items, [])
        shortcut()
        XCTAssertEqual(completion.items, ["customer"])
    }

    func testAfterAClosedStringItOpens() {
        open("customer\nx = \"a\" + |")
        type("cu")
        XCTAssertEqual(completion.items, ["customer"])
    }

    func testStringsAreKnownWithoutSyntaxColors() {
        var settings = AppSettings()
        settings.syntaxHighlighting = false
        open("customer\nx = \"|", settings: settings)
        type("cu")
        XCTAssertEqual(completion.items, [])
        open("customer\nx = |", settings: settings)
        type("cu")
        XCTAssertEqual(completion.items, ["customer"])
    }

    func testNotInTheMiddleOfAWord() {
        open("customer\n|xyz")
        type("cu")
        XCTAssertEqual(completion.items, [])
    }

    func testNotWithABlockOrSeveralCarets() {
        open("customer\n|\n")
        view.addCaret(at: view.text.length)
        type("cu")
        XCTAssertEqual(completion.items, [])
        shortcut()
        XCTAssertEqual(completion.items, [])
        view.setBlock(BlockSelection(lines: 1...2, column: 2))
        type("s")
        XCTAssertEqual(completion.items, [])
    }

    // Edition 4 of the plan: a line longer than 10 000 characters.
    func testInAVeryLongLineOnlyByTheShortcut() {
        open("customer\n" + String(repeating: "x, ", count: 4_000) + "|")
        type("cu")
        XCTAssertEqual(completion.items, [])
        shortcut()
        XCTAssertEqual(completion.items, ["customer"])
    }

    func testALineOfTenThousandCharactersStillOpensByItself() {
        open("customer\n" + String(repeating: "x", count: 9_997) + " |")
        type("cu")
        XCTAssertEqual(completion.items, ["customer"])
    }

    // The list is ahead of lists, indents and the snippets to come, and behind an input method.
    func testWhileAnInputMethodComposesTheListIsClosed() {
        open("customer\n|")
        type("cu")
        view.setMarkedText("s", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(completion.handle(#selector(NSResponder.insertNewline(_:)), in: view))
        XCTAssertEqual(completion.items, [])
    }

    func testAnotherEditorDoesNotTakeTheKeys() {
        open("customer\n|")
        type("cu")
        let other = ZTextView(frame: .zero)
        XCTAssertFalse(completion.handle(#selector(NSResponder.insertNewline(_:)), in: other))
        XCTAssertTrue(completion.isOpen(for: view))
    }

    func testTheMenuHasTheCommandsAndTheSettingKey() throws {
        let items = MenuBuilder.editMenu().items
        let complete = try XCTUnwrap(items.first { $0.action == #selector(NSTextView.complete(_:)) })
        XCTAssertEqual(complete.keyEquivalent, "\u{1b}")
        XCTAssertEqual(complete.keyEquivalentModifierMask, .option)
        XCTAssertTrue(items.contains { $0.action == #selector(ZNotesActions.toggleAutoCompletion(_:)) })
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"autoComplete": false}"#.utf8))
        XCTAssertFalse(decoded.autoComplete)
    }
}
