import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Stand-in for a terminal view: marked as a terminal, copies only with a selection, pastes always.
final class FakeTerminalView: NSView, ConsoleFocusMarker, NSUserInterfaceValidations {
    var hasSelection = false
    var copied = 0
    override var acceptsFirstResponder: Bool { true }
    @objc func copy(_ sender: Any?) { copied += 1 }
    @objc func paste(_ sender: Any?) {}
    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return hasSelection
        case #selector(paste(_:)): return true
        default: return false
        }
    }
}

final class FakeConsolePanel: ConsolePanel {
    let terminal = FakeTerminalView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    var view: AnyObject { terminal }
    var onChange: (() -> Void)?
    var onLastTabClosed: (() -> Void)?
    var onCollapseRequested: (() -> Void)?
    var onSelectionChange: (() -> Void)?
    var onFilesRejected: (() -> Void)?
    var onOpenLink: ((TerminalLink?) -> Void)?
    var state: ConsoleState { ConsoleState(tabs: [], activeIndex: 0) }
    var tabInfos: [ConsoleTabInfo] { [] }
    var activeIndex: Int { 0 }
    func startIfNeeded() {}
    func newTab(cwd: String?) {}
    func closeActiveTab() {}
    func selectTab(_ index: Int) {}
    func pollCwd() {}
    func focus() {}
    func applySettings(_ context: ConsoleContext) {}
    func send(text: String) {}
    var activeText: String { "" }
    func activeTail(rows: Int) -> String { "" }
    func terminateAll() {}
}

/// The button bar next to the real window controller, editor, menu validation and settings file.
final class EditorToolbarTests: XCTestCase {
    /// Window controllers hold their app `unowned` and AppKit still notifies closed windows later: apps outlive the test.
    static var keepAlive: [Any] = {
        // Without a running app the animation of a new window never ends and keeps a background thread. After 64 windows
        // there are none left: files are not read and spelling is not checked.
        UserDefaults.standard.register(defaults: ["NSAutomaticWindowAnimationsEnabled": false])
        MainActor.assumeIsolated { releaseClosedWindows }
        return []
    }()
    var support: URL!
    var app: AppController!
    var wc: MainWindowController!
    var pasteboard: NSPasteboard!
    var bar: EditorToolbarView { wc.editorToolbar }
    var tv: ZTextView { wc.activeDocument!.editor!.textView }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-bar-\(UUID().uuidString)")
        removeAtExit(support)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        Self.keepAlive.append(app)
        wc = openWindow()
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        Console.backend = nil
        pasteboard?.releaseGlobally()
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    @discardableResult
    private func openWindow(text: String = "") -> MainWindowController {
        let w = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        let doc = app.makeUntitledDocument(text: text)
        Self.keepAlive.append(contentsOf: [w, doc])
        w.addDocument(doc)
        w.showWindow(nil)
        w.activeDocument!.undoManager.groupsByEvent = false
        pasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-bar-\(UUID().uuidString)"))
        w.activeDocument!.editor!.textView.pasteboard = pasteboard
        w.editorToolbar.pasteboard = pasteboard
        w.window?.makeFirstResponder(w.activeDocument!.editor!.textView)
        return w
    }

    /// One pass of the event loop: what the bar needs to apply a refresh requested by an event.
    /// A marker queued behind everything already scheduled on the main queue; blocks queued by it run in a second turn.
    private func pass() {
        for _ in 0..<2 {
            var done = false
            DispatchQueue.main.async { done = true }
            while !done { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
    }

    private func state(_ id: String, of b: EditorToolbarView? = nil) -> (enabled: Bool, on: Bool) {
        let bar = b ?? self.bar
        let s = bar.state(of: id)!
        // The button shows what the menu check says.
        let btn = bar.button(id)!
        XCTAssertEqual(btn.isEnabled, s.enabled, "button \(id) enabled")
        XCTAssertEqual(btn.state == .on, s.on, "button \(id) pressed")
        return s
    }

    private func type(_ s: String) {
        wc.activeDocument!.undoManager.beginUndoGrouping()
        tv.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0))
        wc.activeDocument!.undoManager.endUndoGrouping()
    }

    // MARK: FR-6, FR-7: command, tooltip, label

    func testEveryButtonHasMenuCommandTooltipAndLabel() throws {
        let menus = MenuBuilder.inWindowMenus(recentMenuDelegate: nil)
        func find(_ a: Selector, _ ms: [NSMenu]) -> NSMenuItem? {
            for m in ms { for i in m.items {
                if i.action == a { return i }
                if let s = i.submenu, let f = find(a, [s]) { return f }
            } }
            return nil
        }
        XCTAssertEqual(ToolbarCommand.all.count, 16)
        for c in ToolbarCommand.all {
            XCTAssertNotNil(find(c.action, menus), "\(c.id) has a menu command")
            let b = try XCTUnwrap(bar.button(c.id))
            XCTAssertFalse(b.toolTip?.isEmpty ?? true, "\(c.id) tooltip")
            XCTAssertTrue(b.toolTip!.hasPrefix(c.title), "\(c.id) tooltip names the command")
            XCTAssertEqual(b.accessibilityLabel(), c.title, "\(c.id) VoiceOver label")
            XCTAssertTrue(b.refusesFirstResponder, "\(c.id) does not take the focus")
        }
        XCTAssertTrue(bar.button("undo")!.toolTip!.contains("⌘Z"))
        XCTAssertTrue(bar.button("wrap")!.toolTip!.contains("⌥⌘W"))
        XCTAssertTrue(bar.button("regex")!.toolTip!.contains("⌃⌘R"))
    }

    func testToggleButtonsExposeTheirStateToVoiceOver() {
        bar.refreshNow()
        XCTAssertEqual(bar.button("wrap")!.accessibilityValueDescription(), L("нажата", "pressed"))
        app.toggleWrapLines(nil)
        bar.refreshNow()
        XCTAssertEqual(bar.button("wrap")!.accessibilityValueDescription(), L("отжата", "not pressed"))
    }

    // MARK: FR-3, AC-1: same state as the menu, in every window

    func testToggleStateFollowsMenuInTwoWindows() throws {
        let second = openWindow()
        pass()
        XCTAssertEqual(state("wrap").on, true)
        XCTAssertEqual(state("wrap", of: second.editorToolbar).on, true)
        XCTAssertEqual(state("invisibles").on, false)

        app.toggleWrapLines(nil) // as the menu does
        pass()
        XCTAssertEqual(state("wrap").on, false, "released in the first window")
        XCTAssertEqual(state("wrap", of: second.editorToolbar).on, false, "and in the second")

        second.editorToolbar.perform("wrap") // click in the second window
        pass()
        XCTAssertTrue(app.settings.wrapLines, "the click switched wrapping on")
        XCTAssertEqual(state("wrap").on, true)
        XCTAssertEqual(state("wrap", of: second.editorToolbar).on, true)
        let menuItem = NSMenuItem(title: "", action: #selector(AppController.toggleWrapLines(_:)), keyEquivalent: "")
        XCTAssertTrue(app.validateMenuItem(menuItem))
        XCTAssertEqual(menuItem.state, .on, "the menu check agrees")
        app.settingsStore.flush() // changes that follow each other quickly are written together
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.settingsFile)) as? [String: Any])
        XCTAssertEqual(root["wrapLines"] as? Bool, true)
    }

    // MARK: AC-2, FR-4

    func testUndoRedoCopyCutFollowEditAndSelection() {
        pass()
        XCTAssertFalse(state("undo").enabled)
        XCTAssertFalse(state("redo").enabled)
        XCTAssertFalse(state("copy").enabled)
        XCTAssertFalse(state("cut").enabled)
        type("a")
        pass()
        XCTAssertTrue(state("undo").enabled, "after typing")
        XCTAssertFalse(state("redo").enabled)
        tv.setSelectedRange(NSRange(location: 0, length: 1))
        pass()
        XCTAssertTrue(state("copy").enabled, "with a selection")
        XCTAssertTrue(state("cut").enabled)
        bar.perform("undo")
        pass()
        XCTAssertEqual(tv.string, "")
        XCTAssertTrue(state("redo").enabled, "after undo")
        XCTAssertFalse(state("undo").enabled)
        bar.perform("redo")
        XCTAssertEqual(tv.string, "a")
    }

    /// The bar is refreshed on every key; drawing all of it took up to a quarter of the time.
    func testOnlyButtonsWithANewStateAreDrawnAgain() {
        func drawnAgain(_ change: () -> Void) -> [String] {
            func requests() -> [Int] {
                pass()
                return bar.commandIDs.map { (bar.button($0) as! ToolbarButton).redrawRequests }
            }
            let before = requests()
            change()
            return zip(bar.commandIDs, zip(before, requests())).filter { $1.0 != $1.1 }.map(\.0)
        }
        type("a")
        XCTAssertEqual(drawnAgain { type("b") }, [], "typing changes no button")
        XCTAssertEqual(drawnAgain { tv.setSelectedRange(NSRange(location: 0, length: 1)) }, ["copy", "cut"])
        XCTAssertEqual(drawnAgain { app.toggleWrapLines(nil) }, ["wrap"])
        XCTAssertFalse(state("wrap").on)
        XCTAssertEqual(drawnAgain { wc.activeDocument!.undoManager.undo() }.contains("redo"), true)
        XCTAssertTrue(state("redo").enabled)
    }

    /// The status bar is updated on every key, too: its menus are made again only with another title.
    func testStatusBarKeepsItsMenusWhileTyping() {
        let buttons = [wc.statusBar.encodingButton, wc.statusBar.lineEndingButton, wc.statusBar.indentButton, wc.statusBar.languageButton]
        pass()
        let menus = buttons.map(\.menu)
        type("a")
        pass()
        for (b, m) in zip(buttons, menus) { XCTAssertTrue(b.menu === m, b.title) }
        let doc = wc.activeDocument!
        doc.chooseLineEnding(.crlf)
        doc.indentOverride = .tabs
        doc.editor!.refreshIndent()
        wc.scheduleStatusUpdate()
        pass()
        XCTAssertEqual(wc.statusBar.lineEndingButton.title, LineEnding.crlf.displayName)
        XCTAssertEqual(wc.statusBar.indentButton.title, IndentStyle.tabs.statusTitle)
        XCTAssertEqual(wc.statusBar.lineEndingButton.itemTitles.dropFirst(), (LineEnding.allCases.map(\.displayName) + [""] + LineEnding.allCases.map(MenuBuilder.convertLineEndingsTitle))[...])
    }

    func testPasteNeedsTextOnTheClipboard() {
        pasteboard.clearContents()
        wc.editorToolbar.refreshNow()
        XCTAssertFalse(state("paste").enabled, "empty clipboard")
        pasteboard.clearContents()
        pasteboard.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType("com.example.not-text"))
        wc.editorToolbar.refreshNow()
        XCTAssertFalse(state("paste").enabled, "clipboard without text")
        pasteboard.clearContents()
        pasteboard.setString("x", forType: .string)
        wc.editorToolbar.refreshNow()
        XCTAssertTrue(state("paste").enabled, "clipboard with text")
    }

    // MARK: AC-3, FR-5

    func testCopyThenPasteReplacesTheWordWithItselfAndKeepsFocus() {
        // A one-line block selection copies into the view's own (test) clipboard, never the system one.
        wc = openWindow(text: "hello world")
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 0, headLine: 0, headColumn: 5))
        pass()
        XCTAssertTrue(state("copy").enabled)
        bar.perform("copy")
        pass()
        XCTAssertEqual(pasteboard.string(forType: .string), "hello")
        XCTAssertTrue(state("paste").enabled)
        bar.perform("paste")
        XCTAssertEqual(tv.string, "hello world", "the word was replaced by itself")
        XCTAssertTrue(wc.window?.firstResponder === tv, "focus stayed in the editor")
    }

    func testButtonsDoNotAcceptFocus() {
        for id in bar.commandIDs { XCTAssertFalse(bar.button(id)!.acceptsFirstResponder, id) }
    }

    func testSearchFieldHasItsOwnUndoAndClipboard() throws {
        type("doc")
        pass()
        XCTAssertTrue(state("undo").enabled)
        wc.showFindBar(nil)
        pass()
        let field = try XCTUnwrap(wc.window?.firstResponder as? NSTextView)
        XCTAssertTrue(field.isFieldEditor, "focus is in the search field")
        XCTAssertTrue(field.undoManager !== wc.activeDocument!.undoManager, "the field has its own history")
        XCTAssertTrue(bar.target(for: Selector(("copy:"))) === field, "copy and paste go to the field")
        XCTAssertTrue(bar.target(for: Selector(("paste:"))) === field)

        // Typing text that matches nothing changes only the field: the bar must follow without the editor moving.
        field.insertText("zzz", replacementRange: NSRange(location: NSNotFound, length: 0))
        pass()
        XCTAssertTrue(field.undoManager!.canUndo, "the field recorded the typing")
        XCTAssertTrue(state("undo").enabled, "Undo is available for the field")
        // Selecting text in the field enables Copy.
        field.setSelectedRange(NSRange(location: 1, length: 0))
        pass()
        XCTAssertFalse(state("copy").enabled, "no selection in the field")
        field.setSelectedRange(NSRange(location: 0, length: 3))
        pass()
        XCTAssertTrue(state("copy").enabled, "text selected in the field")
        XCTAssertTrue(state("cut").enabled)
        field.setSelectedRange(NSRange(location: 3, length: 0))
        pass()
        XCTAssertFalse(state("copy").enabled)
    }

    func testClipboardChangedWhileInactiveIsPickedUpOnActivation() {
        pasteboard.clearContents()
        pass()
        XCTAssertFalse(state("paste").enabled, "empty clipboard")
        pasteboard.setString("x", forType: .string) // changed by another app
        pass()
        XCTAssertFalse(bar.button("paste")!.isEnabled, "nothing refreshed yet")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        pass()
        XCTAssertTrue(bar.button("paste")!.isEnabled, "the app became active")
        XCTAssertTrue(state("paste").enabled)

        pasteboard.clearContents()
        wc.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: wc.window))
        pass()
        XCTAssertFalse(bar.button("paste")!.isEnabled, "the window became key")
        XCTAssertFalse(state("paste").enabled)
    }

    func testWindowSaysThatDroppedPathsWereRefused() throws {
        let panel = FakeConsolePanel()
        Console.backend = ConsoleBackend(makePanel: { _ in panel }, terminateAll: {}, busyDescriptions: { [] })
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        defer { unsetenv("ZNOTES_TEST_ALERT_ANSWER") }
        wc.expandConsole()
        let before = Alerts.shown.count
        try XCTUnwrap(panel.onFilesRejected)()
        XCTAssertEqual(Array(Alerts.shown[before...]), ["terminalDropRejected"])
        pass()
    }

    func testTerminalFocusUndoIsUnavailableAndCopyGoesToTerminal() throws {
        let panel = FakeConsolePanel()
        Console.backend = ConsoleBackend(makePanel: { _ in panel }, terminateAll: {}, busyDescriptions: { [] })
        wc.ensureConsolePanel()
        wc.window?.contentView?.addSubview(panel.terminal)
        type("doc")
        pass()
        XCTAssertTrue(state("undo").enabled)

        wc.window?.makeFirstResponder(panel.terminal)
        pass()
        XCTAssertFalse(state("undo").enabled, "terminal focus: nothing to undo")
        XCTAssertFalse(state("redo").enabled)
        XCTAssertFalse(state("cut").enabled)
        bar.perform("undo")
        XCTAssertEqual(tv.string, "doc", "the document does not change")
        XCTAssertFalse(state("copy").enabled, "no selection in the terminal")

        panel.terminal.hasSelection = true
        panel.onSelectionChange?() // what ConsolePanelController calls from the terminal view
        pass()
        XCTAssertTrue(state("copy").enabled)
        bar.perform("copy")
        XCTAssertEqual(panel.terminal.copied, 1, "copy reached the terminal")
        XCTAssertTrue(state("paste").enabled || pasteboard.availableType(from: [.string]) == nil)
    }

    // MARK: Tabs, settings, focus

    func testSwitchingTabsRefreshesTheState() {
        type("abc")
        tv.setSelectedRange(NSRange(location: 0, length: 3))
        pass()
        XCTAssertTrue(state("copy").enabled)
        wc.newDocument(nil)
        wc.window?.makeFirstResponder(wc.activeDocument!.editor!.textView)
        pass()
        XCTAssertFalse(state("copy").enabled, "the new tab has no selection")
        XCTAssertFalse(state("undo").enabled)
        wc.activate(0)
        pass()
        XCTAssertTrue(state("undo").enabled, "the first tab has its own history")
    }

    // MARK: Font size bounds

    func testZoomButtonsStopAtTheLimits() {
        app.changeFontSize(by: 100)
        pass()
        XCTAssertEqual(app.effectiveSettings.fontSize, 72)
        XCTAssertFalse(state("zoomIn").enabled)
        XCTAssertTrue(state("zoomOut").enabled)
        let item = NSMenuItem(title: "", action: #selector(MainWindowController.zoomIn(_:)), keyEquivalent: "")
        XCTAssertFalse(wc.validateMenuItem(item), "the menu is gray too")
        app.changeFontSize(by: -100)
        pass()
        XCTAssertEqual(app.effectiveSettings.fontSize, 6)
        XCTAssertTrue(state("zoomIn").enabled)
        XCTAssertFalse(state("zoomOut").enabled)
        bar.perform("zoomIn")
        XCTAssertEqual(app.effectiveSettings.fontSize, 7)
    }

    // MARK: AC-5, FR-7

    private func layout(width: CGFloat) {
        bar.frame = NSRect(x: 0, y: 0, width: width, height: EditorToolbarView.height)
        bar.layoutSubtreeIfNeeded()
        bar.layout()
    }

    func testAtMinimumWidthEveryButtonIsOnTheBarOrInTheMenuWithoutOverlap() {
        for width in [420, 300, 200, 120, 60] as [CGFloat] {
            layout(width: width)
            let overflow = Set(bar.overflowMenu().items.compactMap { $0.representedObject as? String })
            let visible = bar.commandIDs.filter { !bar.button($0)!.isHidden }
            XCTAssertEqual(Set(visible).union(overflow), Set(bar.commandIDs), "width \(width): every command reachable")
            XCTAssertTrue(Set(visible).isDisjoint(with: overflow), "width \(width)")
            let frames = visible.map { bar.button($0)!.frame }
            for (i, f) in frames.enumerated() {
                XCTAssertLessThanOrEqual(f.maxX, width, "width \(width): inside the bar")
                for g in frames[(i + 1)...] { XCTAssertFalse(f.intersects(g), "width \(width): buttons overlap") }
            }
        }
        layout(width: 420)
        XCTAssertEqual(bar.hiddenCommandIDs, ["checklist", "bulleted", "numbered", "datecalc", "regex"], "at 420 the last two groups are in the menu")
        layout(width: 560)
        XCTAssertTrue(bar.overflowMenu().items.isEmpty, "at 560 all 16 buttons fit")
    }

    func testGroupsMoveIntoTheMenuWholeFromTheRight() {
        layout(width: 200)
        let hidden = Set(bar.hiddenCommandIDs)
        XCTAssertFalse(hidden.isEmpty)
        XCTAssertTrue(hidden.contains("zoomIn") && hidden.contains("zoomOut"), "the last group goes first")
        XCTAssertTrue(hidden.isDisjoint(with: ["wrap", "invisibles"]))
        for g in [["wrap", "invisibles"], ["undo", "redo"], ["copy", "cut", "paste"], ["zoomIn", "zoomOut"], ["checklist", "bulleted", "numbered"], ["datecalc", "regex"]] {
            XCTAssertTrue(Set(g).isSubset(of: hidden) || Set(g).isDisjoint(with: hidden), "group \(g) is not split")
        }
    }

    func testOverflowMenuItemsShareStateAndCommandWithButtons() throws {
        pass()
        layout(width: 60)
        let menu = bar.overflowMenu()
        let wrap = try XCTUnwrap(menu.items.first { ($0.representedObject as? String) == "wrap" })
        XCTAssertEqual(wrap.state, .on)
        let undo = try XCTUnwrap(menu.items.first { ($0.representedObject as? String) == "undo" })
        XCTAssertFalse(undo.isEnabled)
        let idx = menu.index(of: wrap)
        menu.performActionForItem(at: idx)
        XCTAssertFalse(app.settings.wrapLines, "the same command ran on the same receiver")
    }

    // MARK: Regular expression editor

    func testRegexButtonOpensTheSameWindowAsTheMenu() throws {
        pass()
        let button = try XCTUnwrap(bar.button("regex"))
        XCTAssertTrue(state("regex").enabled)
        XCTAssertNotNil(button.image, "the symbol exists")
        button.performClick(nil)
        let editor = try XCTUnwrap(RegexWindowController.current)
        defer { editor.window?.close() }
        XCTAssertTrue(editor.window!.isVisible)
        XCTAssertTrue(editor.source === wc, "it works with the window of the button")
        func openEditors() -> Int { NSApp.windows.filter { $0.isVisible && $0.windowController is RegexWindowController }.count }
        XCTAssertEqual(openEditors(), 1)

        button.performClick(nil)
        XCTAssertTrue(RegexWindowController.current === editor, "a second click brings the same window forward")
        wc.showRegexEditor(nil) // as the menu does
        XCTAssertTrue(RegexWindowController.current === editor, "the menu command opens it too")
        XCTAssertEqual(openEditors(), 1)
    }

    func testRegexButtonWorksFromTheOverflowMenu() throws {
        pass()
        layout(width: 420)
        let menu = bar.overflowMenu()
        let index = try XCTUnwrap(menu.items.firstIndex { ($0.representedObject as? String) == "regex" })
        XCTAssertTrue(menu.items[index].isEnabled)
        RegexWindowController.current?.window?.close()
        menu.performActionForItem(at: index)
        let editor = try XCTUnwrap(RegexWindowController.current)
        defer { editor.window?.close() }
        XCTAssertTrue(editor.window!.isVisible)
        XCTAssertTrue(editor.source === wc)
    }

    // MARK: FR-8, AC-6

    func testHidingTheBarIsSavedAndPutsTabsUnderTheMenu() throws {
        let second = openWindow()
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        let shown = wc.tabBar.convert(wc.tabBar.bounds, to: wc.rootView).minY
        XCTAssertEqual(shown, InWindowMenuBar.height + EditorToolbarView.height)
        app.toggleToolbar(nil)
        for w in [wc!, second] {
            w.rootView.layoutSubtreeIfNeeded()
            XCTAssertEqual(w.tabBar.convert(w.tabBar.bounds, to: w.rootView).minY, InWindowMenuBar.height, "tabs directly under the menu")
            XCTAssertTrue(w.editorToolbar.isHidden)
        }
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.settingsFile)) as? [String: Any])
        XCTAssertEqual(root["showToolbar"] as? Bool, false)
        // A restart reads the file: a new window comes up without the bar.
        let restarted = AppController()
        Self.keepAlive.append(restarted)
        restarted.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        XCTAssertFalse(restarted.settings.showToolbar)
        let w = restarted.makeWindow(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        w.rootView.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        w.rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(w.tabBar.convert(w.tabBar.bounds, to: w.rootView).minY, InWindowMenuBar.height)
        w.window?.close()
        app.toggleToolbar(nil)
        XCTAssertTrue(app.settings.showToolbar)
    }

    func testViewMenuHasTheCheckedBarItem() throws {
        let view = MenuBuilder.viewMenu()
        let item = try XCTUnwrap(view.items.first { $0.action == #selector(AppController.toggleToolbar(_:)) })
        XCTAssertTrue(app.validateMenuItem(item))
        XCTAssertEqual(item.state, .on)
    }

    // MARK: settings.json

    func testBarToggleKeepsForeignKeysAndLeavesBrokenFileAlone() throws {
        try Data(#"{"futureKey":{"a":1},"wrapLines":true}"#.utf8).write(to: AppPaths.settingsFile)
        app.toggleInvisibles(nil)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.settingsFile)) as? [String: Any])
        XCTAssertEqual(root["showInvisibles"] as? Bool, true)
        XCTAssertNotNil(root["futureKey"], "foreign key kept")
        XCTAssertNil(root["fontSize"], "only the changed key was added")

        let broken = Data(#"{"wrapLines": tru"#.utf8)
        try broken.write(to: AppPaths.settingsFile)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        defer { unsetenv("ZNOTES_TEST_ALERT_ANSWER") }
        let before = app.settings.wrapLines
        app.toggleWrapLines(nil)
        XCTAssertEqual(try Data(contentsOf: AppPaths.settingsFile), broken, "a broken file stays as it was")
        XCTAssertEqual(app.settings.wrapLines, before, "nothing is applied when the write fails")
        root = [:]
    }

    func testPasteMenuAlsoNeedsText() {
        pasteboard.clearContents()
        let item = NSMenuItem(title: "", action: #selector(NSText.paste(_:)), keyEquivalent: "")
        XCTAssertFalse(tv.validateMenuItem(item))
        pasteboard.setString("x", forType: .string)
        XCTAssertTrue(tv.validateMenuItem(item))
    }
}
