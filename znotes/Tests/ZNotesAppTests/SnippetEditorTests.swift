import AppKit
import XCTest
import ZNotesCore

@testable import ZNotesApp

@MainActor
final class SnippetEditorTests: XCTestCase {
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
    private func open(_ marked: String, name: String, settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        completion.close()
        window?.close()
        let caret = (marked as NSString).range(of: "|").location
        document = Document(text: marked.replacingOccurrences(of: "|", with: ""),
                            fileURL: URL(fileURLWithPath: "/tmp/\(name)"),
                            lineEnding: marked.contains("\r\n") ? .crlf : .lf)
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
    private func backtab() { key(#selector(NSResponder.insertBacktab(_:))) }
    private func escape() { key(#selector(NSResponder.cancelOperation(_:))) }
    private func backspace() { key(#selector(NSResponder.deleteBackward(_:))) }
    private func shortcut() { key(#selector(NSTextView.complete(_:))) }

    private var selected: String { view.text.substring(with: view.selectedRange()) }
    private var beforeCaret: String { view.text.substring(to: view.selectedRange().location) }

    // AC-27
    func testGoForWithTabs() {
        var settings = AppSettings()
        settings.indentWithSpaces = false
        open("func main() {\n\t|\n}\n", name: "a.go", settings: settings)
        type("for")
        XCTAssertEqual(completion.items.first, "for")
        XCTAssertEqual(completion.snippetRows.first, 0)
        tab()
        let inserted = "func main() {\n\tfor i := 0; i < n; i++ {\n\t\t\n\t}\n}\n"
        XCTAssertEqual(view.string, inserted)
        XCTAssertEqual(selected, "0")
        tab()
        XCTAssertEqual(selected, "n")
        type("10")
        tab()
        XCTAssertEqual(beforeCaret, "func main() {\n\tfor i := 0; i < 10; i++ {\n\t\t")
        // After the last field Tab indents again.
        tab()
        XCTAssertEqual(beforeCaret, "func main() {\n\tfor i := 0; i < 10; i++ {\n\t\t\t")
    }

    // IVZH-209: the abbreviation typed in full is left as it is by Enter.
    func testSQLEnterBreaksTheLineAndTabPutsTheSnippet() {
        // Alone in the list, and with another word under it.
        for text in ["|", "selection\n|"] {
            open(text, name: "a.sql")
            let before = view.string
            type("select")
            XCTAssertEqual(completion.snippetRows.first, 0, text)
            enter()
            XCTAssertEqual(view.string, before + "select\n", text)
            XCTAssertEqual(completion.items, [], text)
            XCTAssertNil(view.snippet, text)

            open(text, name: "a.sql")
            type("select")
            tab()
            XCTAssertTrue(view.string.hasPrefix(before + "select "), view.string)
            XCTAssertNotNil(view.snippet, text)
        }
    }

    // SQL takes the abbreviation in any case.
    func testSQLEnterAfterAnAbbreviationInCapitalsBreaksTheLine() {
        open("|", name: "a.sql")
        type("SELECT")
        XCTAssertEqual(completion.snippetRows.first, 0)
        enter()
        XCTAssertEqual(view.string, "SELECT\n")
        XCTAssertNil(view.snippet)
    }

    func testEnterAfterPartOfAnAbbreviationPutsTheSnippetOfTheFirstRow() {
        open("<p>|</p>", name: "a.html")
        type("tab")
        XCTAssertEqual(completion.items, ["table"])
        XCTAssertEqual(completion.snippetRows, [0])
        enter()
        XCTAssertTrue(view.string.hasPrefix("<p><table>"), view.string)
        XCTAssertNotNil(view.snippet)
    }

    func testHTMLEnterAfterAWordThatIsAnAbbreviationBreaksTheLine() {
        open("<body>\n  |\n</body>", name: "a.html")
        type("<p>Fill in the form")
        XCTAssertEqual(completion.snippetRows, [0])
        enter()
        XCTAssertEqual(view.string, "<body>\n  <p>Fill in the form\n  </p>\n</body>")
    }

    func testPythonEnterAfterIfBreaksTheLineWithItsIndent() {
        open("    |", name: "a.py")
        type("if")
        XCTAssertEqual(completion.snippetRows.first, 0)
        enter()
        XCTAssertEqual(view.string, "    if\n    ")
    }

    func testArrowsThenEnterPutTheSnippet() {
        // Away from the snippet and back to it, and a list of one row.
        for (text, keys) in [("selection\n|", 2), ("|", 1)] {
            open(text, name: "a.sql")
            type("select")
            for _ in 0..<keys { key(#selector(NSResponder.moveDown(_:))) }
            XCTAssertEqual(completion.selected, 0, text)
            enter()
            XCTAssertNotNil(view.snippet, text)
        }
        open("formula = 1\n|", name: "a.py")
        type("for")
        key(#selector(NSResponder.moveUp(_:)))
        enter()
        XCTAssertEqual(view.string, "formula = 1\nformula")
    }

    func testTheArrowsAreForgottenWhenTheListChanges() {
        open("|", name: "a.py")
        type("i")
        shortcut()
        key(#selector(NSResponder.moveDown(_:)))
        type("f")
        enter()
        XCTAssertEqual(view.string, "if\n")
    }

    func testAListOpenedByTheShortcutHasTheSameRules() {
        open("if|", name: "a.py")
        shortcut()
        XCTAssertEqual(completion.snippetRows.first, 0)
        enter()
        XCTAssertEqual(view.string, "if\n")
        open("if|", name: "a.py")
        shortcut()
        tab()
        XCTAssertEqual(selected, "condition")
    }

    func testAClickPutsTheSnippetTypedInFull() {
        open("|", name: "a.py")
        type("if")
        document.undoManager.beginUndoGrouping()
        completion.click(row: 0)
        document.undoManager.endUndoGrouping()
        XCTAssertEqual(selected, "condition")
    }

    func testOneUndoRightAfterTheSnippetTakesItAway() {
        open("x = 1\n|", name: "a.go")
        type("for")
        tab()
        XCTAssertTrue(view.string.hasPrefix("x = 1\nfor i := 0;"))
        document.undoManager.undo()
        XCTAssertEqual(view.string, "x = 1\nfor")
        // The fields are gone with it: Tab is the plain one.
        tab()
        XCTAssertNil(view.snippet)
        XCTAssertEqual(view.string, "x = 1\nfor ")
    }

    // FR-43
    func testTypedInFullComesFirstOtherwiseAfterTheWords() {
        open("formula = 1\n|", name: "a.py")
        type("fo")
        XCTAssertEqual(completion.items, ["formula", "for", "for"])
        XCTAssertEqual(completion.snippetRows, [2])
        type("r")
        XCTAssertEqual(completion.items, ["for", "formula"])
        XCTAssertEqual(completion.snippetRows, [0])
    }

    // FR-44
    func testShiftTabAndEsc() {
        open("    |", name: "a.py")
        type("for")
        tab()
        XCTAssertEqual(view.string, "    for item in items:\n        pass")
        XCTAssertEqual(selected, "item")
        tab()
        XCTAssertEqual(selected, "items")
        backtab()
        XCTAssertEqual(selected, "item")
        backtab()
        XCTAssertEqual(selected, "item")
        type("x")
        tab()
        XCTAssertEqual(selected, "items")
        escape()
        XCTAssertNil(view.snippet)
        XCTAssertEqual(view.string, "    for x in items:\n        pass")
    }

    func testFieldsFollowWhatIsTypedAndDeleted() {
        open("|", name: "a.js")
        type("function")
        tab()
        type("sum")
        tab()
        type("a, bb")
        backspace()
        backtab()
        XCTAssertEqual(selected, "sum")
        tab()
        XCTAssertEqual(selected, "a, b")
        tab()
        type("return")
        XCTAssertEqual(view.string, "function sum(a, b) {\n    return\n}")
    }

    func testAnEmptyFieldAndOneDeleted() {
        open("|", name: "a.rs")
        type("fn")
        tab()
        tab()
        XCTAssertEqual(view.selectedRange(), NSRange(location: 8, length: 0))
        type("x: u8")
        backtab()
        backspace()
        tab()
        XCTAssertEqual(selected, "x: u8")
    }

    func testAChangeOutsideTheFieldEndsTheFields() {
        open("|", name: "a.js")
        type("if")
        tab()
        XCTAssertNotNil(view.snippet)
        view.setSelectedRange(NSRange(location: view.text.length, length: 0))
        type(";")
        XCTAssertNil(view.snippet)
    }

    func testAKeyWithTheCaretElsewhereIsForTheText() {
        open("|", name: "a.js")
        type("if")
        tab()
        view.setSelectedRange(NSRange(location: view.text.length, length: 0))
        tab()
        XCTAssertNil(view.snippet)
        XCTAssertEqual(view.string, "if (condition) {\n    \n}   ")
    }

    // The order of the keys: the list of completions before the fields.
    func testTheListTakesTabBeforeTheFields() {
        open("counter = 0\n|", name: "a.js")
        type("while")
        tab()
        type("cou")
        XCTAssertEqual(completion.items, ["counter"])
        tab()
        XCTAssertEqual(view.string, "counter = 0\nwhile (counter) {\n    \n}")
        XCTAssertNotNil(view.snippet)
        tab()
        XCTAssertEqual(beforeCaret, "counter = 0\nwhile (counter) {\n    ")
        XCTAssertNil(view.snippet)
    }

    func testEscClosesTheListAndThenTheFields() {
        open("counter = 0\n|", name: "a.js")
        type("while")
        tab()
        type("cou")
        escape()
        XCTAssertEqual(completion.items, [])
        XCTAssertNotNil(view.snippet)
        escape()
        XCTAssertNil(view.snippet)
    }

    func testTheLineBreaksOfTheFile() {
        open("a = 1\r\n|", name: "a.py")
        type("if")
        tab()
        XCTAssertEqual(Array(view.string.utf8), Array("a = 1\r\nif condition:\r\n    pass".utf8))
        XCTAssertEqual(selected, "condition")
        tab()
        XCTAssertEqual(selected, "pass")
    }

    func testSQLTakesTheCaseOfWhatIsTyped() {
        open("|", name: "a.sql")
        type("DEL")
        XCTAssertEqual(completion.items, ["DELETE", "delete"])
        key(#selector(NSResponder.moveDown(_:)))
        enter()
        XCTAssertEqual(view.string, "DELETE FROM table_name\nWHERE condition;")
    }

    func testNoSnippetsInStringsCommentsAfterADotOrInPlainText() {
        for (text, name) in [("x = \"|", "a.py"), ("# |", "a.py"), ("a.|", "a.js"), ("|", "a.txt"), ("<div |", "a.html"),
                             ("<|", "a.html")] {
            open(text, name: name)
            type("fo")
            shortcut()
            XCTAssertEqual(completion.snippetRows, [], text)
        }
    }

    // AC-28
    func testClosingTagInHTML() {
        open("|", name: "a.html")
        type("<div>")
        XCTAssertEqual(view.string, "<div></div>")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0))
        type("<br>")
        XCTAssertEqual(view.string, "<div><br></div>")
    }

    func testTagTypedAgainIsNotClosedTwice() {
        open("<div|</div>", name: "a.html")
        type(" id=a>")
        XCTAssertEqual(view.string, "<div id=a></div>")
        type("<div>")
        XCTAssertEqual(view.string, "<div id=a><div></div></div>")
    }

    func testClosingTagCanBeSwitchedOffAndIsOnlyInHTML() {
        var settings = AppSettings()
        settings.closeHTMLTags = false
        open("|", name: "a.html", settings: settings)
        type("<div>")
        XCTAssertEqual(view.string, "<div>")
        open("|", name: "a.ts")
        type("Array<div>")
        XCTAssertEqual(view.string, "Array<div>")
    }

    func testAnHTMLSnippet() {
        open("<body>\n  |\n</body>", name: "a.html")
        type("ul")
        tab()
        XCTAssertEqual(view.string, "<body>\n  <ul>\n      <li>item</li>\n      <li></li>\n  </ul>\n</body>")
        XCTAssertEqual(selected, "item")
    }
}
