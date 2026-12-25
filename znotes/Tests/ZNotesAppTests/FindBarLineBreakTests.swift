import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Line breaks in the find bar and the regex editor, over the real editor.
@MainActor
final class FindBarLineBreakTests: XCTestCase {
    private var doc: Document!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }
    private var window: NSWindow!
    private var bar: FindBar!
    private var root: URL!
    /// Changes of the "Escapes" checkbox, as the application would remember them.
    private var remembered: [Bool] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-breaks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        window?.close()
        try? FileManager.default.removeItem(at: root)
    }

    private func make(_ text: String) {
        doc = Document(text: text)
        doc.undoManager.groupsByEvent = false
        editor = doc.makeEditorIfNeeded(settings: AppSettings())
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        bar = FindBar(frame: NSRect(x: 0, y: 0, width: 800, height: 60))
        bar.editor = editor
        remembered = []
        bar.onSpecialsChange = { [weak self] in self?.remembered.append($0) }
    }

    private func assertText(_ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Array(tv.string.utf16), Array(expected.utf16), file: file, line: line)
    }

    /// The counter is updated in the next turn of the run loop.
    private func refreshed() {
        bar.refresh()
        let deadline = Date().addingTimeInterval(0.1)
        while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// In an async test a nested run loop does not take the blocks of the main queue: wait by suspending.
    private func counted() async {
        bar.refresh()
        try? await Task.sleep(for: .milliseconds(100))
        await bar.pendingSearch?.value
    }

    private func replaceAll(_ pattern: String, _ replacement: String) async {
        bar.findField.stringValue = pattern
        bar.replaceField.stringValue = replacement
        await bar.startReplaceAll()?.value
    }

    /// AC-14: replace in the selection, which ends with the second LF.
    func testReplaceAllInSelection() async {
        make("a\nb\nc\nd\n")
        tv.setSelectedRange(NSRange(location: 0, length: 4))
        bar.show(replace: true)
        XCTAssertEqual(bar.selectionBox.state, .on)
        bar.specialsBox.performClick(nil)
        XCTAssertEqual(remembered, [true])
        await replaceAll(#"\n"#, #"\r"#)
        assertText("a\rb\rc\nd\n")
        XCTAssertEqual(bar.scope, NSRange(location: 0, length: 4))
        doc.undoManager.undo()
        assertText("a\nb\nc\nd\n")
    }

    /// AC-15, AC-16: the halves stay apart, and a CR next to a LF is one CRLF.
    func testReplaceHalves() async {
        make("a\r\nb\nc")
        bar.show(replace: true)
        bar.specialsBox.performClick(nil)
        await replaceAll(#"\r"#, "")
        assertText("a\nb\nc")
        await replaceAll(#"\n"#, #"\r\n"#)
        assertText("a\r\nb\r\nc")
        XCTAssertEqual(editor.lineIndex.lineCount, 3, "two breaks, each a CRLF")
    }

    /// One by one: the next match is after the replaced one, even when the caret cannot stay between CR and LF.
    func testReplaceOneMovesOnInsideCRLF() async {
        make("a\r\nb\r\nc")
        bar.show(replace: true)
        bar.specialsBox.performClick(nil)
        bar.findField.stringValue = #"\r"#
        bar.replaceField.stringValue = #";\r"#
        await bar.find(forward: true)?.value
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 1, length: 1))
        await bar.replaceCurrent()?.value
        await bar.pendingSearch?.value
        assertText("a;\r\nb\r\nc")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 5, length: 1), "the CR of the second line")
    }

    /// FR-25: jumps and the counter.
    func testNavigationAndCounter() async {
        make("a\r\nb\nc")
        bar.show(replace: false)
        bar.specialsBox.performClick(nil)
        bar.findField.stringValue = #"\n"#
        await bar.find(forward: true)?.value
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 2, length: 1), "the LF of a CRLF")
        await bar.find(forward: true)?.value
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 4, length: 1))
        await bar.find(forward: false)?.value
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 2, length: 1))
        await counted()
        XCTAssertEqual(bar.statusText, "1 / 2")
    }

    /// AC-28: ⌘E takes the two characters as they are, whatever the options were, and any length.
    func testUseSelectionForFind() async {
        make("x = \"\\n\"\ny" + String(repeating: "z", count: 600))
        bar.show(replace: false)
        bar.regexBox.performClick(nil)
        bar.specialsBox.performClick(nil)
        tv.setSelectedRange(NSRange(location: 5, length: 2))
        bar.useSelectionForFind()
        XCTAssertEqual(bar.regexBox.state, .off)
        XCTAssertEqual(bar.specialsBox.state, .off)
        XCTAssertEqual(remembered, [true, false])
        await counted()
        XCTAssertEqual(bar.statusText, "1 / 1")
        let long = NSRange(location: 9, length: 601)
        tv.setSelectedRange(long)
        bar.useSelectionForFind()
        XCTAssertEqual(bar.findField.stringValue.utf16.count, 601)
    }

    /// FR-28: ⌘F turns "Escapes" off only for a selection with a backslash.
    func testShowTakesTheSelectionLiterally() {
        make("a\\tb cd")
        bar.show(replace: false)
        bar.specialsBox.performClick(nil)
        bar.close(nil)
        tv.setSelectedRange(NSRange(location: 5, length: 2))
        bar.show(replace: false)
        XCTAssertEqual(bar.specialsBox.state, .on, "no backslash: as it was")
        bar.close(nil)
        tv.setSelectedRange(NSRange(location: 0, length: 4))
        bar.show(replace: true)
        XCTAssertEqual(bar.specialsBox.state, .off)
        XCTAssertEqual(bar.findField.stringValue, "a\\tb")
    }

    /// AC-29 (FR-30): the counter itself says what to turn on, and its text fits in every language.
    func testHintToTurnOnEscapes() {
        make("one\ntwo")
        let saved = L10n.language
        defer { L10n.language = saved }
        let hint = L("вкл. «Спецсимволы»", "try “Escapes”", note: "match counter, no matches: names the checkbox of the search bar")
        bar.show(replace: false)
        for pattern in [#"\n"#, #"e\r"#, #"\t"#] {
            bar.findField.stringValue = pattern
            refreshed()
            XCTAssertEqual(bar.statusText, hint)
        }
        bar.specialsBox.performClick(nil)
        bar.findField.stringValue = #"\r"#
        refreshed()
        XCTAssertEqual(bar.statusText, L("нет совпадений", "no matches"))
        bar.specialsBox.performClick(nil)
        bar.findField.stringValue = "three"
        refreshed()
        XCTAssertEqual(bar.statusText, L("нет совпадений", "no matches"))
        for language in InterfaceLanguage.choices {
            L10n.language = language
            let narrow = FindBar(frame: NSRect(x: 0, y: 0, width: 420, height: 90))
            narrow.editor = editor
            narrow.show(replace: false)
            narrow.findField.stringValue = #"\n"#
            narrow.refresh()
            let deadline = Date().addingTimeInterval(0.1)
            while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            narrow.setFrameSize(NSSize(width: 420, height: narrow.height(forWidth: 420)))
            narrow.needsLayout = true
            narrow.layoutSubtreeIfNeeded()
            let label = narrow.subviews.compactMap { $0 as? NSTextField }.first { !$0.isEditable && $0.stringValue == narrow.statusText }
            XCTAssertGreaterThanOrEqual(label?.frame.width ?? 0, label?.fittingSize.width ?? .infinity, "\(language): \(narrow.statusText)")
        }
    }

    /// AC-32 (FR-31): the regex editor keeps the breaks of the selection, and the find bar replaces as its preview shows.
    func testRegexEditorAndMoveToFind() async {
        make("a\r\nb\nc")
        tv.setSelectedRange(NSRange(location: 0, length: tv.text.length))
        let wc = RegexWindowController(stateURL: root.appendingPathComponent("regex-editor.json"))
        defer { wc.window?.close() }
        wc.editorOverride = editor
        wc.findBarOverride = bar
        wc.apply(RegexEditorState())
        wc.takeSelection(nil)
        XCTAssertEqual(Array(wc.testView.string.utf16), Array("a\r\nb\nc".utf16))
        wc.patternField.stringValue = #"\n"#
        wc.replacementField.stringValue = #"\r"#
        await wc.evaluateNow().value
        XCTAssertEqual(Array(wc.previewView.string.utf16), Array("a\r\rb\rc".utf16))
        XCTAssertEqual(wc.cellText(row: 0, column: "text"), "«⏎»")
        wc.moveToFind(nil)
        await bar.startReplaceAll()?.value
        assertText("a\r\rb\rc")
        XCTAssertEqual(remembered, [], "moving the search over changes no remembered option")
        XCTAssertTrue(RegexWindowController.cheatSheet.contains("\\r"))
        wc.patternField.stringValue = #"a\r+"#
        wc.testView.string = "a\r\r"
        await wc.evaluateNow().value
        XCTAssertEqual(wc.cellText(row: 0, column: "text"), "«a⏎⏎»")
    }
}
