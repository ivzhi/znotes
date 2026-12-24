import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// List commands with the real window controller, editor, button bar and undo history.
final class ListCommandTests: XCTestCase {
    var support: URL!
    var app: AppController!
    var wc: MainWindowController!
    var tv: ZTextView { wc.activeDocument!.editor!.textView }
    var undo: UndoManager { wc.activeDocument!.undoManager }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-list-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        Console.backend = nil
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func open(_ text: String) {
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        let doc = app.makeUntitledDocument(text: text)
        EditorToolbarTests.keepAlive.append(contentsOf: [wc!, doc])
        wc.addDocument(doc)
        wc.showWindow(nil)
        undo.groupsByEvent = false
        wc.window?.makeFirstResponder(tv)
    }

    /// One user command: its own undo group, as one event makes it in the app.
    private func step(_ action: () -> Void) {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
    }

    private func select(_ location: Int, _ length: Int = 0) { tv.setSelectedRange(NSRange(location: location, length: length)) }
    private var selected: String { tv.text.substring(with: tv.selectedRange()) }

    // MARK: FR-21

    func testSelectionCoversTheSameLines() {
        open("x\nмолоко\n\nхлеб\ny")
        select(4, 8) // from inside "молоко" to inside "хлеб"
        step { wc.toggleChecklist(nil) }
        XCTAssertEqual(tv.string, "x\n- [ ] молоко\n\n- [ ] хлеб\ny")
        XCTAssertEqual(selected, "- [ ] молоко\n\n- [ ] хлеб")
        step { wc.toggleChecklist(nil) }
        XCTAssertEqual(tv.string, "x\nмолоко\n\nхлеб\ny")
        XCTAssertEqual(selected, "молоко\n\nхлеб")
    }

    func testASelectionWithItsLineBreakKeepsIt() {
        open("a\nb\nc")
        select(0, 4)
        step { wc.toggleBulletedList(nil) }
        XCTAssertEqual(selected, "- a\n- b\n")
    }

    func testTheCaretStaysAtItsPlaceInTheText() {
        open("one\ntwo")
        select(5)
        step { wc.toggleNumberedList(nil) }
        XCTAssertEqual(tv.string, "one\n1. two")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 8, length: 0))
        open("")
        step { wc.toggleBulletedList(nil) }
        XCTAssertEqual(tv.string, "- ")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 2, length: 0))
        open("    ")
        select(0)
        step { wc.toggleChecklist(nil) }
        XCTAssertEqual(tv.string, "    - [ ] ")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 10, length: 0), "after the marker, from any column")
    }

    func testBlockAndSeveralCaretsChangeEveryTouchedLine() {
        open("aa\nbb\ncc")
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 1, headColumn: 1))
        step { wc.toggleBulletedList(nil) }
        XCTAssertEqual(tv.string, "- aa\n- bb\ncc")
        XCTAssertEqual(tv.block, BlockSelection(anchorLine: 0, anchorColumn: 3, headLine: 1, headColumn: 3))

        open("aa\nbb\ncc")
        select(1)
        tv.addCaret(at: 7)
        step { wc.toggleNumberedList(nil) }
        XCTAssertEqual(tv.string, "1. aa\nbb\n1. cc")
        XCTAssertEqual(tv.allSelectionRanges.map(\.location), [4, 13])
    }

    // MARK: AC-14, undo

    func testOneUndoRestoresTextAndSelectionAndRedoBringsThemBack() {
        open("- a\nb\n1. c")
        select(1, 7)
        step { wc.toggleNumberedList(nil) }
        XCTAssertEqual(tv.string, "1. a\n2. b\n3. c")
        let after = tv.selectedRange()
        undo.undo()
        XCTAssertEqual(tv.string, "- a\nb\n1. c")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 1, length: 7))
        undo.redo()
        XCTAssertEqual(tv.string, "1. a\n2. b\n3. c")
        XCTAssertEqual(tv.selectedRange(), after)
        undo.undo()
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 1, length: 7), "and again after a redo")
        XCTAssertFalse(undo.canUndo)
    }

    /// ⌘Z and ⇧⌘Z bring back text and selection for every command that goes through `ZTextView.apply`.
    @MainActor
    private func checkHistory(_ name: String, text: String, selection: NSRange, _ action: () async -> Void) async {
        open(text)
        select(selection.location, selection.length)
        undo.beginUndoGrouping()
        await action()
        undo.endUndoGrouping()
        let changed = tv.string, after = tv.selectedRange()
        XCTAssertNotEqual(changed, text, name)
        undo.undo()
        XCTAssertEqual(tv.string, text, "\(name): undo, text")
        XCTAssertEqual(tv.selectedRange(), selection, "\(name): undo, selection")
        undo.redo()
        XCTAssertEqual(tv.string, changed, "\(name): redo, text")
        XCTAssertEqual(tv.selectedRange(), after, "\(name): redo, selection")
    }

    @MainActor
    func testUndoOfLineOperationsAndTransformsRestoresTheSelection() async {
        await checkHistory("delete line", text: "one\ntwo\nthree", selection: NSRange(location: 5, length: 0)) {
            tv.deleteLine(nil)
        }
        await checkHistory("move line", text: "one\ntwo\nthree", selection: NSRange(location: 4, length: 2)) {
            tv.moveLineDown(nil)
        }
        await checkHistory("Base64", text: "one two", selection: NSRange(location: 4, length: 3)) {
            await tv.transformSelection(.encodeBase64, runner: .shared(for: wc.activeDocument!)).value
        }
    }

    // MARK: AC-23 (button), NFR-5

    func testTheBulletButtonWorksInACodeFile() throws {
        let file = support.appendingPathComponent("a.py")
        try Data("- a\nb".utf8).write(to: file)
        open("")
        app.open([file], in: wc)
        XCTAssertNotNil(tv.options.language)
        select(4)
        step { wc.editorToolbar.perform("bulleted") }
        XCTAssertEqual(tv.string, "- a\n- b")
    }

    func testListButtonsAreOnTheBarOrInTheMenuAtMinimumWidth() {
        open("a")
        let bar = wc.editorToolbar
        XCTAssertEqual(bar.commandIDs.count, 15)
        XCTAssertEqual(Array(bar.commandIDs.suffix(5)), ["checklist", "bulleted", "numbered", "datecalc", "regex"])
        bar.frame = NSRect(x: 0, y: 0, width: 420, height: EditorToolbarView.height)
        bar.layout()
        let overflow = Set(bar.overflowMenu().items.compactMap { $0.representedObject as? String })
        let visible = bar.commandIDs.filter { !bar.button($0)!.isHidden }
        XCTAssertEqual(Set(visible).union(overflow), Set(bar.commandIDs))
        for id in ["checklist", "bulleted", "numbered"] {
            XCTAssertTrue(bar.state(of: id)!.enabled, id)
            XCTAssertTrue(bar.button(id)!.toolTip!.contains("⇧⌘"), id)
        }
    }

    func testButtonsActOnTheEditorWhenTheFocusIsElsewhere() {
        open("a")
        wc.showFindBar(nil)
        XCTAssertFalse(wc.window?.firstResponder === tv)
        step { wc.editorToolbar.perform("checklist") }
        XCTAssertEqual(tv.string, "- [ ] a")
    }

    // MARK: FR-34, shortcuts

    func testMenuHasTheFourCommandsButNotTheSystemMenu() throws {
        func list(_ menu: NSMenu) -> NSMenu? { menu.items.first { $0.title == L("Список", "List") }?.submenu }
        let items = try XCTUnwrap(list(MenuBuilder.editMenu())).items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(items.map(\.keyEquivalent), ["9", "8", "7", "\r"])
        XCTAssertEqual(items.map { MenuBuilder.shortcutString($0) }, ["⇧⌘9", "⇧⌘8", "⇧⌘7", "⌘↩"])
        XCTAssertNil(list(MenuBuilder.editMenu(lists: false)))
    }

    /// A real key event: the menu does not recognize a digit with ⇧ in one made by `NSEvent.keyEvent`.
    private func key(_ code: CGKeyCode, _ flags: CGEventFlags) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        event.flags = flags
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    func testListShortcutsDoNotChangeTheDocumentFromTheTerminal() throws {
        open("- [ ] a")
        // The window of a test process is never key, so items without a target would reach nobody: name the receiver.
        let edit = try XCTUnwrap(wc.menuBar.menus.first { $0.title == L("Правка", "Edit") })
        let list = try XCTUnwrap(edit.items.first { $0.title == L("Список", "List") }?.submenu)
        list.items.forEach { $0.target = wc }
        let panel = FakeConsolePanel()
        Console.backend = ConsoleBackend(makePanel: { _ in panel }, terminateAll: {}, busyDescriptions: { [] })
        wc.ensureConsolePanel()
        wc.window?.contentView?.addSubview(panel.terminal)
        wc.window?.makeFirstResponder(panel.terminal)
        for (code, flags) in [(25, CGEventFlags([.maskCommand, .maskShift])), (28, [.maskCommand, .maskShift]),
                              (26, [.maskCommand, .maskShift]), (36, [.maskCommand])] as [(CGKeyCode, CGEventFlags)] {
            _ = wc.window!.performKeyEquivalent(with: try key(code, flags))
        }
        XCTAssertEqual(tv.string, "- [ ] a")

        // The same events do change the document when the editor has the focus, so the check above means something.
        wc.window?.makeFirstResponder(tv)
        undo.beginUndoGrouping()
        XCTAssertTrue(wc.window!.performKeyEquivalent(with: try key(36, .maskCommand)))
        XCTAssertEqual(tv.string, "- [x] a")
        XCTAssertTrue(wc.window!.performKeyEquivalent(with: try key(25, [.maskCommand, .maskShift])))
        XCTAssertEqual(tv.string, "a", "⇧⌘9")
        XCTAssertTrue(wc.window!.performKeyEquivalent(with: try key(28, [.maskCommand, .maskShift])))
        XCTAssertEqual(tv.string, "- a", "⇧⌘8")
        XCTAssertTrue(wc.window!.performKeyEquivalent(with: try key(26, [.maskCommand, .maskShift])))
        XCTAssertEqual(tv.string, "1. a", "⇧⌘7")
        undo.endUndoGrouping()
    }

    // MARK: NFR-3

    private var bigText: String {
        String(repeating: String(repeating: "word ", count: 20) + "\n", count: 11_000) // over 1 million characters
    }

    func testOneLineOfABigDocumentChangesAtOnce() {
        open(bigText)
        XCTAssertGreaterThan(tv.text.length, ZTextView.listBackgroundThreshold)
        select(0)
        undo.beginUndoGrouping()
        XCTAssertNil(tv.performListCommand(.toggle(.numbered)), "no background task")
        undo.endUndoGrouping()
        XCTAssertTrue(tv.string.hasPrefix("1. word "))
    }

    @MainActor
    func testALargeSelectionRunsInTheBackground() async {
        open(bigText)
        select(0, tv.text.length)
        undo.beginUndoGrouping()
        let task = tv.performListCommand(.toggle(.bulleted))
        XCTAssertNotNil(task)
        XCTAssertTrue(tv.string.hasPrefix("word "), "nothing changed yet")
        await task?.value
        undo.endUndoGrouping()
        XCTAssertTrue(tv.string.hasPrefix("- word "))
        XCTAssertEqual(tv.text.length, (bigText as NSString).length + 2 * 11_000)
        undo.undo()
        XCTAssertEqual(tv.string, bigText)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: (bigText as NSString).length))
    }

    /// Scrolling to a huge selection lays out all of it, which freezes the window for a big file: the view stays.
    @MainActor
    func testAChangeOfAHugeSelectionDoesNotScrollToIt() async {
        open(bigText)
        let start = 101 * 500 // line 500, far below the viewport
        select(start, tv.text.length - start)
        XCTAssertGreaterThan(tv.selectedRange().length, ZTextView.listBackgroundThreshold)
        let clip = wc.activeDocument!.editor!.scrollView.contentView
        let before = clip.bounds.minY
        undo.beginUndoGrouping()
        await tv.performListCommand(.toggle(.bulleted))?.value
        undo.endUndoGrouping()
        XCTAssertEqual(clip.bounds.minY, before, accuracy: 100)
        undo.undo()
        XCTAssertEqual(tv.text.length, (bigText as NSString).length)
    }

    @MainActor
    func testACancelledBackgroundCommandLeavesTheText() async {
        open(bigText)
        select(0, tv.text.length)
        let task = tv.performListCommand(.toggle(.bulleted))
        TextCommandRunner.shared(for: wc.activeDocument!).cancel()
        await task?.value
        XCTAssertEqual(tv.string, bigText)
        XCTAssertFalse(undo.canUndo)
    }

    @MainActor
    func testAnEditDuringTheCalculationDiscardsTheResult() async {
        open(bigText)
        select(0, tv.text.length)
        let task = tv.performListCommand(.toggle(.bulleted))
        select(0)
        step { tv.insertText("x", replacementRange: tv.selectedRange()) }
        await task?.value
        XCTAssertEqual(tv.string, "x" + bigText)
    }
}
