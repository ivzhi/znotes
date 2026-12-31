import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The folder tree in a real window with real folders.
final class FolderTreeTests: XCTestCase {
    private var support: URL!
    /// The folder with the test files, by the path the app uses for its files (`/var`, not `/private/var`).
    private var root: String!
    private var app: AppController!
    private var wc: MainWindowController!
    private var tree: FolderTree { wc.folderTree! }
    private var outline: NSOutlineView { tree.outline }
    private var activity: NSObjectProtocol?

    override func setUpWithError() throws {
        _ = NSApplication.shared
        // macOS delays the timers of an app that nobody sees, as with a locked screen. The tests time what the user sees.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "FolderTreeTests")
        support = treeTestFolder("znotes-tree")
        let files = support.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        root = files.standardizedFileURL.path
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        wc = window()
    }

    override func tearDown() {
        for doc in app.allDocuments { doc.isDirty = false }
        for w in app.windowControllers {
            w.window?.makeFirstResponder(nil)
            w.window?.close()
        }
        app.flushSettings(reportingErrors: false) // a write put off would make the folder again after its removal
        PluginHost.shared = nil
        Document.onPluginTextChange = nil
        Document.diskLoader = nil
        Document.onPathChange = nil
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        chmod(root + "/locked", 0o700)
        activity.map(ProcessInfo.processInfo.endActivity)
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    // MARK: Helpers

    private func window(tree: TreeState = TreeState()) -> MainWindowController {
        let w = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 900, height: 500), tree: tree)
        EditorToolbarTests.keepAlive.append(contentsOf: [app!, w])
        w.addDocument(app.makeUntitledDocument())
        w.showWindow(nil)
        w.rootView.layoutSubtreeIfNeeded()
        return w
    }

    @discardableResult
    private func file(_ name: String, _ text: String = "text") throws -> String {
        try Data(text.utf8).write(to: URL(fileURLWithPath: root + "/" + name))
        return root + "/" + name
    }

    @discardableResult
    private func folder(_ name: String) throws -> String {
        try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
        return root + "/" + name
    }

    private func open(_ paths: String..., in w: MainWindowController? = nil) { app.open(paths.map { URL(fileURLWithPath: $0) }, in: w ?? wc) }

    private func waitUntil(_ what: String, _ timeout: TimeInterval = 10, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { pause(0.01) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Rows inside `root` as text: `*` open, `!` with unsaved changes.
    private func rows(_ parent: String? = nil) -> [String] {
        let parent = parent ?? root!
        return (0..<outline.numberOfRows).compactMap { i in
            switch tree.node(at: i)?.row {
            case .entry(let path, let file, let state)? where FilePath.parent(path) == parent:
                file.name + (state == .closed ? "" : state == .open ? "*" : "!")
            case .pager(parent, let section, let page, let pages)?: "\(section) \(page + 1)/\(pages)"
            case .message(parent, let message)?: TreeMessageView.text(message)
            default: nil
            }
        }
    }

    private func row(_ path: String) -> Int? { tree.testRow(path) }
    private func select(_ paths: String...) {
        outline.selectRowIndexes(IndexSet(paths.compactMap(row)), byExtendingSelection: false)
        wc.window?.makeFirstResponder(outline)
    }
    private var selected: [String] { outline.selectedRowIndexes.compactMap { tree.node(at: $0)?.key } }
    private var alerts: [String] { Array(Alerts.shown) }

    /// Opens the tree at `root`.
    private func showRoot(line: UInt = #line) {
        if !wc.treeSplit.isPanelShown { wc.toggleTree(nil) }
        revealAndWait(root, in: tree, line: line)
    }

    // MARK: Panel

    /// NFR-1, NFR-3: no contents and no reading before the tree is opened, none after it is closed.
    func testNothingIsReadWhileTheTreeIsClosed() throws {
        let restored = window(tree: TreeState(collapsed: true, expanded: ["/Users"]))
        restored.startRestoredTree()
        pause(0.2)
        XCTAssertNil(wc.folderTree)
        XCTAssertNil(restored.folderTree)
        XCTAssertTrue(restored.treeSplit.panel.subviews.isEmpty)
        XCTAssertEqual(restored.sessionState().tree?.expanded, ["/Users"], "still in the session")
        try file("a.txt")
        showRoot()
        XCTAssertFalse(tree.monitor.watchedPaths.isEmpty)
        wc.toggleTree(nil)
        XCTAssertTrue(tree.monitor.watchedPaths.isEmpty)
        let reads = tree.monitor.readPaths.count
        try file("b.txt")
        tree.refresh()
        pause(1.5)
        XCTAssertEqual(tree.monitor.readPaths.count, reads)
        wc.toggleTree(nil)
        waitUntil("read again") { rows() == ["a.txt", "b.txt"] }
    }

    /// Only what is expanded is read.
    func testOnlyExpandedFoldersAreRead() throws {
        try folder("a/inner")
        try folder("b")
        showRoot()
        let way = sequence(first: root!) { $0 == "/" ? nil : FilePath.parent($0) }
        XCTAssertEqual(Set(tree.monitor.readPaths), Set(way))
        outline.expandItem(outline.item(atRow: row(root + "/a")!))
        waitUntil("the folder") { rows(root + "/a") == ["inner"] }
        XCTAssertEqual(Set(tree.monitor.readPaths), Set(way).union([root + "/a"]))
    }

    /// FR-13: the first time without a file it is the home folder.
    func testFirstTimeWithoutAFileShowsHome() {
        wc.toggleTree(nil)
        let home = ConsoleState.homeDirectory
        waitUntil("home") { selected == [FilePath.real(home) ?? home] || selected == [home] }
        XCTAssertTrue(tree.model.isExpanded(home))
        XCTAssertTrue(wc.window?.firstResponder === outline)
    }

    /// AC-5, AC-7, FR-11, FR-12: also through hidden folders with hidden files off.
    func testTreeGoesToTheFileOnlyWhenAsked() throws {
        try folder(".hidden/deep")
        let a = try file(".hidden/deep/a.txt"), b = try file("b.txt")
        try file(".hidden/deep/.secret")
        open(a)
        wc.toggleTree(nil)
        waitUntil("a") { selected == [a] }
        XCTAssertEqual(rows(root + "/.hidden/deep"), ["a.txt*"])
        XCTAssertTrue(outline.rows(in: outline.visibleRect).contains(row(a)!))
        open(b)
        pause(0.1)
        XCTAssertEqual(selected, [a], "another tab does not move the tree")
        tree.view.showCurrent.performClick(nil)
        waitUntil("b") { selected == [b] }
        // Closing and opening again goes to the file of the tab.
        wc.toggleTree(nil)
        wc.activate(0)
        wc.toggleTree(nil)
        waitUntil("a again") { selected == [a] }
        XCTAssertTrue(tree.view.showCurrent.isEnabled)
        wc.newDocument(nil)
        XCTAssertFalse(tree.view.showCurrent.isEnabled)
    }

    private func type(_ text: String = "x", in w: MainWindowController? = nil) {
        (w ?? wc).activeDocument!.editor!.textView.insertText(text, replacementRange: NSRange(location: 0, length: 0))
    }

    func testEditingGoesToTheFile() throws {
        try folder(".hidden/deep")
        let a = try file(".hidden/deep/a.txt"), b = try file("b.txt")
        open(b, a)
        showRoot()
        XCTAssertEqual(selected, [root])
        let doc = wc.activeDocument!, text = doc.editor!.textView
        wc.window?.makeFirstResponder(text)
        // All keys before the folders on the way are read: no key is lost.
        for c in ["1", "2", "3"] { text.insertText(c, replacementRange: text.selectedRange()) }
        waitForTree(tree, "the edited file") { selected == [a] }
        XCTAssertTrue(text.string.hasPrefix("123"), text.string)
        XCTAssertTrue(wc.window!.firstResponder === text)
        XCTAssertTrue(outline.rows(in: outline.visibleRect).contains(row(a)!))
        // Selected already: nothing is read and nothing moves.
        let reads = tree.monitor.readPaths.count
        type()
        XCTAssertEqual(tree.monitor.readPaths.count, reads)
        XCTAssertFalse(tree.model.isRevealing)
        // Something else chosen in the tree: the next edit goes back, also undo and redo.
        select(b)
        wc.window?.makeFirstResponder(text)
        doc.undoManager.undo()
        waitForTree(tree, "after undo") { selected == [a] }
        select(b)
        doc.undoManager.redo()
        waitForTree(tree, "after redo") { selected == [a] }
    }

    /// As on a switch of a git branch: the file goes and comes back.
    func testEditingGoesToAFileThatCameBack() throws {
        // The file comes back under a tab with changes: the question about it is answered without a window.
        setenv("ZNOTES_TEST_ALERT_ANSWER", "changedOnDisk=first", 1)
        try folder("d")
        let a = try file("d/a.txt")
        open(a)
        showRoot()
        try FileManager.default.removeItem(atPath: a)
        type()
        waitForTree(tree, "as far as there is") { selected == [root + "/d"] && !tree.model.isRevealing }
        try file("d/a.txt")
        waitUntil("it is back") { row(a) != nil }
        type()
        waitForTree(tree, "the file") { selected == [a] }
    }

    func testEditingWaitsForANameBeingTyped() throws {
        let a = try file("a.txt"), b = try file("b.txt")
        open(a)
        showRoot()
        select(b)
        press(36)
        let rename = try XCTUnwrap(tree.rename)
        rename.field.stringValue = "typed.txt"
        type()
        pause(0.1)
        XCTAssertTrue(tree.rename === rename)
        XCTAssertEqual(rename.field.stringValue, "typed.txt")
        XCTAssertEqual(selected, [b])
        XCTAssertTrue(FileManager.default.fileExists(atPath: b), "not renamed by the edit")
        rename.close()
        type()
        waitForTree(tree, "the next edit") { selected == [a] }
    }

    func testOnlyEditingMovesTheTree() throws {
        let a = try file("a.txt"), b = try file("b.txt")
        open(a, b)
        showRoot()
        select(b)
        let doc = wc.activeDocument!
        XCTAssertEqual(doc.fileURL?.path, b)
        // Another tab, the caret, a selection, saving, the file changed by another program.
        wc.activate(wc.documents.firstIndex { $0.fileURL?.path == a }!)
        let text = wc.activeDocument!.editor!.textView
        text.setSelectedRange(NSRange(location: 2, length: 0))
        text.setSelectedRange(NSRange(location: 0, length: 3))
        wc.saveDocument(nil)
        try file("a.txt", "from another program")
        app.reload(wc.activeDocument!, in: wc, encoding: nil, confirm: false)
        XCTAssertEqual(text.string, "from another program")
        pause(0.1)
        XCTAssertEqual(selected, [b])
        // An edit of a tab that is not the active one.
        doc.editor!.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(selected, [b])
        type()
        waitForTree(tree, "the edit") { selected == [a] }
    }

    func testEditingWithoutAFileOrATreeMovesNothing() throws {
        let a = try file("a.txt"), b = try file("b.txt")
        open(a)
        type()
        XCTAssertNil(wc.folderTree, "a closed tree is not made")
        showRoot()
        select(b)
        let second = window()
        open(b, in: second)
        second.toggleTree(nil)
        waitForTree(second.folderTree!, "the file of the second window") { second.folderTree!.testRow(b) != nil && !second.folderTree!.model.isRevealing }
        type()
        waitForTree(tree, "the edit") { selected == [a] }
        XCTAssertEqual(second.folderTree!.outline.selectedRowIndexes, [second.folderTree!.testRow(b)!])
        select(b)
        wc.newDocument(nil)
        type()
        pause(0.1)
        XCTAssertEqual(selected, [b])
        // Closed again: nothing is read.
        wc.activate(wc.documents.firstIndex { $0.fileURL?.path == a }!)
        wc.toggleTree(nil)
        let reads = tree.monitor.readPaths.count
        type()
        XCTAssertEqual(tree.monitor.readPaths.count, reads)
    }

    /// AC-6.
    func testTabWithoutAFileLeavesTheTreeAsItWas() throws {
        try folder("a")
        try file("a/x.txt")
        showRoot()
        outline.expandItem(outline.item(atRow: row(root + "/a")!))
        waitUntil("the folder") { rows(root + "/a") == ["x.txt"] }
        select(root + "/a/x.txt")
        let before = (tree.model.expanded, selected, outline.numberOfRows)
        wc.toggleTree(nil)
        wc.toggleTree(nil)
        pause(0.2)
        XCTAssertEqual(tree.model.expanded, before.0)
        XCTAssertEqual(selected, before.1)
        XCTAssertEqual(outline.numberOfRows, before.2)
    }

    /// AC-9: what other programs do is seen within 2 s; the selection and the scroll position stay.
    func testChangesFromOutside() throws {
        for i in 10..<70 { try file("f\(i)") }
        showRoot()
        select(root + "/f40")
        let clip = tree.view.scrollView.contentView
        outline.scrollRowToVisible(row(root + "/f60")!)
        tree.view.scrollView.reflectScrolledClipView(clip)
        let first = tree.node(at: outline.row(at: NSPoint(x: 1, y: clip.bounds.minY + 1)))!.key
        let at = Date()
        try file("a-new-file")
        waitUntil("the file", 2) { row(root + "/a-new-file") != nil }
        XCTAssertLessThan(Date().timeIntervalSince(at), 2)
        XCTAssertEqual(selected, [root + "/f40"])
        XCTAssertEqual(tree.node(at: outline.row(at: NSPoint(x: 1, y: clip.bounds.minY + 1)))!.key, first)
        try FileManager.default.removeItem(atPath: root + "/f40")
        waitUntil("it is gone", 3) { row(root + "/f40") == nil }
        XCTAssertEqual(selected, [])
    }

    /// FR-15, FR-17: links, cycles, folders without access.
    func testLinksAndFailures() throws {
        try folder("a")
        try file("a/x")
        XCTAssertEqual(symlink(root, root + "/a/up"), 0)
        try folder("locked")
        chmod(root + "/locked", 0)
        showRoot()
        for (folder, inside) in [("/a", ["up", "x"]), ("/a/up", ["a", "locked"]), ("/a/up/a", ["up", "x"]), ("/locked", ["No access"])] {
            outline.expandItem(outline.item(atRow: row(root + folder)!))
            waitUntil(folder) { rows(root + folder) == inside || rows(root + folder) == ["Нет доступа"] }
        }
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row(root + "/a/up")!, makeIfNecessary: true) as? TreeEntryView)
        XCTAssertTrue(cell.toolTip!.contains(root), "where the link leads")
        XCTAssertTrue(cell.accessibilityLabel()!.contains(L("ссылка", "link")))
        // The file is open through one of its paths: all of them are marked.
        open(root + "/a/x")
        waitUntil("both") { rows(root + "/a").contains("x*") && rows(root + "/a/up/a").contains("x*") }
    }

    // MARK: Keyboard

    func testMarkerFollowsUndo() throws {
        let a = try file("a.txt")
        open(a)
        let doc = wc.activeDocument!
        doc.undoManager.groupsByEvent = false
        showRoot()
        waitUntil("open") { rows() == ["a.txt*"] }
        doc.undoManager.beginUndoGrouping()
        doc.editor!.textView.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
        doc.undoManager.endUndoGrouping()
        waitUntil("unsaved") { rows() == ["a.txt!"] }
        doc.undoManager.undo()
        waitUntil("undone") { rows() == ["a.txt*"] }
        doc.undoManager.redo()
        waitUntil("redone") { rows() == ["a.txt!"] }
    }

    /// AC-10, FR-18.
    func testKeysInTheTreeDoNotTouchTheText() throws {
        let a = try file("a.txt")
        open(a)
        let text = wc.activeDocument!.editor!.textView
        text.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
        let before = text.string
        showRoot()
        select(a)
        XCTAssertFalse(wc.window!.undoManager === wc.activeDocument!.undoManager)
        XCTAssertFalse(wc.window!.undoManager!.canUndo)
        // Copy and Cut are about the selected file.
        for id in ["undo", "redo", "copy", "cut", "paste"] { XCTAssertEqual(wc.editorToolbar.state(of: id)?.enabled, id == "copy" || id == "cut", id) }
        NSPasteboard(name: .general).clearContents()
        for (key, code) in [("z", 6), ("x", 7), ("v", 9), ("c", 8)] as [(String, UInt16)] {
            let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: wc.window!.windowNumber,
                                     context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
            _ = wc.window!.performKeyEquivalent(with: e)
        }
        for action in ["cut:", "paste:", "undo:", "deleteBackward:"] { _ = outline.tryToPerform(Selector((action)), with: nil) }
        XCTAssertEqual(text.string, before)
        XCTAssertTrue(wc.activeDocument!.isDirty)
        // Esc: back to the text, and there ⌘Z works again.
        press(53)
        XCTAssertTrue(wc.window!.firstResponder === text)
        XCTAssertTrue(wc.window!.undoManager!.canUndo)
        XCTAssertTrue(wc.treeSplit.isPanelShown)
        // Closing the tree gives the focus back too.
        select(a)
        wc.toggleTree(nil)
        XCTAssertTrue(wc.window!.firstResponder === text)
    }

    private func press(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) {
        outline.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: wc.window!.windowNumber,
                                               context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }

    func testKeyboard() throws {
        try folder("a")
        let x = try file("a/x"), b = try file("b")
        showRoot()
        let right = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!)), down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        select(root + "/a")
        press(124, right, [.function, .numericPad])
        waitUntil("expanded") { rows(root + "/a") == ["x"] }
        press(125, down, [.function, .numericPad])
        XCTAssertEqual(selected, [x])
        press(36, "\r")
        XCTAssertEqual(app.allDocuments.compactMap(\.fileURL).count, 0, "↩ does not open")
        press(125, down, [.function, .numericPad, .command])
        XCTAssertEqual(wc.activeDocument?.fileURL?.path, x)
        select(b)
        outline.selectAll(nil)
        XCTAssertTrue(selected.contains(b) && selected.contains(root + "/a"))
    }

    // MARK: Pages

    /// AC-18, AC-19, FR-30–FR-33.
    func testPagesOfABigFolder() throws {
        for i in 100..<350 { try file("f\(i)") }
        for i in 100..<250 { try folder("d\(i)") }
        let last = root + "/f349"
        open(last)
        wc.toggleTree(nil)
        waitUntil("the file") { selected == [last] }
        XCTAssertEqual(rows().filter { $0.hasPrefix("f") && $0.contains("/") || $0.contains("folders ") }, ["folders 1/2", "files 1/3"])
        XCTAssertEqual(rows()[101], "f349*")
        XCTAssertEqual(rows().count, 202)
        select(root + "/f100", root + "/f101")
        // By the buttons of the row.
        let pager = (0..<outline.numberOfRows).first { if case .pager(root, .files, _, _)? = tree.node(at: $0)?.row { true } else { false } }!
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: pager, makeIfNecessary: true) as? TreePagerView)
        XCTAssertFalse(cell.previous.isEnabled)
        cell.next.performClick(nil)
        XCTAssertEqual(rows().last, "files 2/3")
        XCTAssertEqual(rows()[101], "f199")
        XCTAssertEqual(selected, [], "the selection goes")
        outline.selectAll(nil)
        XCTAssertFalse(selected.contains(root + "/f100"), "other pages are not selected")
        XCTAssertTrue(selected.allSatisfy { !$0.contains("\0") })
        // By the arrows, when the row is selected.
        let now = (0..<outline.numberOfRows).first { if case .pager(root, .folders, _, _)? = tree.node(at: $0)?.row { true } else { false } }!
        outline.selectRowIndexes([now], byExtendingSelection: false)
        press(124)
        XCTAssertEqual(rows()[50], "folders 2/2")
        XCTAssertEqual(rows().last, "files 2/3", "folders are turned apart from files")
        press(123)
        XCTAssertEqual(rows()[100], "folders 1/2")
        // A file of another page.
        open(root + "/f300")
        tree.view.showCurrent.performClick(nil)
        waitUntil("f300") { selected == [root + "/f300"] }
        // Settings: at once, only valid numbers.
        app.setSetting("treePageSize", .number(10))
        app.settingsStore.flush() // what waits would go over the new file
        XCTAssertEqual(tree.model.pageSize, 10)
        XCTAssertEqual(rows().count, 22)
        try Data(#"{"treePageSize": 500, "showHiddenFiles": true}"#.utf8).write(to: AppPaths.settingsFile)
        try file(".dot")
        app.reloadSettings()
        XCTAssertEqual(tree.model.pageSize, 100)
        XCTAssertTrue(tree.model.showsHidden)
        waitUntil("a hidden file") { rows().contains(".dot") }
    }

    /// The tree learns in the background that a file is open, and then the file goes to the first page. The tree goes after it,
    /// but not after the user has chosen something else.
    func testCurrentFileIsFollowedToTheOpenOnes() throws {
        for i in 100..<350 { try file("f\(i)") }
        showRoot()
        func isKnownAsOpen(_ path: String) -> Bool { app.openFiles.files.keys.contains { FilePath.name($0) == FilePath.name(path) } }
        let clip = tree.view.scrollView.contentView

        let f300 = root + "/f300"
        open(f300)
        wc.showCurrentFile()
        XCTAssertFalse(isKnownAsOpen(f300), "the case this test is about")
        XCTAssertEqual(selected, [f300])
        XCTAssertEqual(rows().last, "files 3/3")
        waitUntil("known as open") { isKnownAsOpen(f300) }
        XCTAssertEqual(selected, [f300])
        XCTAssertEqual(rows().first, "f300*")
        XCTAssertEqual(rows().last, "files 1/3")
        XCTAssertTrue(clip.bounds.contains(outline.rect(ofRow: try XCTUnwrap(row(f300)))), "on the screen")

        let f250 = root + "/f250", f251 = root + "/f251"
        open(f250)
        wc.showCurrentFile()
        XCTAssertFalse(isKnownAsOpen(f250))
        select(f251)
        waitUntil("known as open") { isKnownAsOpen(f250) }
        XCTAssertEqual(selected, [f251])
        XCTAssertEqual(rows().last, "files 2/3")
    }

    /// Wherever the user was on the page before, the new one is seen from its beginning.
    func testPageStartsAtItsBeginning() throws {
        for i in 100..<350 { try file("f\(i)") }
        for i in 100..<250 { try folder("d\(i)") }
        showRoot()
        let clip = tree.view.scrollView.contentView
        func pager(_ section: TreeModel.Section) -> Int {
            (0..<outline.numberOfRows).first { if case .pager(root, section, _, _)? = tree.node(at: $0)?.row { true } else { false } }!
        }
        /// To the row of pages, which is at the end of the page, and on by it: by a key, or else by a button.
        func turn(_ section: TreeModel.Section, key: UInt16? = nil, back: Bool = false, expecting first: String, line: UInt = #line) throws {
            let row = pager(section)
            outline.scrollRowToVisible(row)
            if let key {
                outline.selectRowIndexes([row], byExtendingSelection: false)
                press(key)
            } else {
                let cell = try XCTUnwrap(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? TreePagerView)
                (back ? cell.previous : cell.next).performClick(nil)
            }
            let start = try XCTUnwrap(self.row(root + "/" + first), line: line)
            XCTAssertEqual(outline.rect(ofRow: start).minY, clip.bounds.minY, accuracy: 1, first, line: line)
        }
        try turn(.files, expecting: "f200")
        try turn(.files, expecting: "f300") // the last page is shorter, and still longer than the panel
        try turn(.files, back: true, expecting: "f200")
        try turn(.files, key: 123, expecting: "f100")
        try turn(.files, key: 124, expecting: "f200")
        try turn(.folders, expecting: "d200")
        try turn(.folders, key: 123, expecting: "d100")

        // A page that is on the screen as a whole does not move it.
        app.setSetting("treePageSize", .number(10))
        outline.scrollRowToVisible(pager(.files))
        outline.scrollRowToVisible(pager(.folders) + 1)
        let y = clip.bounds.minY
        XCTAssertGreaterThan(y, 0)
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: pager(.files), makeIfNecessary: true) as? TreePagerView)
        cell.next.performClick(nil)
        XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
    }

    /// The main thread never had much to do at once. In units of work, not in milliseconds: a slow or a busy machine must
    /// not fail this. Sorting all the names here (120 – 170) is noticed when the folder opens, not when it is sorted by size.
    /// Waiting for the disk takes no processor time: `FolderReadingTests.testMainThreadDoesNotWaitForTheDisk` checks it for the
    /// reading of folders, but nothing here would notice `FolderTree` itself waiting for the disk.
    private func assertMainThreadWasFree(line: UInt = #line) throws {
        let work = try XCTUnwrap(MainLatency.longestTurnWork, line: line)
        print("znotes: big folder, longest turn of the main thread: \(Int(work)) units of work, \(MainLatency.longestTurnPlace)")
        XCTAssertLessThan(work, 100, "usually 10 – 35; reading the folder here takes 170 and more", line: line)
    }

    /// A dot in the name makes the first expanding of a folder slow, see TreeRowViews.swift.
    func testNamesOfRowViewsHaveNoDot() {
        for type in [TreeEntryView.self, TreePagerView.self, TreeMessageView.self] as [NSView.Type] {
            let animator = NSStringFromClass(object_getClass(type.init(frame: .zero).animator())!)
            XCTAssertFalse(animator.contains("."), animator)
        }
    }

    /// NFR-2: the main thread while a folder with 10 000 files opens.
    func testBigFolderDoesNotStopTheWindow() throws {
        try folder("big")
        for i in 0..<10_000 { XCTAssertTrue(FileManager.default.createFile(atPath: root + "/big/file \(i)", contents: nil)) }
        showRoot()
        let item = outline.item(atRow: row(root + "/big")!)
        MainLatency.start()
        let start = Date()
        outline.expandItem(item)
        waitUntil("the first page") { rows(root + "/big").count == 101 }
        let took = Date().timeIntervalSince(start)
        pause(0.1)
        MainLatency.stop()
        try assertMainThreadWasFree()
        XCTAssertLessThan(took, 2, "1 s in a release build, checked by the E2E test")
    }

    // MARK: Sorting, columns, favorites

    private func fileNames() -> [String] { rows().filter { !$0.contains(" ") } }
    private func cells(_ path: String) -> [String] {
        guard let i = row(path), let v = outline.view(atColumn: 0, row: i, makeIfNecessary: true) as? TreeEntryView else { return [] }
        return v.values.map(\.stringValue)
    }
    /// The items of the view menu: the sort orders first, then the columns.
    private func choose(sort: TreeSort) {
        let menu = tree.makeViewMenu()
        menu.performActionForItem(at: menu.items.firstIndex { $0.representedObject as? String == sort.rawValue }!)
    }
    private func choose(column: TreeColumn) {
        let menu = tree.makeViewMenu()
        menu.performActionForItem(at: menu.items.lastIndex { $0.representedObject as? String == column.rawValue }!)
    }
    private var openTitle: String { L("Открыть", "Open") }
    private var copyTitle: String { L("Скопировать путь", "Copy Path") }
    private var pasteTitle: String { L("Вставить", "Paste") }
    private var renameTitle: String { L("Переименовать", "Rename") }
    private var addTitle: String { L("Добавить в избранное", "Add to Favorites") }
    private var removeTitle: String { L("Убрать из избранного", "Remove from Favorites") }
    private func panelWidth(_ width: CGFloat) {
        wc.treeSplit.setPosition(width, ofDividerAt: 0)
        wc.rootView.layoutSubtreeIfNeeded()
    }
    private func setDate(_ path: String, _ seconds: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: path)
    }

    /// AC-16, FR-28: one menu, applied at once, in every window.
    func testSortMenu() throws {
        let a = try file("a", "1"), b = try file("b", "123"), c = try file("c", "12")
        try folder("z")
        try folder("y")
        try setDate(a, 3000)
        try setDate(b, 1000)
        try setDate(c, 2000)
        showRoot()
        let second = window()
        second.toggleTree(nil)
        second.folderTree!.reveal(root, expandsLast: true)
        XCTAssertEqual(tree.view.viewOptions.toolTip, L("Вид дерева", "Tree View Options"))
        choose(sort: .size)
        XCTAssertEqual(rows(), ["y", "z", "b", "c", "a"])
        XCTAssertEqual(savedSettings.treeSort, .size)
        XCTAssertEqual(second.folderTree!.model.sort, .size)
        XCTAssertEqual(tree.makeViewMenu().items.filter { $0.state == .on }.map(\.title), [TreeViewOptions.title(.size)])
        choose(sort: .modified)
        XCTAssertEqual(rows(), ["y", "z", "a", "c", "b"])
        choose(sort: .name)
        XCTAssertEqual(rows(), ["y", "z", "a", "b", "c"])
    }

    /// AC-17, FR-27: the columns and the order are there after a restart.
    func testColumnsComeBack() throws {
        let a = try file("a.txt", "12345")
        try setDate(a, 86_400 * 40)
        showRoot()
        panelWidth(500)
        choose(column: .modified)
        choose(column: .size)
        choose(sort: .modified)
        XCTAssertEqual(tree.shownColumns, [.modified, .size])
        XCTAssertEqual(tree.view.header.labels.map(\.stringValue), [TreeColumns.title(.modified), TreeColumns.title(.size)])
        wc.rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(tree.view.scrollView.frame.minY, tree.view.header.frame.maxY, "the titles are above the rows, not under them")
        XCTAssertEqual(tree.view.header.frame.height, TreeColumnsHeader.height)
        // The same after the width alone has changed what fits.
        panelWidth(140)
        XCTAssertEqual(tree.view.scrollView.frame.minY, TreePanelView.headerHeight)
        panelWidth(500)
        XCTAssertEqual(tree.view.scrollView.frame.minY, tree.view.header.frame.maxY)
        XCTAssertEqual(cells(a), [TreeColumns.dateText(Date(timeIntervalSince1970: 86_400 * 40), .system), TreeColumns.sizeText(5)])
        XCTAssertEqual(savedSettings.treeColumns, [.modified, .size])
        app.reloadSettings()
        let restarted = savedSettings
        XCTAssertEqual(restarted.treeColumns, [.modified, .size])
        XCTAssertEqual(restarted.treeSort, .modified)
        choose(column: .modified)
        choose(column: .size)
        XCTAssertEqual(tree.shownColumns, [])
        XCTAssertTrue(tree.view.header.isHidden)
        XCTAssertEqual(cells(a), [])
    }

    /// Both formats, in every window; the wider dates fit into their column.
    func testDateFormat() throws {
        let old = try file("old", "1"), new = try file("new", "1")
        let day = Date(timeIntervalSince1970: 1_798_000_000), now = Date()
        try setDate(old, day.timeIntervalSince1970)
        try setDate(new, now.timeIntervalSince1970)
        showRoot()
        let second = window()
        second.toggleTree(nil)
        second.folderTree!.reveal(root, expandsLast: true)
        waitUntil("the folder in the second window") {
            (0..<second.folderTree!.outline.numberOfRows).contains { second.folderTree!.node(at: $0)?.entry?.path == old }
        }
        panelWidth(500)
        second.treeSplit.setPosition(500, ofDividerAt: 0)
        second.rootView.layoutSubtreeIfNeeded()
        choose(column: .modified)
        let time = TreeColumns.dateText(now, .system, now: now)
        func check(_ expected: String, _ dates: TreeDateFormat, line: UInt = #line) throws {
            XCTAssertEqual(cells(old), [expected], line: line)
            XCTAssertEqual(cells(new), [time], "today: the time", line: line)
            for t in [tree, second.folderTree!] {
                let i = try XCTUnwrap((0..<t.outline.numberOfRows).first { t.node(at: $0)?.entry?.path == old }, line: line)
                let v = try XCTUnwrap(t.outline.view(atColumn: 0, row: i, makeIfNecessary: true) as? TreeEntryView, line: line)
                v.layoutSubtreeIfNeeded()
                let field = try XCTUnwrap(v.values.first, line: line)
                XCTAssertEqual(field.stringValue, expected, line: line)
                XCTAssertGreaterThanOrEqual(field.frame.width, field.intrinsicContentSize.width, line: line)
                XCTAssertEqual(field.frame.width, TreeColumns.width(.modified, dates), line: line)
            }
            tree.view.header.layoutSubtreeIfNeeded()
            XCTAssertEqual(tree.view.header.labels.first?.frame.width, TreeColumns.width(.modified, dates), line: line)
        }
        func tip() -> String? { (outline.view(atColumn: 0, row: row(old)!, makeIfNecessary: true) as? TreeEntryView)?.toolTip }
        let system = TreeColumns.dateText(day, .system)
        let fullTip = tip()
        try check(system, .system)

        app.showSettings(nil)
        let s = try XCTUnwrap(app.settingsWindow)
        defer { s.close() }
        let field = s.field("treeDateFormat"), setting = s.row("treeDateFormat")
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(field.placeholderString, TreeColumns.day(now, .system))
        s.type("YYYY-mm-dd", into: "treeDateFormat")
        XCTAssertEqual(savedSettings.treeDateFormat, "YYYY-mm-dd")
        let iso = TreeDateFormat.custom("yyyy-MM-dd")
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: day)
        let isoText = String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
        try check(isoText, iso)
        XCTAssertEqual(tip(), fullTip, "the tooltip has the full date as before")

        s.type("YYYY-HH", into: "treeDateFormat")
        XCTAssertFalse(setting.message.isHidden)
        XCTAssertEqual(field.stringValue, "YYYY-HH")
        XCTAssertEqual(savedSettings.treeDateFormat, "YYYY-mm-dd", "not written")
        try check(isoText, iso)
        s.type("", into: "treeDateFormat")
        XCTAssertTrue(setting.message.isHidden)
        XCTAssertEqual(savedSettings.treeDateFormat, "system")
        try check(system, .system)

        // By hand; what is not a format is the one of macOS, and the window tells it.
        func write(_ format: String) throws {
            try Data(#"{"settingsVersion":1,"treeColumns":["modified"],"treeDateFormat":"\#(format)"}"#.utf8).write(to: AppPaths.settingsFile)
            app.reloadSettings()
        }
        try write("YYYY-MM-DD")
        try check(isoText, iso)
        XCTAssertEqual(field.stringValue, "YYYY-MM-DD")
        try write("")
        try check(system, .system)
        XCTAssertTrue(setting.message.isHidden, "empty is not a mistake")
        try write("nonsense")
        try check(system, .system)
        XCTAssertEqual(field.stringValue, "nonsense")
        XCTAssertFalse(setting.message.isHidden)
        setting.resetButton.performClick(nil)
        XCTAssertEqual(savedSettings.treeDateFormat, "system")
        XCTAssertTrue(setting.message.isHidden)
    }

    /// FR-29: the right columns go first, the name keeps 100 points and is cut in the middle.
    func testColumnsInANarrowPanel() throws {
        let name = "a very long name of a file that cannot fit anywhere.txt"
        let path = try file(name)
        showRoot()
        TreeColumn.allCases.forEach { choose(column: $0) }
        var seen: [[TreeColumn]] = []
        for width in stride(from: CGFloat(700), through: 140, by: -20) {
            panelWidth(width)
            if seen.last != tree.shownColumns { seen.append(tree.shownColumns) }
            let v = try XCTUnwrap(outline.view(atColumn: 0, row: row(path)!, makeIfNecessary: true) as? TreeEntryView)
            v.layoutSubtreeIfNeeded()
            if !tree.shownColumns.isEmpty { XCTAssertGreaterThanOrEqual(v.label.frame.width, TreeColumns.minNameWidth - 1, "\(width)") }
            XCTAssertEqual(v.label.lineBreakMode, .byTruncatingMiddle)
            XCTAssertTrue(v.toolTip!.hasPrefix(name))
        }
        XCTAssertEqual(seen, [[.created, .modified, .size], [.created, .modified], [.created], []])
    }

    /// A file grows in another program: the size and the order follow in 2 s.
    func testGrowingFileIsSeen() throws {
        let a = try file("a", "1"), b = try file("b", "123")
        showRoot()
        tree.isActive = { true }
        panelWidth(500)
        choose(column: .size)
        choose(sort: .size)
        XCTAssertEqual(rows(), ["b", "a"])
        XCTAssertEqual(cells(a), [TreeColumns.sizeText(1)])
        pause(0.5)
        let reads = tree.monitor.readPaths.filter { $0 == root }.count
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: a))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("456789".utf8))
        try handle.close()
        waitUntil("the new size and order", 2) { rows() == ["a", "b"] && cells(a) == [TreeColumns.sizeText(7)] }
        XCTAssertEqual(tree.monitor.readPaths.filter { $0 == root }.count, reads, "the folder itself did not change")
        XCTAssertEqual(cells(b), [TreeColumns.sizeText(3)])
    }

    /// Not the active application: nothing is asked.
    func testSizesAreNotCheckedInTheBackground() throws {
        let a = try file("a", "1")
        showRoot()
        tree.isActive = { false }
        choose(sort: .size)
        pause(0.3)
        try FileHandle(forWritingTo: URL(fileURLWithPath: a)).write(contentsOf: Data("12345".utf8))
        pause(2)
        XCTAssertEqual(tree.model.listing(of: root)?.files.first?.size, 1)
    }

    func testBigFolderSortedBySizeDoesNotStopTheWindow() throws {
        try folder("big")
        for i in 0..<10_000 { XCTAssertTrue(FileManager.default.createFile(atPath: root + "/big/file \(i)", contents: nil)) }
        showRoot()
        tree.isActive = { true }
        panelWidth(500)
        choose(sort: .size)
        let item = outline.item(atRow: row(root + "/big")!)
        outline.expandItem(item)
        waitUntil("the first page") { rows(root + "/big").count == 101 }
        let grown = root + "/big/file 9000"
        MainLatency.start()
        try Data("grown".utf8).write(to: URL(fileURLWithPath: grown))
        waitUntil("first in the order", 3) { rows(root + "/big").first == "file 9000" }
        pause(1.8)
        MainLatency.stop()
        try assertMainThreadWasFree()
    }

    /// AC-20, FR-34 – FR-36.
    func testFavorites() throws {
        let sub = try folder("one/two"), a = try file("a.txt")
        showRoot()
        XCTAssertTrue(tree.view.favorites.isHidden, "an empty list takes no room")
        let top = tree.view.scrollView.frame.minY
        func menuTitles() -> [String] {
            let menu = outline.menu!
            menu.update()
            return menu.items.filter { !$0.isHidden }.map(\.title)
        }
        select(a)
        XCTAssertEqual(menuTitles(), [openTitle, renameTitle, L("Вырезать", "Cut"), L("Копировать", "Copy"), pasteTitle, copyTitle, "", "Finder"])
        select(root + "/one")
        XCTAssertEqual(menuTitles(), [openTitle, renameTitle, pasteTitle, copyTitle, addTitle, "", "Finder"])
        let second = window()
        second.toggleTree(nil)
        outline.menu!.performActionForItem(at: outline.menu!.items.firstIndex { $0.title == addTitle }!)
        XCTAssertEqual(menuTitles(), [openTitle, renameTitle, pasteTitle, copyTitle, removeTitle, "", "Finder"])
        wc.rootView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(tree.view.scrollView.frame.minY, top)
        XCTAssertEqual(second.folderTree!.view.favorites.items.map(\.path), [root + "/one"])
        XCTAssertEqual(Favorites.load().paths, [root + "/one"])

        tree.reveal(sub, expandsLast: true)
        waitUntil("expanded") { !tree.model.isRevealing }
        outline.collapseItem(outline.item(atRow: row(root + "/one")!))
        tree.view.favorites.open(row: 0)
        waitUntil("gone to") { selected == [root + "/one"] && row(sub) != nil }

        let menu = NSMenu()
        tree.view.favorites.fill(menu, row: 0)
        XCTAssertEqual(menu.items.map(\.title), [removeTitle, copyTitle])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(Favorites.load().paths, [])
        XCTAssertTrue(tree.view.favorites.isHidden)
        XCTAssertTrue(second.folderTree!.view.favorites.isHidden)
    }

    /// FR-36, FR-37.
    func testLongListOfFavoritesAndSameNames() throws {
        for i in 0..<40 { try folder("p\(i)/same") }
        showRoot()
        app.changeFavorites { favorites in (0..<40).forEach { favorites.add(root + "/p\($0)/same") } }
        wc.rootView.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(tree.view.favorites.frame.height, tree.view.bounds.height * 0.4)
        XCTAssertGreaterThan(tree.view.scrollView.frame.height, tree.view.bounds.height * 0.5)
        XCTAssertEqual(tree.view.favorites.items[3].title, "same")
        XCTAssertEqual(tree.view.favorites.items[3].detail, "p3")
        XCTAssertEqual(FavoritesView.items(["/a/x", "/b/y"]).map(\.detail), ["", ""])
    }

    /// AC-21, FR-37: a folder that goes away is pale and works again when it is back.
    func testUnavailableFavorite() throws {
        let disk = try folder("disk/projects")
        showRoot()
        app.changeFavorites { $0.add(disk) }
        try FileManager.default.moveItem(atPath: root + "/disk", toPath: root + "/away")
        waitUntil("pale", 4) { tree.view.favorites.items.first?.isAvailable == false }
        tree.view.favorites.open(row: 0)
        XCTAssertFalse(tree.model.isRevealing)
        try FileManager.default.moveItem(atPath: root + "/away", toPath: root + "/disk")
        waitUntil("back", 4) { tree.view.favorites.items.first?.isAvailable == true }
        tree.view.favorites.open(row: 0)
        waitUntil("gone to") { selected == [disk] }
    }

    func testDiskThatDoesNotAnswerIsAskedOnce() {
        let release = DispatchSemaphore(value: 0), count = NSLock()
        nonisolated(unsafe) var asked = 0
        let availability = FolderAvailability { _ in
            count.lock()
            asked += 1
            count.unlock()
            release.wait()
            return true
        }
        availability.check(["/dead"])
        XCTAssertTrue(availability.isAvailable("/dead"))
        pause(1.1)
        availability.check(["/dead"])
        availability.check(["/dead"])
        XCTAssertFalse(availability.isAvailable("/dead"))
        XCTAssertEqual(asked, 1)
        release.signal()
        waitUntil("an answer") { availability.isAvailable("/dead") }
    }

    /// Collapsing a folder with expanded ones inside: they come back with it, also when the tree goes there by itself.
    func testExpandedFoldersInsideACollapsedOne() throws {
        let beside = try file("beside")
        try folder("one/two")
        let x = try file("one/two/x.txt")
        showRoot()
        for path in [root + "/one", root + "/one/two"] {
            outline.expandItem(outline.item(atRow: row(path)!))
            waitUntil(path) { tree.model.listing(of: path) != nil }
        }
        waitUntil("x") { row(x) != nil }
        for byTree in [false, true] {
            outline.collapseItem(outline.item(atRow: row(root + "/one")!))
            XCTAssertNil(row(x))
            XCTAssertTrue(tree.model.isExpanded(root + "/one/two"), "remembered")
            try file("one/two/new \(byTree)")
            if byTree {
                tree.reveal(root + "/one", expandsLast: true)
            } else {
                outline.expandItem(outline.item(atRow: row(root + "/one")!))
            }
            waitUntil("back, with what has changed") { row(x) != nil && row(root + "/one/two/new \(byTree)") != nil }
        }
        XCTAssertNotNil(row(beside))
    }

    private func append(_ text: String, to path: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// The size changed while its column was off, and the order did not: the column shows it as it is now.
    func testColumnTurnedOnShowsWhatIsKnownNow() throws {
        for byStats in [TreeSort.name, .size] {
            let a = try file("a", "1")
            try file("b", "123456789")
            showRoot()
            tree.isActive = { true }
            panelWidth(500)
            // Something makes the dates and sizes be checked.
            choose(column: .created)
            if byStats == .size { choose(sort: .size) }
            XCTAssertEqual(cells(a).count, 1)
            try append("2345", to: a)
            waitUntil("checked", 4) { tree.model.listing(of: root)?.files.first { $0.name == "a" }?.size == 5 }
            choose(column: .size)
            XCTAssertEqual(cells(a).last, TreeColumns.sizeText(5), "\(byStats)")
            choose(column: .size)
            choose(column: .created)
            choose(sort: .name)
        }
    }

    /// The same when the column had no room and gets it.
    func testColumnThatGetsRoomShowsWhatIsKnownNow() throws {
        let a = try file("a", "1")
        showRoot()
        tree.isActive = { true }
        panelWidth(140)
        choose(sort: .size)
        choose(column: .size)
        XCTAssertEqual(tree.shownColumns, [])
        XCTAssertEqual(cells(a), [])
        try append("2345", to: a)
        waitUntil("checked", 4) { tree.model.listing(of: root)?.files.first { $0.name == "a" }?.size == 5 }
        panelWidth(500)
        XCTAssertEqual(cells(a), [TreeColumns.sizeText(5)])
    }

    /// FR-16: a file that moves to another place in the order does not take the scroll position with it.
    func testScrollStaysWhenRowsAtTheTopMove() throws {
        for i in 0..<90 { try setDate(try file(String(format: "f%02d", i)), Double(100_000 - i)) }
        showRoot()
        tree.isActive = { true }
        choose(sort: .modified)
        let clip = tree.view.scrollView.contentView
        func top() -> String { tree.node(at: outline.row(at: NSPoint(x: 1, y: clip.bounds.minY + 1)))?.key ?? "" }
        // Folders above `root` come and go, so places are counted from its row.
        func offset() -> CGFloat { clip.bounds.minY - outline.rect(ofRow: row(root)!).minY }
        func index(_ path: String) -> Int { row(path)! - row(root)! }
        func scroll(to path: String) {
            clip.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: row(path)!).minY))
            tree.view.scrollView.reflectScrolledClipView(clip)
            XCTAssertEqual(top(), path)
        }

        // The limit is only for what never comes: a folder is read, and a new date is noticed, later on a busy machine.
        func waitFor(_ what: String, line: UInt = #line, _ done: () -> Bool) { waitUntil(what, 60, line: line, done) }

        // The row at the top moves away: the ones under it stay where they are.
        scroll(to: root + "/f45")
        var y = offset(), before = index(root + "/f45")
        // One more folder above all of this. Its own row is waited for: the number of rows above `root` does not tell, as
        // other programs remove their folders from the temporary folder at any moment.
        let above = FilePath.parent(root) + "/above"
        try FileManager.default.createDirectory(atPath: above, withIntermediateDirectories: false)
        waitFor("the folder above") { row(above) != nil }
        XCTAssertLessThan(try XCTUnwrap(row(above)), try XCTUnwrap(row(root)))
        XCTAssertEqual(offset(), y, accuracy: 1)
        try setDate(root + "/f45", 200_000)
        waitFor("moved") { index(root + "/f45") < before }
        XCTAssertEqual(offset(), y, accuracy: 1)
        // The one that was above comes into the place the moved one has left.
        XCTAssertEqual(top(), root + "/f44")
        XCTAssertEqual(index(root + "/f46"), before + 1)

        // Every row on the screen has changed: the offset stays.
        scroll(to: root + "/f60")
        y = offset()
        before = index(root + "/f60")
        let visible = outline.rows(in: outline.visibleRect)
        let paths = (visible.location..<NSMaxRange(visible)).compactMap { tree.node(at: $0)?.entry?.path }
        for (i, path) in paths.enumerated() { try setDate(path, Double(300_000 - i)) }
        waitFor("moved") { paths.allSatisfy { index($0) < before } }
        XCTAssertEqual(offset(), y, accuracy: 1)
    }

    // MARK: Opening and marks

    /// The end of a long name is on the screen: the name gets shorter in the middle.
    func testLongNamesEndInThePanel() throws {
        let path = try file("a rather long name of a file that does not fit in the panel 10.txt")
        open(path)
        wc.toggleTree(nil)
        waitUntil("the row") { self.outline.selectedRow >= 0 }
        for width in [220, 300, 180] as [CGFloat] { // in 140 there is no room at all so many folders deep
            wc.treeSplit.setPosition(width, ofDividerAt: 0)
            wc.rootView.layoutSubtreeIfNeeded()
            let clip = tree.view.scrollView.contentView
            // The outline takes its new width in the next drawing of the window, and there is none while nobody sees it, as
            // with a locked screen.
            outline.tile()
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: outline.selectedRow, makeIfNecessary: true) as? TreeEntryView)
            cell.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(cell.label.convert(cell.label.bounds, to: clip).maxX, clip.bounds.maxX, "\(width)")
            XCTAssertLessThanOrEqual(outline.frame.width, clip.bounds.width + 0.5, "\(width)")
        }
    }

    /// AC-12, FR-20.
    func testDoubleClickGoesToTheTabInAnotherWindow() throws {
        let a = try file("a"), b = try file("b")
        let second = window()
        open(a, in: second)
        second.newDocument(nil)
        showRoot()
        tree.activate(row: row(a)!)
        XCTAssertEqual(app.allDocuments.filter { $0.fileURL?.path == a }.count, 1)
        XCTAssertEqual(second.activeDocument?.fileURL?.path, a)
        tree.activate(row: row(b)!)
        XCTAssertEqual(wc.activeDocument?.fileURL?.path, b)
        // A folder opens in the tree.
        try folder("c")
        waitUntil("the folder") { row(root + "/c") != nil }
        tree.activate(row: row(root + "/c")!)
        XCTAssertTrue(tree.model.isExpanded(root + "/c"))
    }

    /// AC-13, AC-14, FR-22: open files of every window.
    func testOpenAndUnsavedFiles() throws {
        for name in ["a", "b", "c", "d"] { try file(name) }
        showRoot()
        let second = window()
        open(root + "/d")
        open(root + "/c", in: second)
        waitUntil("open files") { rows() == ["c*", "d*", "a", "b"] }
        let d = try XCTUnwrap(wc.activeDocument)
        func cell(_ name: String) -> TreeEntryView { outline.view(atColumn: 0, row: row(root + "/" + name)!, makeIfNecessary: true) as! TreeEntryView }
        XCTAssertTrue(NSFontManager.shared.traits(of: cell("d").label.font!).contains(.boldFontMask))
        XCTAssertFalse(NSFontManager.shared.traits(of: cell("a").label.font!).contains(.boldFontMask))
        XCTAssertTrue(cell("d").marker.isHidden)
        // Typing: the list of open files is put together once, not for every character.
        var updates = 0
        let observer = NotificationCenter.default.addObserver(forName: .znOpenFilesChanged, object: nil, queue: nil) { _ in updates += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        for _ in 0..<20 { d.editor!.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0)) }
        XCTAssertEqual(updates, 1)
        waitUntil("the marker") { rows() == ["c*", "d!", "a", "b"] }
        XCTAssertFalse(cell("d").marker.isHidden)
        XCTAssertEqual(cell("d").accessibilityLabel(), ["d", L("открыт", "open"), L("не сохранено", "not saved")].joined(separator: ", "))
        wc.saveDocument(nil)
        waitUntil("saved") { rows() == ["c*", "d*", "a", "b"] }
        XCTAssertTrue(cell("d").marker.isHidden)
        second.requestCloseTab(at: 0)
        waitUntil("closed") { rows() == ["d*", "a", "b", "c"] }
        // Under another name.
        app.write(d, to: URL(fileURLWithPath: root + "/b"), in: wc)
        waitUntil("another name") { rows() == ["b*", "a", "c", "d"] }
    }

    /// AC-15, FR-21, FR-38.
    func testDraggingFilesOutOfTheTree() throws {
        let a = try file("a.txt"), b = try file("мой файл.txt"), c = try file("b$.txt"), d = try folder("dir")
        open(a)
        showRoot()
        waitUntil("open") { rows().contains("a.txt*") }
        select(a, b, c, d)
        let moveQuestions = { Alerts.shown.filter { $0 == "moveFiles" }.count }, asked = moveQuestions()
        // As in the tree: which of the alphabets comes first depends on the languages of the system.
        let inTree = rows().map { root + "/" + $0.replacingOccurrences(of: "*", with: "") }
        XCTAssertEqual(Array(inTree.prefix(2)), [d, a])
        let drag = TestDrag(tree)
        let urls = drag.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(urls?.map(\.path), inTree)
        XCTAssertEqual(drag.draggingPasteboard.pasteboardItems?.compactMap { $0.string(forType: .znTreePath) }, inTree)
        XCTAssertTrue(wc.activeDocument!.editor!.textView.performDragOperation(drag))
        XCTAssertEqual(wc.documents.compactMap(\.fileURL?.path), Array(inTree.dropFirst()), "two more tabs, the folder is left out")
        for path in [a, b, c] { XCTAssertTrue(FileManager.default.fileExists(atPath: path)) }
        select(a, b)
        XCTAssertTrue(wc.tabBar.performDragOperation(TestDrag(tree)))
        XCTAssertEqual(wc.documents.count, 3)
        // Nothing of this moves a file or asks about it.
        XCTAssertEqual(moveQuestions(), asked)
        // Copy Path.
        let general = NSPasteboard.general, saved = general.string(forType: .string)
        defer { MainWindowController.copyToPasteboard(saved ?? "") }
        tree.copyPaths([b])
        XCTAssertEqual(general.string(forType: .string), b)
        tree.copyPaths([a, b])
        XCTAssertEqual(general.string(forType: .string), ShellPath.escape([a, b]))
    }

    /// Pipes and devices are not read: it would never end.
    func testOnlyRegularFilesAreOpened() throws {
        let pipe = root + "/pipe"
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        showRoot()
        let tabs = app.allDocuments.count
        for path in [pipe, "/dev/zero"] {
            let start = Date()
            open(path)
            XCTAssertLessThan(Date().timeIntervalSince(start), 1, path)
            let sheet = wc.window?.attachedSheet
            XCTAssertNotNil(sheet, "a message about \(path)")
            sheet.map { wc.window?.endSheet($0) }
            pause(0.3)
        }
        tree.activate(row: row(pipe)!)
        XCTAssertEqual(app.allDocuments.count, tabs)
        wc.window?.attachedSheet.map { wc.window?.endSheet($0) }
        XCTAssertThrowsError(try app.readDocument(URL(fileURLWithPath: pipe)))
    }

    /// FR-25.
    func testBigFilesAreOpenedAfterAQuestion() throws {
        XCTAssertEqual(AppController.bigFileSize, 50 * 1024 * 1024)
        AppController.bigFileSize = 100
        defer { AppController.bigFileSize = 50 << 20 }
        let big = try file("big.txt", String(repeating: "x", count: 101)), small = try file("small.txt", String(repeating: "x", count: 100))
        let urls = [big, small].map { URL(fileURLWithPath: $0) }
        setenv("ZNOTES_TEST_ALERT_ANSWER", "second", 1)
        app.openAskingAboutBigFiles(urls, in: wc)
        pause(0.1)
        XCTAssertEqual(alerts.last, "openBigFiles")
        XCTAssertTrue(app.allDocuments.allSatisfy(\.isUntitled), "none of them")
        let questions = alerts.count
        app.openAskingAboutBigFiles([urls[1]], in: wc)
        XCTAssertEqual(alerts.count, questions, "no question")
        XCTAssertEqual(wc.activeDocument?.fileURL?.path, small)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        app.openAskingAboutBigFiles(urls, in: wc)
        waitUntil("both") { app.allDocuments.filter { !$0.isUntitled }.count == 2 }
        app.openAskingAboutBigFiles(urls, in: wc)
        XCTAssertEqual(alerts.count, questions + 1, "it is open already")
    }

    // MARK: Marker

    /// FR-24.
    func testMarkerTextCanBeRead() {
        for c in [MarkerView.light, MarkerView.dark] { XCTAssertGreaterThanOrEqual(c.text.contrast(with: c.stroke), 4.5) }
        XCTAssertGreaterThan(MarkerView.light.stroke.contrast(with: HexColor(rgb: 0)), 10, "light pink")
    }

    /// FR-23: the same file, the same uneven shape.
    func testMarkerShape() {
        let r = NSRect(x: 0, y: 0, width: 120, height: 19)
        func points(_ p: NSBezierPath) -> [NSPoint] {
            (0..<p.elementCount).map { i in
                var a = [NSPoint](repeating: .zero, count: 3)
                return p.element(at: i, associatedPoints: &a) == .curveTo ? a[2] : a[0]
            }
        }
        let a = MarkerView.path(in: r, seed: "/a"), b = MarkerView.path(in: r, seed: "/b")
        XCTAssertEqual(points(a), points(MarkerView.path(in: r, seed: "/a")))
        XCTAssertNotEqual(points(a), points(b))
        XCTAssertTrue(r.insetBy(dx: -0.5, dy: -0.5).contains(a.bounds), "\(a.bounds)")
        XCTAssertGreaterThan(Set(points(a).map { ($0.y * 10).rounded() }).count, 8, "the edge is not straight")
    }

    /// Changes that follow each other quickly are written together.
    private var savedSettings: AppSettings {
        app.settingsStore.flush()
        return AppSettings.load()
    }

    // MARK: Session and settings window

    /// FR-19.
    func testExpandedFoldersComeBack() throws {
        try folder("a/b")
        try file("a/b/x")
        showRoot()
        for f in ["/a", "/a/b"] {
            outline.expandItem(outline.item(atRow: row(root + f)!))
            waitUntil(f) { tree.model.listing(of: root + f) != nil }
        }
        let state = try XCTUnwrap(wc.sessionState().tree)
        XCTAssertEqual(state.expanded.suffix(2), [root + "/a", root + "/a/b"])
        wc = window(tree: state)
        XCTAssertNil(wc.folderTree, "not before the window is ready")
        wc.startRestoredTree()
        waitUntil("the same folders") { rows(root + "/a/b") == ["x"] }
        XCTAssertEqual(wc.sessionState().tree, state)
        XCTAssertEqual(selected, [], "not at the file")
        XCTAssertFalse(wc.window?.firstResponder === outline)
    }

    func testSettingsWindow() throws {
        app.showSettings(nil)
        let s = try XCTUnwrap(app.settingsWindow)
        defer { s.close() }
        XCTAssertEqual(s.checkbox("showHiddenFiles").state, .off)
        XCTAssertEqual(s.field("treePageSize").stringValue, "100")
        s.checkbox("showHiddenFiles").performClick(nil)
        XCTAssertTrue(savedSettings.showHiddenFiles)
        for (typed, used) in [("50", 50), ("500", 50), ("3", 50), ("10.5", 50), ("abc", 50), ("", 50), ("10", 10)] {
            s.type(typed, into: "treePageSize")
            XCTAssertEqual(s.field("treePageSize").stringValue, typed)
            XCTAssertEqual(savedSettings.treePageSize, used, typed)
        }
        // The menu over the tree and the window show the same.
        showRoot()
        choose(sort: .size)
        choose(column: .modified)
        XCTAssertEqual(s.popUp("treeSort").chosenSetting, "size")
        let columns = s.row("treeColumns").controls as! [NSButton]
        XCTAssertEqual(columns.map(\.state), [.off, .on, .off])
        columns[0].performClick(nil)
        XCTAssertTrue(s.popUp("treeSort").chooseSetting("created"))
        XCTAssertEqual(savedSettings.treeColumns, [.created, .modified])
        XCTAssertEqual(tree.model.sort, .created)
    }
}
