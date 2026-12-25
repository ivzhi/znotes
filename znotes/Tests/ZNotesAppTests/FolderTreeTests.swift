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

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-tree-\(UUID().uuidString.prefix(8))")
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
        PluginHost.shared = nil
        Document.onPluginTextChange = nil
        Document.diskLoader = nil
        Document.onPathChange = nil
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        chmod(root + "/locked", 0o700)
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
        tree.reveal(root, expandsLast: true)
        waitUntil("the folder", line: line) { tree.model.listing(of: root) != nil && !tree.model.isRevealing }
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
        for id in ["undo", "redo", "copy", "cut", "paste"] { XCTAssertEqual(wc.editorToolbar.state(of: id)?.enabled, false, id) }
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
        app.setTreePageSize(500)
        XCTAssertEqual(app.settings.treePageSize, 100)
        app.setTreePageSize(1)
        XCTAssertEqual(tree.model.pageSize, 10)
        XCTAssertEqual(rows().count, 22)
        try Data(#"{"treePageSize": 500, "showHiddenFiles": true}"#.utf8).write(to: AppPaths.settingsFile)
        try file(".dot")
        app.reloadSettings()
        XCTAssertEqual(tree.model.pageSize, 100)
        XCTAssertTrue(tree.model.showsHidden)
        waitUntil("a hidden file") { rows().contains(".dot") }
    }

    /// NFR-2: the main thread while a folder with 10 000 files opens.
    func testBigFolderDoesNotStopTheWindow() throws {
        try folder("big")
        for i in 0..<10_000 { XCTAssertTrue(FileManager.default.createFile(atPath: root + "/big/file \(i)", contents: nil)) }
        showRoot()
        let item = outline.item(atRow: row(root + "/big")!)
        var longest = 0.0, last = Date()
        let timer = Timer(timeInterval: 0.002, repeats: true) { _ in
            longest = max(longest, Date().timeIntervalSince(last))
            last = Date()
        }
        RunLoop.main.add(timer, forMode: .common)
        let start = Date()
        outline.expandItem(item)
        waitUntil("the first page") { rows(root + "/big").count == 101 }
        let took = Date().timeIntervalSince(start)
        pause(0.1)
        timer.invalidate()
        XCTAssertLessThan(longest, 0.1)
        XCTAssertLessThan(took, 2, "1 s in a release build, checked by the E2E test")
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
        XCTAssertEqual(s.hiddenFilesBox.state, .off)
        XCTAssertEqual(s.pageSizeField.stringValue, "100")
        s.hiddenFilesBox.performClick(nil)
        XCTAssertTrue(AppSettings.load().showHiddenFiles)
        for (typed, used) in [("50", "50"), ("500", "100"), ("3", "10"), ("abc", "10"), ("", "10")] {
            s.pageSizeField.stringValue = typed
            s.pageSizeField.sendAction(s.pageSizeField.action, to: s.pageSizeField.target)
            XCTAssertEqual(s.pageSizeField.stringValue, used, typed)
            XCTAssertEqual(String(AppSettings.load().treePageSize), used, typed)
        }
    }
}
