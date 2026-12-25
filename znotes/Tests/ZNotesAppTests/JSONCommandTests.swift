import AppKit
import XCTest
import ZNotesCore

@testable import ZNotesApp

final class JSONCommandTests: XCTestCase {
    private var savedLanguage = L10n.language
    private var document: Document!
    private var editor: EditorController!
    private var window: NSWindow!
    private var messages: [String] = []
    private var view: ZTextView { editor.textView }

    override func setUp() {
        savedLanguage = L10n.language
        L10n.language = .english
        messages = []
    }

    override func tearDown() {
        L10n.language = savedLanguage
        window?.close()
        window = nil
    }

    @MainActor
    private func open(_ text: String, name: String? = nil, settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        window?.close()
        document = Document(text: text, fileURL: name.map { URL(fileURLWithPath: "/tmp/\($0)") })
        document.undoManager.groupsByEvent = false
        editor = document.makeEditorIfNeeded(settings: settings)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                          backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
    }

    @MainActor
    private func run(_ command: JSONCommand) async {
        let runner = TextCommandRunner(document: document, report: { [unowned self] _, text in messages.append(text) })
        await view.runJSON(command, runner: runner).value
    }

    /// An edit of the user: a part of the text is replaced as one step of Undo.
    @MainActor
    private func replace(_ range: NSRange, with text: String) {
        view.apply([TextEdit(range, text)])
    }

    @MainActor
    private func checked() async -> JSONProblem? {
        await editor.jsonDiagnostics.finish()
        return editor.jsonDiagnostics.error
    }

    // AC-12
    @MainActor
    func testFormatThenCompactGivesTheSameText() async {
        let source = #"{"b":1.0,"a":12345678901234567890,"b":"\u0410"}"#
        open(source)
        await run(.format)
        XCTAssertEqual(view.string, """
            {
                "b": 1.0,
                "a": 12345678901234567890,
                "b": "\\u0410"
            }
            """)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 0))
        await run(.compact)
        XCTAssertEqual(view.string, source)
        XCTAssertEqual(messages, [])
    }

    /// New lines get the kind of the tab.
    @MainActor
    func testFormatUsesTheLineBreakOfTheTab() async {
        for ending in LineEnding.allCases {
            open(#"{"a":[1]}"#)
            document.chooseLineEnding(ending)
            await run(.format)
            let br = ending.sequence
            XCTAssertEqual(view.string.debugDescription, "{\(br)    \"a\": [\(br)        1\(br)    ]\(br)}".debugDescription)
        }
    }

    // AC-13, FR-18
    @MainActor
    func testInvalidTextStaysAndTheCaretGoesToTheError() async {
        open(#"{"a":1,}"#)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        await run(.format)
        XCTAssertEqual(view.string, #"{"a":1,}"#)
        XCTAssertFalse(document.isDirty)
        XCTAssertFalse(document.undoManager.canUndo)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 6, length: 0))
        XCTAssertEqual(messages, ["JSON: Ln 1, Col 7: trailing comma"])
    }

    // AC-14, FR-16: a selection in a tab that is not JSON, with the indent of the tab.
    @MainActor
    func testOnlyTheSelectionChanges() async {
        let source = "start\nlog {\"a\":[1]} end\n"
        open(source, name: "server.log")
        document.indentOverride = .tabs
        editor.refreshIndent()
        let range = (source as NSString).range(of: #"{"a":[1]}"#)
        view.setSelectedRange(range)
        await run(.format)
        XCTAssertEqual(view.string, "start\nlog {\n\t\"a\": [\n\t\t1\n\t]\n} end\n")
        XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "{\n\t\"a\": [\n\t\t1\n\t]\n}")
        document.undoManager.undo()
        XCTAssertEqual(view.string, source)
        XCTAssertFalse(document.undoManager.canUndo)
    }

    @MainActor
    func testErrorInASelectionIsPlacedInTheDocument() async {
        open("first\nx [1 2] y")
        view.setSelectedRange(NSRange(location: 8, length: 5))
        await run(.compact)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 11, length: 0))
        XCTAssertEqual(messages, ["JSON: Ln 2, Col 6: a comma or ] is expected"])
    }

    // FR-19 and the empty document
    @MainActor
    func testValidateTellsTheResult() async {
        open("[1]")
        await run(.validate)
        open("[1")
        await run(.validate)
        open("")
        await run(.validate)
        await run(.format)
        open(" \n")
        await run(.compact)
        XCTAssertEqual(messages, ["The JSON is valid", "JSON: Ln 1, Col 3: unexpected end of text",
                                  "The document is empty", "The document is empty", "The document is empty"])
        XCTAssertFalse(document.isDirty)
    }

    @MainActor
    func testLaidOutTextMakesNoStepOfUndo() async {
        open("[\n    1\n]\n")
        await run(.format)
        XCTAssertFalse(document.isDirty)
        XCTAssertFalse(document.undoManager.canUndo)
    }

    // AC-37
    @MainActor
    func testFormatALineOfAMillionCharacters() async {
        let element = #"{"key":"value","n":12345},"#
        open("[" + String(repeating: element, count: 1_000_000 / element.count) + "0]", name: "big.json")
        await run(.format)
        XCTAssertEqual(messages, [])
        XCTAssertGreaterThan(view.lineIndex.lineCount, 100_000)
        await run(.compact)
        XCTAssertEqual(view.lineIndex.lineCount, 1)
    }

    // AC-15, FR-20
    @MainActor
    func testTheTabChecksItselfAfterAPause() async {
        open("{\"a\": \"b\"}", name: "a.json")
        var found = await checked()
        XCTAssertNil(found)
        replace(NSRange(location: 8, length: 1), with: "")
        XCTAssertNil(view.errorMark, "nothing is shown before the pause")
        found = await checked()
        XCTAssertEqual(found?.kind, .unterminatedString)
        XCTAssertEqual(found?.message, "JSON: Ln 1, Col 7: the string is not closed")
        XCTAssertEqual(view.errorMark, 6)
        let mark = view.errorMarkRect
        XCTAssertEqual(mark?.height, 2)
        XCTAssertGreaterThan(mark?.width ?? 0, 0)

        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 1200, height: StatusBarView.height))
        bar.update(line: 1, column: 1, selected: 0, document: document)
        XCTAssertTrue(bar.subviews.contains {
            ($0 as? NSTextField)?.stringValue == "Ln 1, Col 1  · JSON: Ln 1, Col 7: the string is not closed"
        })

        replace(NSRange(location: 8, length: 0), with: "\"")
        XCTAssertNil(view.errorMark, "what was found is about the text before the edit")
        found = await checked()
        XCTAssertNil(found)
    }

    /// "Reopen Closed Tab" may replace a tab, and free its editor, while the text of that tab is checked.
    @MainActor
    func testTabFreedWhileItsTextIsChecked() async throws {
        weak var freedDocument: Document?
        weak var freedEditor: EditorController?
        let diagnostics: JSONDiagnostics = autoreleasepool {
            open("[" + String(repeating: "1,", count: 2_000_000) + "1", name: "a.json")
            freedDocument = document
            freedEditor = editor
            return editor.jsonDiagnostics
        }
        while !diagnostics.checking { try await Task.sleep(for: .milliseconds(1)) }
        autoreleasepool {
            window.contentView = nil
            window.close()
            window = nil
            editor = nil
            document = nil
        }
        XCTAssertNil(freedDocument)
        XCTAssertNil(freedEditor)
        await diagnostics.finish()
        XCTAssertNil(diagnostics.error)
    }

    @MainActor
    func testUnderlineAtTheEndOfTheText() async {
        open("[1", name: "a.json")
        let found = await checked()
        XCTAssertEqual(found?.offset, 2)
        XCTAssertGreaterThan(view.errorMarkRect?.width ?? 0, 0)
    }

    @MainActor
    func testWhichTabsAreChecked() async {
        for (text, name) in [("[", "a.jsonc"), ("[", "a.txt"), ("", "a.json"), (" \n", "a.json")] {
            open(text, name: name)
            let found = await checked()
            XCTAssertNil(found, name)
        }
        // The language chosen by hand counts, whatever the file is called.
        open("[", name: "a.jsonc")
        document.languageOverride = .language("json")
        var found = await checked()
        XCTAssertEqual(found?.kind, .unexpectedEnd)
        document.languageOverride = .plainText
        XCTAssertNil(editor.jsonDiagnostics.error)
        XCTAssertNil(view.errorMark)
        found = await checked()
        XCTAssertNil(found)
    }

    @MainActor
    func testCheckingCanBeSwitchedOff() async {
        var settings = AppSettings()
        settings.validateJSON = false
        open("[", name: "a.json", settings: settings)
        var found = await checked()
        XCTAssertNil(found)
        settings.validateJSON = true
        editor.apply(settings: settings)
        found = await checked()
        XCTAssertNotNil(found)
        settings.validateJSON = false
        editor.apply(settings: settings)
        XCTAssertNil(view.errorMark)
    }

    @MainActor
    func testMenu() {
        let items = MenuBuilder.jsonMenu().submenu!.items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(items.map(\.title), ["Format JSON", "Compact JSON", "Validate JSON", "Check JSON While Typing"])
        XCTAssertEqual(items.prefix(3).map(MenuBuilder.shortcutString), ["⌃⌘J", "⌃⇧⌘J", "⌥⌘J"])
    }
}
