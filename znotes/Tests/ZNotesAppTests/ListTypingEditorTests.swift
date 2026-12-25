import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Gives the view the test's own mouse events: the application's queue converts their coordinates (see `LongLineTests`).
private final class ClickWindow: NSWindow {
    var events: [NSEvent] = []

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?, inMode mode: RunLoop.Mode,
                            dequeue: Bool) -> NSEvent? {
        guard let first = events.first else { return super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: dequeue) }
        guard mask.contains(NSEvent.EventTypeMask(type: first.type)) else { return nil }
        if dequeue { events.removeFirst() }
        return first
    }

    override func postEvent(_ event: NSEvent, atStart flag: Bool) { events.insert(event, at: flag ? 0 : events.count) }
}

/// Typing in lists and clicks on check boxes in the real editor: the keys, their order, undo, and the places where the
/// rules of lists do not act. The rules themselves are in `ListTypingTests`.
final class ListTypingEditorTests: XCTestCase {
    var doc: Document!
    var editor: EditorController!
    var tv: ZTextView { editor.textView }
    private var window: ClickWindow!

    override func tearDown() {
        window?.close()
        super.tearDown()
    }

    /// `|` is the caret; two of them are the ends of the selection.
    private func make(_ marked: String, ext: String? = nil, settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        let parts = marked.components(separatedBy: "|")
        doc = Document(text: parts.joined(), fileURL: ext.map { URL(fileURLWithPath: "/tmp/znotes-list-test.\($0)") })
        doc.undoManager.groupsByEvent = false
        editor = doc.makeEditorIfNeeded(settings: settings)
        window?.close()
        window = ClickWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: parts[0].utf16.count, length: parts.count > 2 ? parts[1].utf16.count : 0))
    }

    private var marked: String {
        let out = NSMutableString(string: tv.string), sel = tv.selectedRange()
        if sel.length > 0 { out.insert("|", at: NSMaxRange(sel)) }
        out.insert("|", at: sel.location)
        return out as String
    }

    private func grouped(_ body: () -> Void) {
        doc.undoManager.beginUndoGrouping()
        body()
        doc.undoManager.endUndoGrouping()
    }

    private func type(_ s: String) { grouped { tv.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) } }
    private func enter() { grouped { tv.doCommand(by: #selector(NSResponder.insertNewline(_:))) } }
    private func tab() { grouped { tv.doCommand(by: #selector(NSResponder.insertTab(_:))) } }
    private func backtab() { grouped { tv.doCommand(by: #selector(NSResponder.insertBacktab(_:))) } }
    private func backspace() { grouped { tv.doCommand(by: #selector(NSResponder.deleteBackward(_:))) } }

    // MARK: Keys

    /// AC-15, NFR-4: one undo step, and the caret is back where it was.
    func testEnterContinuesTheListAndOneUndoTakesItBack() {
        make("1. a|\n2. b\n3. c")
        enter()
        XCTAssertEqual(marked, "1. a\n2. |\n3. b\n4. c")
        type("x")
        XCTAssertEqual(marked, "1. a\n2. x|\n3. b\n4. c")
        doc.undoManager.undo()
        doc.undoManager.undo()
        XCTAssertEqual(marked, "1. a|\n2. b\n3. c")
        doc.undoManager.redo()
        XCTAssertEqual(marked, "1. a\n2. |\n3. b\n4. c")
    }

    /// AC-17.
    func testEnterInAnEmptyItemEndsTheList() {
        make("- a\n    - |")
        enter()
        XCTAssertEqual(marked, "- a\n- |")
        enter()
        XCTAssertEqual(marked, "- a\n|")
        enter()
        XCTAssertEqual(marked, "- a\n\n|", "an ordinary Enter now")
    }

    func testEnterReplacesTheSelectionInsideAnItem() {
        make("1. a|bc|d\n2. e")
        enter()
        XCTAssertEqual(marked, "1. a\n2. |d\n3. e")
    }

    /// AC-18.
    func testTabNestsAndBacktabRestores() {
        make("1. a\n2. |b\n3. c")
        tab()
        XCTAssertEqual(marked, "1. a\n    1. |b\n2. c")
        backtab()
        XCTAssertEqual(marked, "1. a\n2. |b\n3. c")
        doc.undoManager.undo()
        XCTAssertEqual(marked, "1. a\n    1. |b\n2. c")
        make("1. a\n2. |b")
        backtab()
        XCTAssertEqual(marked, "1. a\n2. |b", "nothing to take off")
    }

    /// FR-24.
    func testTabInTheTextAndOnTheFirstItem() {
        make("- a\n- b|")
        tab()
        XCTAssertEqual(tv.string, "- a\n- b ", "blanks up to the next level")
        make("|- a\n- b")
        tab()
        XCTAssertEqual(marked, "|- a\n- b")
        XCTAssertFalse(doc.isDirty)
    }

    /// AC-20.
    func testBackspaceRemovesTheMarker() {
        make("  - |a")
        backspace()
        XCTAssertEqual(marked, "  |a")
        backspace()
        XCTAssertEqual(marked, "|a", "then the indent, as anywhere")
    }

    /// FR-27: the same command as Enter, told apart by the modifiers.
    func testShiftEnterStartsALineWithoutAMarker() {
        make("10. a|\n11. b")
        tv.keyModifiers = { .shift }
        enter()
        XCTAssertEqual(marked, "10. a\n    |\n11. b")
        make("text|")
        tv.keyModifiers = { .shift }
        enter()
        XCTAssertEqual(marked, "text\n|")
    }

    /// A key from the event queue, as in the app: the system sends one command for both keys, ⇧ is only in the event.
    func testShiftIsReadFromTheKeyEvent() throws {
        for (flags, expected) in [(NSEvent.ModifierFlags.shift, "- a\n  |"), ([], "- a\n- |")] {
            make("- a|")
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                     context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                     isARepeat: false, keyCode: 36))
            NSApp.postEvent(key, atStart: true)
            let event = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date().addingTimeInterval(5), inMode: .default, dequeue: true))
            grouped { tv.keyDown(with: event) }
            XCTAssertEqual(marked, expected)
        }
    }

    func testCommandsOnLinesKeepTheNumbers() {
        make("1. a\n2. |b\n3. c")
        grouped { tv.deleteLine(nil) }
        XCTAssertEqual(marked, "1. a\n|2. c")
        doc.undoManager.undo()
        XCTAssertEqual(marked, "1. a\n2. |b\n3. c")
        grouped { tv.moveLineDown(nil) }
        XCTAssertEqual(marked, "1. a\n2. c\n3. |b")
        grouped { tv.moveLineUp(nil) }
        XCTAssertEqual(marked, "1. a\n2. |b\n3. c")
    }

    func testTabOnSeveralLinesShiftsAndCounts() {
        make("1. a\n|2. b\n3. c|\n4. d")
        tab()
        XCTAssertEqual(marked, "1. a\n|    1. b\n    2. c|\n2. d")
        backtab()
        XCTAssertEqual(marked, "1. a\n|2. b\n3. c|\n4. d")
        doc.undoManager.undo()
        doc.undoManager.undo()
        XCTAssertEqual(marked, "1. a\n|2. b\n3. c|\n4. d")
    }

    /// The nested item goes with the text of its item; one undo brings all of it back.
    func testNestedLinesFollowAWiderNumber() {
        let source = "8. a|\n9. b\n   1. x\n10. c"
        make(source)
        enter()
        XCTAssertEqual(marked, "8. a\n9. |\n10. b\n    1. x\n11. c")
        doc.undoManager.undo()
        XCTAssertEqual(marked, source)
    }

    // MARK: Where the rules do not act

    /// AC-23.
    func testInACodeFileEnterIsAnOrdinaryOne() {
        make("- a|", ext: "py")
        XCTAssertNotNil(tv.options.language)
        enter()
        XCTAssertEqual(marked, "- a\n|")
        make("1. a\n2. |b", ext: "py")
        tab()
        XCTAssertEqual(tv.string, "1. a\n2.  b")
        grouped { tv.moveLineUp(nil) }
        XCTAssertEqual(tv.string, "2.  b\n1. a")
    }

    /// FR-28: only Enter is off.
    func testTheSettingTurnsContinuingOff() throws {
        var settings = AppSettings()
        settings.continueLists = false
        make("  - a|", settings: settings)
        enter()
        XCTAssertEqual(marked, "  - a\n  |")
        make("- a\n- |", settings: settings)
        enter()
        XCTAssertEqual(marked, "- a\n- \n|")
        make("- a\n- |b", settings: settings)
        tab()
        XCTAssertEqual(marked, "- a\n    - |b")
        settings.continueLists = true
        editor.apply(settings: settings)
        XCTAssertTrue(tv.options.continueLists)

        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).continueLists)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: Data(#"{"continueLists": false}"#.utf8)).continueLists)
    }

    func testSeveralCaretsAndABlockTypeAsBefore() {
        make("- a|\n- b")
        tv.addCaret(at: 7)
        enter()
        XCTAssertEqual(tv.string, "- a\n\n- b\n")
        make("- |a\n- b")
        tv.addCaret(at: 6)
        tab()
        XCTAssertEqual(tv.string, "-     a\n-     b")
        make("- |a\n- b")
        tv.addCaret(at: 6)
        backspace()
        XCTAssertEqual(tv.string, "-a\n-b")
        make("- a\n- b")
        tv.setBlock(BlockSelection(lines: 0...1, column: 2))
        backspace()
        XCTAssertEqual(tv.string, "-a\n-b")
        make("- a\n- b|")
        tv.setBlock(BlockSelection(lines: 0...1, column: 3))
        enter()
        XCTAssertEqual(tv.string, "- a\n- b\n- ", "Enter leaves the block first and then acts at the caret")
    }

    func testPasteChangesNeitherTheTextNorTheNumbers() {
        make("1. a|\n2. b")
        let board = NSPasteboard(name: NSPasteboard.Name("znotes-list-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        tv.pasteboard = board
        board.clearContents()
        board.setString("\n7. x\n9. y", forType: .string)
        grouped { tv.paste(nil) }
        XCTAssertEqual(tv.string, "1. a\n7. x\n9. y\n2. b")
    }

    func testAnInputMethodGetsItsKeys() {
        make("- a|")
        let none = NSRange(location: NSNotFound, length: 0)
        grouped {
            tv.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
            tv.insertNewline(nil)
        }
        XCTAssertFalse(tv.string.contains("\n- "), "no new item while composing")
        make("- a\n- |b")
        grouped {
            tv.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
            tv.insertTab(nil)
        }
        XCTAssertTrue(tv.string.hasPrefix("- a\n- "), "the item is not shifted")
        make("- |a")
        grouped {
            tv.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
            tv.deleteBackward(nil)
        }
        XCTAssertTrue(tv.string.hasPrefix("- "), "the marker stays")
    }

    // MARK: Long lists: AC-24, AC-25

    private func long(_ count: Int) -> String {
        (1...count).map { "\($0). " + String(repeating: "t", count: 110) }.joined(separator: "\n")
    }

    private func numbers() -> [Int] {
        let list = ListEditing(text: tv.text, lines: tv.lineIndex)
        return (0..<tv.lineIndex.lineCount).compactMap { list.line($0).number }
    }

    func testEnterInAListAtTheLimitCountsAtOnce() {
        let source = long(10_000)
        make(source)
        XCTAssertGreaterThan(tv.text.length, 1_000_000)
        tv.setSelectedRange(NSRange(location: tv.lineIndex.contentEnd(ofLine: 4), length: 0))
        enter()
        type("x")
        XCTAssertEqual(tv.text.substring(with: tv.lineIndex.contentRange(ofLine: 5)), "6. x")
        XCTAssertEqual(numbers(), Array(1...10_001))
        doc.undoManager.undo()
        doc.undoManager.undo()
        XCTAssertTrue(tv.string == source)
    }

    func testEnterInALongerListCountsOnlyTheNewItem() {
        let source = long(10_001)
        make(source)
        let caret = NSRange(location: tv.lineIndex.contentEnd(ofLine: 4), length: 0)
        tv.setSelectedRange(caret)
        enter()
        type("x")
        XCTAssertEqual(tv.text.substring(with: tv.lineIndex.contentRange(ofLine: 5)), "6. x")
        XCTAssertEqual(numbers(), Array(1...6) + Array(6...10_001))
        doc.undoManager.undo()
        doc.undoManager.undo()
        XCTAssertTrue(tv.string == source)
        XCTAssertEqual(tv.selectedRange(), caret)
    }

    // MARK: Clicks: FR-32, AC-21

    private func mouse(_ type: NSEvent.EventType, _ point: NSPoint, clicks: Int = 1, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: tv.convert(point, to: nil), modifierFlags: flags,
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                           eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    /// The middle of a character.
    private func place(_ location: Int) -> NSPoint {
        let a = tv.caretRect(at: location)!, b = tv.caretRect(at: location + 1)!
        return NSPoint(x: (a.minX + b.minX) / 2, y: a.midY)
    }

    private func click(_ location: Int, clicks: Int = 1, _ flags: NSEvent.ModifierFlags = [], dragTo end: Int? = nil) {
        let from = place(location), to = end.map(place) ?? from
        if end != nil { window.events.append(mouse(.leftMouseDragged, to, flags)) }
        window.events.append(mouse(.leftMouseUp, to, clicks: clicks, flags))
        grouped { tv.mouseDown(with: mouse(.leftMouseDown, from, clicks: clicks, flags)) }
        // ⌘ adds a caret without waiting for the button.
        if flags != .command { XCTAssertEqual(window.events, [], "the view read all events") }
        window.events = []
    }

    func testAClickOnTheBoxChecksTheItem() {
        make("- [ ] a\nte|xt")
        XCTAssertFalse(doc.isDirty)
        for location in [2, 3, 4] {
            click(location)
            XCTAssertEqual(marked, "- [x] a\nte|xt", "\(location)")
            XCTAssertTrue(doc.isDirty)
            doc.undoManager.undo()
            XCTAssertEqual(marked, "- [ ] a\nte|xt", "\(location)")
        }
        click(3)
        click(3)
        XCTAssertEqual(marked, "- [ ] a\nte|xt")
        make("- [X] a\n|te|xt")
        click(3)
        XCTAssertEqual(marked, "- [ ] a\n|te|xt", "the selection stays")
    }

    /// The second click of a double click is a click on the box, too.
    func testTwoFastClicksBringTheMarkBack() {
        make("- [ ] a\n|text")
        click(3)
        click(3, clicks: 2)
        XCTAssertEqual(marked, "- [ ] a\n|text")
        click(3, clicks: 3)
        XCTAssertEqual(marked, "- [x] a\n|text")
    }

    func testAClickKeepsTheOtherCarets() {
        make("- [ ] a\n|text")
        tv.addCaret(at: 10)
        click(3)
        XCTAssertEqual(tv.string, "- [x] a\ntext")
        XCTAssertEqual(tv.allSelectionRanges.map(\.location), [8, 10])
        let block = BlockSelection(lines: 0...1, column: 1)
        tv.setBlock(block)
        click(3)
        XCTAssertEqual(tv.string, "- [ ] a\ntext")
        XCTAssertEqual(tv.block, block)
    }

    func testAClickDoesNotScroll() {
        make("- [ ] a\n" + String(repeating: "line\n", count: 300) + "|")
        tv.scroll(.zero)
        tv.layoutViewport()
        let top = editor.scrollView.contentView.bounds.minY
        click(3)
        XCTAssertTrue(tv.string.hasPrefix("- [x] a"))
        XCTAssertEqual(editor.scrollView.contentView.bounds.minY, top)
        XCTAssertEqual(tv.selectedRange().location, tv.text.length)
    }

    func testOtherClicksWorkAsBefore() {
        make("- [ ] abc\ntext|")
        click(6)
        XCTAssertEqual(tv.string, "- [ ] abc\ntext", "beside the box")
        XCTAssertLessThan(tv.selectedRange().location, 8)
        make("- [ ] abc\ntext|")
        click(3, .command)
        XCTAssertEqual(tv.string, "- [ ] abc\ntext")
        XCTAssertEqual(tv.extraRanges.count, 1, "⌘ adds a caret")
        make("- [ ] abc\ntext|")
        click(3, .option)
        XCTAssertEqual(tv.string, "- [ ] abc\ntext")
        XCTAssertLessThan(tv.selectedRange().location, 5, "⌥ puts the caret there")
        make("- [ ] abc\ntext|")
        click(3, dragTo: 8)
        XCTAssertEqual(tv.string, "- [ ] abc\ntext", "a drag selects")
        XCTAssertGreaterThan(tv.selectedRange().length, 2)
        make("- [ ] abc\ntext|", ext: "py")
        click(3)
        XCTAssertEqual(tv.string, "- [ ] abc\ntext", "a tab with code")
        XCTAssertLessThan(tv.selectedRange().location, 5)
    }

    // MARK: Shortcuts

    /// Plugins name the key "return": ⌘↩ belongs to the menu, and a plugin that asks for it gets a conflict.
    func testReturnIsAReservedShortcut() throws {
        _ = NSApplication.shared
        XCTAssertEqual(PluginHost.keyName("\r"), "return")
        let app = AppController()
        EditorToolbarTests.keepAlive.append(app)
        XCTAssertTrue(PluginHost(app: app).reservedShortcuts().contains(try XCTUnwrap(Shortcut(parsing: "cmd+return"))))
    }
}
