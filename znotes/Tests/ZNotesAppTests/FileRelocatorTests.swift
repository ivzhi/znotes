import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Renaming in the folder tree: the field, the reasons, and everything that follows the file.
final class FileRelocatorTests: XCTestCase {
    private var support: URL!
    private var root: String!
    private var app: AppController!
    private var wc: MainWindowController!
    private var tree: FolderTree { wc.folderTree! }
    private var journal: String { support.path + "/session/moves.json" }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = treeTestFolder("znotes-move")
        let files = support.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        root = files.standardizedFileURL.path
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        start()
    }

    /// As a launch: the session is read and written.
    private func start() {
        app = AppController()
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        app.startSession()
        wc = app.windowControllers[0]
        wc.window?.setFrame(NSRect(x: 100, y: 100, width: 900, height: 500), display: true)
        EditorToolbarTests.keepAlive.append(contentsOf: [app!] + app.windowControllers)
    }

    override func tearDown() {
        app.sessionQueue.sync {}
        app.store.didChangeDisk = {}
        for doc in app.allDocuments { doc.isDirty = false }
        for w in app.windowControllers {
            w.window?.makeFirstResponder(nil)
            w.window?.close()
        }
        app.sessionQueue.sync {}
        app.flushSettings(reportingErrors: false) // a write put off would make the folder again after its removal
        PluginHost.shared = nil
        Document.onPluginTextChange = nil
        Document.diskLoader = nil
        Document.onPathChange = nil
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    // MARK: Helpers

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

    @discardableResult
    private func open(_ path: String, in w: MainWindowController? = nil) throws -> Document {
        app.open([URL(fileURLWithPath: path)], in: w ?? wc)
        return try XCTUnwrap(app.allDocuments.first { $0.fileURL?.path == path })
    }

    private func type(_ text: String, in doc: Document) throws {
        try XCTUnwrap(doc.editor).textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted() }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    private func waitUntil(_ what: String, _ timeout: TimeInterval = 10, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { pause(0.01) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// The reason, or nil when it was renamed.
    private func rename(_ path: String, to name: String, line: UInt = #line) -> String? {
        var answer: String??
        app.relocator.rename(path, to: name) { answer = .some($0) }
        waitUntil("an answer", line: line) { answer != nil }
        return answer ?? nil
    }

    private func showRoot(line: UInt = #line) {
        if !wc.treeSplit.isPanelShown { wc.toggleTree(nil) }
        revealAndWait(root, in: tree, line: line)
    }

    private func rows() -> [String] {
        (0..<tree.outline.numberOfRows).compactMap { i in
            guard let entry = tree.node(at: i)?.entry, FilePath.parent(entry.path) == root else { return nil }
            return entry.file.name + (entry.state == .closed ? "" : entry.state == .open ? "*" : "!")
        }
    }

    private var selected: [String] { tree.outline.selectedRowIndexes.compactMap { tree.node(at: $0)?.key } }

    /// ↩ on the row, as the key arrives.
    private func startField(_ path: String) throws -> TreeRename {
        waitUntil("the row") { tree.testRow(path) != nil }
        tree.outline.selectRowIndexes([try XCTUnwrap(tree.testRow(path))], byExtendingSelection: false)
        wc.window?.makeFirstResponder(tree.outline)
        tree.outline.keyDown(with: try key(36, "\r"))
        return try XCTUnwrap(tree.rename)
    }

    private func key(_ code: UInt16, _ characters: String) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: wc.window?.windowNumber ?? 0,
                                       context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private func press(_ code: UInt16, _ characters: String) throws { wc.window?.firstResponder?.keyDown(with: try key(code, characters)) }

    /// A second window in front of the first one.
    private func secondWindow() -> MainWindowController {
        app.newWindow(nil)
        let w = app.windowControllers.last!
        EditorToolbarTests.keepAlive.append(w)
        return w
    }

    // MARK: Files

    /// AC-25.
    func testTabFollowsItsFileWithEdits() throws {
        let a = try file("a.txt", "one two"), b = root + "/b.txt", doc = try open(a)
        try type("edit ", in: doc)
        let tv = try XCTUnwrap(doc.editor).textView
        tv.setSelectedRange(NSRange(location: 3, length: 2))
        let shown = Alerts.shown.count, watched = doc.fingerprint
        XCTAssertNil(rename(a, to: "b.txt"))
        XCTAssertEqual(doc.fileURL?.path, b)
        XCTAssertEqual(doc.text, "edit one two")
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 3, length: 2))
        XCTAssertEqual(doc.fingerprint, watched)
        XCTAssertEqual(wc.window?.title, "b.txt")
        XCTAssertEqual(wc.tabBar.items.map(\.title), ["b.txt"])
        app.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        pause(1.6) // the watcher of the old path would have spoken by now
        XCTAssertEqual(wc.noticeBar.text, "")
        XCTAssertEqual(Alerts.shown.count, shown)
        var saved: Bool?
        app.save(doc, in: wc) { saved = $0 }
        XCTAssertEqual(saved, true)
        XCTAssertEqual(names(), ["b.txt"])
        XCTAssertEqual(read(b), "edit one two")
        doc.undoManager.undo()
        XCTAssertEqual(doc.text, "one two")
        // The new path is watched.
        unlink(b)
        waitUntil("the message") { wc.noticeBar.text.contains("b.txt") }
    }

    /// The saved contents the tab is compared with go along: without its edits the tab is not unsaved.
    func testUndoneEditsAreNotUnsavedAfterTheRenaming() throws {
        let a = try file("a.txt", "one two"), b = root + "/b.txt", doc = try open(a)
        doc.undoManager.groupsByEvent = false
        func edit(_ text: String) throws {
            doc.undoManager.beginUndoGrouping()
            try type(text, in: doc)
            doc.undoManager.endUndoGrouping()
        }
        showRoot()
        try edit("edit ")
        waitUntil("the mark") { rows() == ["a.txt!"] }
        XCTAssertNil(rename(a, to: "b.txt"))
        waitUntil("the mark at the new name") { rows() == ["b.txt!"] }
        doc.undoManager.undo()
        XCTAssertEqual(doc.text, "one two")
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(wc.tabBar.items.map(\.isDirty), [false])
        waitUntil("no mark") { rows() == ["b.txt*"] }
        try edit("new ")
        XCTAssertTrue(doc.isDirty)
        var saved: Bool?
        app.save(doc, in: wc) { saved = $0 }
        waitUntil("saved") { saved != nil }
        XCTAssertEqual(saved, true)
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(read(b), "new one two")
        XCTAssertEqual(names(), ["b.txt"])
    }

    func testTwoTabsOfOneFile() throws {
        let a = try file("a.txt"), other = secondWindow(), first = try open(a)
        let second = try app.readDocument(URL(fileURLWithPath: a))
        other.addDocument(second)
        app.watch(second)
        try type("edit ", in: first)
        XCTAssertNil(rename(a, to: "b.txt"))
        XCTAssertEqual([first, second].map { $0.fileURL?.path }, [root + "/b.txt", root + "/b.txt"])
        XCTAssertEqual([first, second].map(\.isDirty), [true, false])
        pause(1.3)
        XCTAssertEqual([wc, other].map { $0?.noticeBar.text }, ["", ""])
    }

    /// AC-27, FR-43.
    func testReasonsLeaveEverythingAsItWas() throws {
        let a = try file("a.txt", "a"), doc = try open(a)
        try file("b.txt", "b")
        for (name, part) in [("b.txt", "b.txt"), ("", ""), ("..", ".."), ("x/y", "/"), ("x\ny", ""), (String(repeating: "n", count: 300), "")] {
            let reason = try XCTUnwrap(rename(a, to: name), name)
            XCTAssertTrue(part.isEmpty || reason.contains(part), reason)
        }
        XCTAssertNotNil(rename(root + "/gone", to: "new"))
        XCTAssertNil(rename(a, to: "a.txt"), "the same name")
        XCTAssertEqual(names(), ["a.txt", "b.txt"])
        XCTAssertEqual([read(a), read(root + "/b.txt")], ["a", "b"])
        XCTAssertEqual(doc.fileURL?.path, a)
        app.sessionQueue.sync {}
        XCTAssertFalse(exists(journal))
    }

    func testOnlyTheCaseChanges() throws {
        let a = try file("a.txt"), doc = try open(a)
        XCTAssertNil(rename(a, to: "A.txt"))
        XCTAssertEqual(names(), ["A.txt"])
        XCTAssertEqual(doc.displayName, "A.txt")
    }

    func testLanguageFollowsTheExtension() throws {
        let a = try file("a.json", "{}"), doc = try open(a)
        XCTAssertEqual(doc.language?.id, "json")
        XCTAssertNil(rename(a, to: "a.txt"))
        XCTAssertNil(doc.language)
        XCTAssertNil(rename(root + "/a.txt", to: "a.json"))
        XCTAssertEqual(doc.language?.id, "json")
    }

    /// The question is about the file at its old path.
    func testOpenQuestion() throws {
        let a = try file("a.txt"), doc = try open(a)
        var answer: ((URL?) -> Void)?
        app.chooseSavePlace = { _, _, _, _, done in answer = done }
        app.save(doc, in: wc, saveAs: true)
        XCTAssertTrue(try XCTUnwrap(rename(a, to: "b.txt")).contains("a.txt"))
        answer?(nil)
        // "Changed on disk", with a real sheet.
        try type("edit ", in: doc)
        try file("a.txt", "theirs, longer")
        app.checkDisk(doc, in: wc)
        XCTAssertTrue(app.isAsking(about: doc))
        XCTAssertNotNil(rename(a, to: "b.txt"))
        XCTAssertTrue(exists(a))
        waitUntil("the sheet") { self.wc.window?.attachedSheet != nil }
        _ = Alerts.click(0)
        waitUntil("the sheet is gone") { self.wc.window?.attachedSheet == nil }
        XCTAssertNil(rename(a, to: "b.txt"))
        XCTAssertEqual(doc.text, "edit text")
    }

    func testLinks() throws {
        let a = try file("a.txt"), link = root + "/link.txt"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "a.txt")
        let doc = try open(link)
        XCTAssertNil(rename(link, to: "other.txt"))
        XCTAssertEqual(doc.fileURL?.path, root + "/other.txt", "the link itself")
        XCTAssertEqual(read(a), "text")
        try type("edit ", in: doc)
        XCTAssertNil(rename(a, to: "b.txt"))
        XCTAssertEqual(doc.fileURL?.path, root + "/b.txt", "the link leads nowhere now")
        app.save(doc, in: wc)
        XCTAssertEqual(read(root + "/b.txt"), "edit text")
        XCTAssertEqual(names(), ["b.txt", "other.txt"])
    }

    /// The file of the tab was deleted; another one at its place is not its file.
    func testVanishedFileDoesNotFollow() throws {
        let a = try file("a.txt"), doc = try open(a)
        unlink(a)
        app.checkDisk(doc, in: wc)
        XCTAssertNotNil(doc.vanished)
        try file("a.txt", "another file")
        XCTAssertNil(rename(a, to: "b.txt"))
        XCTAssertEqual(doc.fileURL?.path, a)
        app.save(doc, in: wc)
        XCTAssertEqual([read(a), read(root + "/b.txt")], ["text", "another file"])
    }

    // MARK: Folders

    /// AC-26.
    func testFolderWithAnOpenFile() throws {
        let x = try folder("x/y"), a = try file("x/y/a.txt"), other = secondWindow(), doc = try open(a, in: other)
        for path in [root + "/x", x] { XCTAssertTrue(try XCTUnwrap(rename(path, to: "new")).contains("a.txt")) }
        XCTAssertTrue(exists(a))
        other.removeTab(at: try XCTUnwrap(other.index(of: doc)))
        XCTAssertNil(rename(root + "/x", to: "new"))
        XCTAssertEqual(doc.fileURL?.path, root + "/new/y/a.txt")
        app.reopenClosedTab(in: other)
        XCTAssertEqual(other.activeDocument?.fileURL?.path, root + "/new/y/a.txt")
        XCTAssertEqual(other.activeDocument?.text, "text")
    }

    /// The path of the tab does not have the name of the folder in it, or has it spelled in another way.
    func testFolderWithAFileOpenInAnotherWay() throws {
        let x = try folder("Folder"), a = try file("Folder/a.txt")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: "Folder")
        try FileManager.default.createSymbolicLink(atPath: root + "/file link", withDestinationPath: a)
        for path in [root + "/link/a.txt", root + "/file link", root + "/folder/a.txt", try XCTUnwrap(FilePath.real(a))] {
            guard exists(path) else { continue } // the disk tells the case
            let doc = try app.readDocument(URL(fileURLWithPath: path))
            wc.addDocument(doc)
            let reason = try XCTUnwrap(rename(x, to: "new"), path)
            XCTAssertTrue(reason.contains(doc.displayName), reason)
            wc.removeTab(at: try XCTUnwrap(wc.index(of: doc)))
        }
        XCTAssertNil(rename(x, to: "new"))
    }

    func testFolderInTmp() throws {
        let name = "znotes-move-\(UUID().uuidString.prefix(8))", real = "/private/tmp/" + name
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: real) }
        try Data("text".utf8).write(to: URL(fileURLWithPath: real + "/a.txt"))
        _ = try open("/tmp/\(name)/a.txt")
        XCTAssertTrue(try XCTUnwrap(rename(real, to: name + "-new")).contains("a.txt"))
        XCTAssertTrue(exists(real))
    }

    /// Otherwise the unsaved texts would be lost.
    func testFolderOfTheSession() throws {
        app.flushSession(synchronously: true)
        for path in [support.path, support.path + "/session", support.path + "/session/tabs"] {
            XCTAssertNotNil(rename(path, to: "new"), path)
            XCTAssertTrue(exists(path))
        }
    }

    // MARK: Everything that follows

    /// FR-46.
    func testClosedTabsWindowsAndLists() throws {
        let x = try folder("x"), a = try file("x/a.txt"), b = try file("x/b.txt"), other = secondWindow()
        let tab = try open(a), inWindow = try open(b, in: other)
        try type("edit ", in: inWindow)
        other.toggleTree(nil)
        let otherTree = try XCTUnwrap(other.folderTree)
        waitForTree(otherTree, "the tree") { otherTree.model.isExpanded(x) }
        app.changeFavorites { $0.add(x) }
        wc.removeTab(at: try XCTUnwrap(wc.index(of: tab)))
        setenv("ZNOTES_TEST_ALERT_ANSWER", "closeWindowWithChangedFiles=third", 1)
        other.window?.performClose(nil)
        waitUntil("the window is closed") { app.windowControllers.count == 1 }
        XCTAssertNil(rename(x, to: "y"))
        let y = root + "/y"
        XCTAssertEqual(tab.fileURL?.path, y + "/a.txt")
        XCTAssertEqual(inWindow.fileURL?.path, y + "/b.txt")
        XCTAssertEqual(app.recent.paths, [y + "/b.txt", y + "/a.txt"])
        XCTAssertEqual(RecentFiles.load().paths, app.recent.paths)
        XCTAssertEqual(app.favorites.paths, [y])
        XCTAssertEqual(Favorites.load().paths, [y])
        app.flushSession(synchronously: true)
        let window = try XCTUnwrap(app.store.load().state.windows.first)
        XCTAssertEqual(window.tabs.compactMap(\.filePath), [y + "/b.txt"])
        XCTAssertEqual(window.tree?.expanded.last, y)
        XCTAssertFalse(exists(journal))
    }

    // MARK: Session

    /// The session taken before the renaming is still being written after it.
    func testLateSessionDoesNotBringTheOldPathBack() throws {
        let a = try file("a.txt"), doc = try open(a)
        try type("edit ", in: doc)
        let started = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        var isFirst = true // on the queue of the session
        app.store.didChangeDisk = {
            guard isFirst else { return }
            isFirst = false
            started.signal()
            goOn.wait()
        }
        app.relocator.willRename = { [app] in
            app!.flushSession()
            started.wait()
        }
        XCTAssertNil(rename(a, to: "b.txt"))
        XCTAssertEqual(names(), ["b.txt"])
        XCTAssertTrue(exists(journal), "the session on the disk has the old path")
        goOn.signal()
        app.sessionQueue.sync {}
        XCTAssertEqual(app.store.load().state.windows.flatMap(\.tabs).map(\.filePath), [root + "/b.txt"])
        XCTAssertFalse(exists(journal))
    }

    func testJournalStaysUntilTheSessionIsWritten() throws {
        let a = try file("a.txt")
        try open(a)
        struct Full: Error {}
        app.store.didChangeDisk = { throw Full() }
        XCTAssertNil(rename(a, to: "b.txt"))
        app.sessionQueue.sync {}
        XCTAssertTrue(exists(journal))
        XCTAssertNotNil(rename(root + "/b.txt", to: "c.txt"), "there is room for one")
        XCTAssertEqual(names(), ["b.txt"])
        app.store.didChangeDisk = {}
        waitUntil("written again") { !self.exists(self.journal) }
        XCTAssertNil(rename(root + "/b.txt", to: "c.txt"))
    }

    func testRenamingsGoOneByOne() throws {
        let a = try file("a.txt"), b = try file("b.txt"), docs = try [open(a), open(b)]
        var reasons: [String?] = []
        app.relocator.rename(a, to: "c.txt") { reasons.append($0) }
        app.relocator.rename(b, to: "a.txt") { reasons.append($0) }
        app.relocator.rename(root + "/c.txt", to: "b.txt") { reasons.append($0) }
        waitUntil("all") { reasons.count == 3 }
        XCTAssertEqual(reasons, [nil, nil, nil])
        XCTAssertEqual(docs.map(\.displayName), ["b.txt", "a.txt"])
        app.sessionQueue.sync {}
        XCTAssertFalse(exists(journal))
    }

    /// Between the journal and the renaming.
    func testFileReplacedAtTheLastMoment() throws {
        let a = try file("a.txt")
        app.relocator.willRename = { try? AtomicFile.write(Data("theirs".utf8), to: URL(fileURLWithPath: a)) }
        XCTAssertNotNil(rename(a, to: "b.txt"))
        XCTAssertEqual(names(), ["a.txt"])
        app.relocator.willRename = { [root] in FileManager.default.createFile(atPath: root! + "/b.txt", contents: Data("b".utf8)) }
        XCTAssertNotNil(rename(a, to: "b.txt"))
        XCTAssertEqual([read(a), read(root + "/b.txt")], ["theirs", "b"])
        app.sessionQueue.sync {}
        XCTAssertFalse(exists(journal))
    }

    // MARK: Field

    func testFieldInTheRow() throws {
        let a = try file("a.txt"), doc = try open(a)
        try file("c.txt")
        try type("edit ", in: doc)
        showRoot()
        waitUntil("the marks") { rows() == ["a.txt!", "c.txt"] }
        let field = try startField(a)
        XCTAssertTrue(wc.window?.firstResponder === field.field.currentEditor())
        XCTAssertEqual(field.field.currentEditor()?.selectedRange, NSRange(location: 0, length: 1), "without the extension")
        // Changes of the disk wait, the field stays.
        try file("b.txt")
        waitUntil("the folder is read") { tree.model.listing(of: root)?.files.count == 3 }
        XCTAssertEqual(rows(), ["a.txt!", "c.txt"])
        XCTAssertNotNil(field.field.window)
        // A taken name: the reason, and the field is still there.
        field.field.currentEditor()?.insertText("b")
        try press(36, "\r")
        waitUntil("the reason") { !field.reason.isHidden }
        XCTAssertTrue(field.reason.label.stringValue.contains("b.txt"), field.reason.label.stringValue)
        XCTAssertTrue(tree.view.bounds.contains(field.reason.frame))
        XCTAssertTrue(tree.rename === field)
        XCTAssertEqual(names(), ["a.txt", "b.txt", "c.txt"])
        field.field.currentEditor()?.insertText("z")
        XCTAssertTrue(field.reason.isHidden, "another name")
        try press(36, "\r")
        waitUntil("renamed") { tree.rename == nil }
        XCTAssertEqual(rows(), ["bz.txt!", "b.txt", "c.txt"], "at once, with its marks")
        XCTAssertEqual(selected, [root + "/bz.txt"])
        XCTAssertTrue(wc.window?.firstResponder === tree.outline)
        XCTAssertNil(field.field.superview)
        pause(1.5)
        XCTAssertEqual(rows(), ["bz.txt!", "b.txt", "c.txt"])
    }

    func testEscapeAndLeavingTheField() throws {
        let a = try file("a.txt")
        showRoot()
        var field = try startField(a)
        field.field.currentEditor()?.insertText("b")
        try press(53, "\u{1b}")
        XCTAssertNil(tree.rename)
        XCTAssertTrue(wc.window?.firstResponder === tree.outline)
        XCTAssertEqual(names(), ["a.txt"])
        // Leaving the field renames.
        field = try startField(a)
        field.field.currentEditor()?.insertText("b")
        wc.focusText()
        waitUntil("renamed") { tree.rename == nil }
        XCTAssertEqual(names(), ["b.txt"])
        XCTAssertTrue(wc.window?.firstResponder is ZTextView, "the focus stays where the user went")
        // The field cannot stay to show the reason.
        field = try startField(root + "/b.txt")
        field.field.currentEditor()?.insertText("x/y")
        wc.focusText()
        waitUntil("closed") { tree.rename == nil }
        XCTAssertTrue(wc.noticeBar.text.contains("b.txt"), wc.noticeBar.text)
        XCTAssertEqual(names(), ["b.txt"])
        // The panel is closed under the field.
        field = try startField(root + "/b.txt")
        wc.toggleTree(nil)
        XCTAssertNil(tree.rename)
        XCTAssertNil(field.field.superview)
    }

    /// The user has gone to another row: the next key is for that one.
    func testSelectionStaysWhereTheUserWent() throws {
        let a = try file("a.txt"), c = try file("c.txt")
        showRoot()
        let field = try startField(a)
        field.field.currentEditor()?.insertText("b")
        wc.window?.makeFirstResponder(tree.outline)
        tree.outline.selectRowIndexes([try XCTUnwrap(tree.testRow(c))], byExtendingSelection: false)
        waitUntil("renamed") { tree.rename == nil && tree.testRow(root + "/b.txt") != nil }
        pause(0.3)
        XCTAssertEqual(names(), ["b.txt", "c.txt"])
        XCTAssertEqual(selected, [c])
    }

    /// The tree closes the field itself: the typed name is applied, a reason is not lost.
    func testTypedNameIsAppliedWhenTheTreeGoesElsewhere() throws {
        let sub = try folder("sub"), z = try file("z.txt")
        for i in 10..<25 { try file("p\(i).txt") }
        showRoot()
        let ways: [(String, () throws -> Void)] = [
            ("favorite", { self.tree.reveal(sub, expandsLast: true) }),
            ("another row", {
                self.tree.outline.selectRowIndexes([try XCTUnwrap(self.tree.testRow(z))], byExtendingSelection: false)
                self.tree.startRenaming()
                XCTAssertEqual(self.tree.rename?.path, z)
            }),
            ("sorting", { self.tree.apply(showsHidden: false, pageSize: 10, sort: .size) }),
            ("page", { self.tree.turn(self.root, .files, to: 1) }),
            ("closed panel", { self.wc.toggleTree(nil) }),
        ]
        for (i, (name, go)) in ways.enumerated() {
            for taken in [false, true] {
                tree.rename?.close()
                tree.apply(showsHidden: false, pageSize: 100)
                wc.noticeBar.message = nil
                let old = "a\(i)\(taken).txt", new = taken ? "z.txt" : "b\(i).txt"
                try file(old)
                showRoot()
                try startField(root + "/" + old).field.currentEditor()?.selectAll(nil)
                tree.rename?.field.currentEditor()?.insertText(new)
                try go()
                XCTAssertNotEqual(tree.rename?.path, root + "/" + old, name)
                if taken {
                    waitUntil("the reason: \(name)") { wc.noticeBar.text.contains(old) }
                    XCTAssertTrue(exists(root + "/" + old), name)
                } else {
                    waitUntil("renamed: \(name)") { exists(root + "/" + new) }
                    XCTAssertFalse(exists(root + "/" + old), name)
                    pause(0.2)
                    XCTAssertEqual(wc.noticeBar.text, "", name)
                }
            }
        }
        XCTAssertEqual(read(z), "text")
    }

    /// The next page is seen from its beginning, also after the typed name was applied.
    func testPageTurnedUnderTheFieldStartsAtItsBeginning() throws {
        for i in 100..<250 { try file("f\(i).txt") }
        showRoot()
        tree.apply(showsHidden: false, pageSize: 100)
        try startField(root + "/f198.txt").field.currentEditor()?.selectAll(nil)
        tree.rename?.field.currentEditor()?.insertText("f000.txt")
        tree.turn(root, .files, to: 1)
        let clip = tree.outline.enclosingScrollView!.contentView
        for _ in 0..<2 {
            let start = try XCTUnwrap(tree.testRow(root + "/f200.txt"))
            XCTAssertEqual(tree.outline.rect(ofRow: start).minY, clip.bounds.minY, accuracy: 1)
            waitUntil("renamed") { exists(root + "/f000.txt") }
            pause(0.5)
        }
        XCTAssertFalse(exists(root + "/f198.txt"))
    }

    /// A very long composed character in the name field: the window goes on, and the system refuses the name.
    func testLongPastedNameIsRefusedAtOnce() throws {
        let a = try file("a.txt")
        showRoot()
        for unit in ["\u{915}\u{94D}", "\u{1F1E6}"] {
            let name = String(repeating: unit, count: 30_000)
            let field = try startField(a)
            let editor = try XCTUnwrap(field.field.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            let start = Date()
            editor.insertText(name, replacementRange: editor.selectedRange())
            wc.window?.displayIfNeeded()
            try press(36, "\r")
            waitUntil("the reason") { !field.reason.isHidden }
            wc.window?.displayIfNeeded()
            XCTAssertLessThan(Date().timeIntervalSince(start), 3)
            XCTAssertEqual((field.field.stringValue as NSString).length, (name as NSString).length, "the name is not cut")
            field.close()
        }
        XCTAssertEqual(read(a), "text")
    }

    /// ↩ is pressed, the field goes before the answer.
    func testReasonComesAfterTheFieldIsGone() throws {
        let a = try file("a.txt")
        showRoot()
        app.relocator.willRename = { try? self.file("b.txt", "other") }
        try startField(a).testCommit("b.txt")
        XCTAssertEqual(tree.rename?.isBusy, true)
        tree.reveal(root)
        XCTAssertNil(tree.rename)
        waitUntil("the reason") { wc.noticeBar.text.contains("a.txt") }
        XCTAssertEqual(read(a), "text")
        XCTAssertEqual(read(root + "/b.txt"), "other")
    }

    func testMarkerIsNotSeenUnderTheField() throws {
        let a = try file("a.txt")
        try type("edit ", in: open(a))
        showRoot()
        let field = try startField(a), cell = try XCTUnwrap(field.field.superview as? TreeEntryView)
        XCTAssertTrue(cell.marker.isHidden)
        try press(53, "\u{1b}")
        XCTAssertFalse(cell.marker.isHidden)
    }

    func testMenuItemIsForOneRow() throws {
        let a = try file("a.txt"), b = try file("b.txt")
        showRoot()
        let menu = try XCTUnwrap(tree.outline.menu), item = try XCTUnwrap(menu.items.first { $0.title == L("Переименовать", "Rename") })
        for (paths, enabled) in [([a], true), ([a, b], false), ([], false)] {
            tree.outline.selectRowIndexes(IndexSet(paths.compactMap(tree.testRow)), byExtendingSelection: false)
            XCTAssertEqual(tree.validateMenuItem(item), enabled)
        }
        tree.outline.selectRowIndexes([try XCTUnwrap(tree.testRow(b))], byExtendingSelection: false)
        _ = (item.target as? NSObject)?.perform(item.action, with: item)
        XCTAssertEqual(tree.rename?.path, b)
    }

    /// The folder stays expanded in every window, also when the tree goes there by another path.
    func testFolderStaysExpanded() throws {
        let x = try folder("x/in"), other = secondWindow()
        try file("x/in/a.txt")
        showRoot()
        for w in [wc!, other] {
            if !w.treeSplit.isPanelShown { w.toggleTree(nil) }
            revealAndWait(x, in: try XCTUnwrap(w.folderTree))
            waitUntil("expanded") { w.folderTree?.testRow(x + "/a.txt") != nil }
        }
        let field = try startField(root + "/x")
        XCTAssertEqual(field.field.currentEditor()?.selectedRange.length, 1)
        field.testCommit("y")
        waitUntil("renamed") { tree.rename == nil }
        for w in [wc!, other] {
            let t = try XCTUnwrap(w.folderTree)
            XCTAssertNotNil(t.testRow(root + "/y/in/a.txt"))
            XCTAssertNil(t.testRow(root + "/x"))
            XCTAssertEqual(t.model.expanded.filter { FilePath.isInside($0, root) }, [root + "/y", root + "/y/in"])
        }
        try file("y/in/b.txt")
        waitUntil("the new path is watched") { tree.testRow(root + "/y/in/b.txt") != nil }
    }

    /// The file goes to another page of the folder.
    func testRenamedFileIsShown() throws {
        for i in 10..<40 { try file("f\(i).txt") }
        app.setSetting("treePageSize", .number(10))
        showRoot()
        try startField(root + "/f10.txt").testCommit("z.txt")
        waitUntil("renamed") { tree.rename == nil }
        waitUntil("the row") { selected == [root + "/z.txt"] }
        let row = try XCTUnwrap(tree.testRow(root + "/z.txt"))
        XCTAssertTrue(tree.outline.rows(in: tree.outline.visibleRect).contains(row))
    }

    // MARK: Launch

    func testLaunchAfterACrash() throws {
        let x = try folder("x"), a = try file("x/a.txt"), doc = try open(a)
        try type("edit ", in: doc)
        app.changeFavorites { $0.add(x) }
        app.flushSession(synchronously: true)
        // Killed right after the renaming: this instance stays in memory, but it must not write over the session of the next one.
        app.sessionSuspended = true
        let entry = try XCTUnwrap(RenamedEntry(x, newName: "y"))
        try MoveJournal(directory: AppPaths.sessionDirectory).begin(MoveRecord(entry, followers: app.followers(of: entry)))
        try entry.rename()
        doc.isDirty = false
        app.windowControllers.forEach { $0.window?.orderOut(nil) }
        start()
        let restored = try XCTUnwrap(app.allDocuments.first)
        XCTAssertEqual(restored.fileURL?.path, root + "/y/a.txt")
        XCTAssertEqual(restored.text, "edit text")
        XCTAssertTrue(restored.isDirty)
        XCTAssertEqual(app.favorites.paths, [root + "/y"])
        XCTAssertEqual(app.recent.paths, [root + "/y/a.txt"])
        waitUntil("the session is written") { !self.exists(self.journal) }
        XCTAssertEqual(app.store.load().state.windows[0].tabs.map(\.filePath), [root + "/y/a.txt"])
    }
}
