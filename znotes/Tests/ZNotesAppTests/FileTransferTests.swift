import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Files cut, copied and pasted in the folder tree: tabs and unsaved texts, taken names, failures, another disk.
final class FileTransferTests: XCTestCase {
    private var support: URL!
    private var root: String!
    private var app: AppController!
    private var wc: MainWindowController!
    private var trash: String { support.path + "/trash" }
    private var journal: String { support.path + "/session/moves.json" }
    /// Names the user was asked about.
    private var asked: [FileTransfer.Question] = []

    override func setUpWithError() throws {
        _ = NSApplication.shared
        // "!" keeps the folder on the first page of the temporary folder, as in FolderTreeTests.
        support = FileManager.default.temporaryDirectory.appendingPathComponent("!znotes-paste-\(UUID().uuidString.prefix(8))")
        let files = support.appendingPathComponent("files")
        for f in [files, support.appendingPathComponent("trash"), files.appendingPathComponent("x")] {
            try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        }
        root = files.standardizedFileURL.path
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "transferFailed=first,moveFiles=first", 1)
        AppSettings().save()
        app = AppController()
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        app.startSession()
        wc = app.windowControllers[0]
        wc.window?.setFrame(NSRect(x: 100, y: 100, width: 900, height: 500), display: true)
        EditorToolbarTests.keepAlive.append(contentsOf: [app!] + app.windowControllers)
        // Never the Trash of the user.
        app.relocator.trash = { [trash] url in
            let place = trash + "/" + url.lastPathComponent
            try FileManager.default.moveItem(atPath: url.path, toPath: place) // from another disk too
            return URL(fileURLWithPath: place)
        }
        answer(.skip)
    }

    override func tearDown() {
        FileTransfer.answer = nil
        app.sessionQueue.sync {}
        app.store.didChangeDisk = {}
        for doc in app.allDocuments { doc.isDirty = false }
        for w in app.windowControllers {
            w.window?.makeFirstResponder(nil)
            w.window?.close()
        }
        app.sessionQueue.sync {}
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

    private func answer(_ answer: FileTransfer.Answer, forAll: Bool = false) {
        FileTransfer.answer = { [weak self] question in
            self?.asked.append(question)
            return (answer, forAll)
        }
    }

    @discardableResult
    private func file(_ name: String, _ text: String = "text") throws -> String {
        let path = name.hasPrefix("/") ? name : root + "/" + name
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    @discardableResult
    private func folder(_ name: String) throws -> String {
        try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
        return root + "/" + name
    }

    private var x: String { root + "/x" }

    @discardableResult
    private func open(_ path: String, in w: MainWindowController? = nil) throws -> Document {
        app.open([URL(fileURLWithPath: path)], in: w ?? wc)
        return try XCTUnwrap(app.allDocuments.first { $0.fileURL?.path == path })
    }

    private func replaceText(of doc: Document, _ text: String) throws {
        let tv = try XCTUnwrap(doc.editor).textView
        tv.insertText(text, replacementRange: NSRange(location: 0, length: (tv.string as NSString).length))
    }

    private func save(_ doc: Document, line: UInt = #line) {
        var saved: Bool?
        app.save(doc, in: wc) { saved = $0 }
        waitUntil("saved", line: line) { saved != nil }
        XCTAssertEqual(saved, true, line: line)
    }

    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    private func exists(_ path: String) -> Bool { FileCopy.isTaken(path) }
    private func names(_ folder: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() }
    private func visible(_ folder: String) -> [String] { names(folder).filter { !$0.hasPrefix(".") } }

    private func waitUntil(_ what: String, _ timeout: TimeInterval = 15, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { pause(0.01) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Cuts or copies and pastes; what could not be done.
    @discardableResult
    private func paste(_ paths: [String], cut: Bool, to folder: String? = nil, line: UInt = #line) -> [FileTransfer.Failure] {
        app.fileClipboard = FileClipboard(paths: paths, isCut: cut)
        app.paste(into: folder ?? x, from: wc)
        let transfer = app.transfer
        waitUntil("the end", line: line) { app.transfer == nil }
        app.sessionQueue.sync {}
        XCTAssertFalse(exists(journal), "the journal", line: line)
        XCTAssertEqual(names(folder ?? x).filter { $0.hasPrefix(".znotes") }, [], "temporary files", line: line)
        return transfer?.failures ?? []
    }

    private func move(_ paths: String..., to folder: String? = nil, line: UInt = #line) -> [FileTransfer.Failure] { paste(paths, cut: true, to: folder, line: line) }
    private func copy(_ paths: String..., to folder: String? = nil, line: UInt = #line) -> [FileTransfer.Failure] { paste(paths, cut: false, to: folder, line: line) }

    /// Nothing is said about files that were changed or are gone.
    private func assertQuiet(line: UInt = #line) {
        app.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        pause(1.4) // the watcher of the old path would have spoken by now
        XCTAssertEqual(app.windowControllers.map(\.noticeBar.text).joined(), "", line: line)
    }

    private func onAnotherDisk(size: String = "10m", _ body: (String) throws -> Void) throws {
        let mount = try folder("disk")
        let disk = try DiskImage(at: mount, size: size)
        defer {
            app.sessionQueue.sync {}
            disk.detach()
        }
        try body(mount)
    }

    private var tree: FolderTree { wc.folderTree! }

    private func showRoot() {
        if !wc.treeSplit.isPanelShown { wc.toggleTree(nil) }
        tree.reveal(root, expandsLast: true)
        waitUntil("the folder") { tree.model.listing(of: root) != nil && !tree.model.isRevealing }
    }

    private func select(_ paths: String...) {
        waitUntil("the rows") { paths.allSatisfy { tree.testRow($0) != nil } }
        tree.outline.selectRowIndexes(IndexSet(paths.compactMap { tree.testRow($0) }), byExtendingSelection: false)
        wc.window?.makeFirstResponder(tree.outline)
    }

    /// Titles of the menu of the selected rows; "-" before those that are off.
    private func menu() -> [String] {
        let menu = tree.outline.menu!
        menu.update()
        return menu.items.filter { !$0.isHidden }.map { ($0.isEnabled ? "" : "-") + $0.title }
    }

    // MARK: One disk

    /// AC-28, from the keys to the disk.
    func testMovedFileKeepsItsTabAndEdits() throws {
        let a = try file("a.txt", "1"), to = x + "/a.txt", doc = try open(a)
        try replaceText(of: doc, "2")
        showRoot()
        select(a)
        let before = Alerts.shown.count
        XCTAssertTrue(tree.outline.tryToPerform(#selector(NSText.cut(_:)), with: nil))
        XCTAssertEqual(app.fileClipboard, FileClipboard(paths: [a], isCut: true))
        select(x)
        XCTAssertTrue(tree.outline.tryToPerform(#selector(NSText.paste(_:)), with: nil))
        waitUntil("moved") { app.transfer == nil }
        XCTAssertEqual(app.fileClipboard.paths, [])
        XCTAssertFalse(exists(a))
        XCTAssertEqual(read(to), "1")
        XCTAssertEqual(doc.fileURL?.path, to)
        XCTAssertEqual(doc.text, "2")
        XCTAssertTrue(doc.isDirty)
        waitUntil("the tree") { tree.testRow(a) == nil }
        assertQuiet()
        XCTAssertEqual(Alerts.shown.count, before)
        save(doc)
        XCTAssertEqual(read(to), "2")
        XCTAssertFalse(exists(a))
        app.flushSession(synchronously: true)
        XCTAssertEqual(app.store.load().state.windows.flatMap(\.tabs).compactMap(\.filePath), [to])
        XCTAssertEqual(app.recent.paths, [to])
    }

    /// AC-29, FR-52.
    func testCopyOfAnOpenFileHasTheTextOfTheTab() throws {
        let a = try file("a.txt", "1"), doc = try open(a)
        chmod(a, 0o640)
        try replaceText(of: doc, "2")
        XCTAssertEqual(copy(a), [])
        XCTAssertEqual([read(a), read(x + "/a.txt")], ["1", "2"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: x + "/a.txt")[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(doc.fileURL?.path, a)
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(app.fileClipboard.paths, [a], "it can be pasted once more")
        // Encoded as ⌘S does it.
        doc.encoding = .windows1251
        doc.chooseLineEnding(.crlf)
        try replaceText(of: doc, "Привет\r\nмир")
        XCTAssertEqual(copy(a, to: try folder("y")), [])
        save(doc)
        XCTAssertEqual(FileManager.default.contents(atPath: root + "/y/a.txt"), FileManager.default.contents(atPath: a))
        // What cannot be written in this encoding is a reason.
        try replaceText(of: doc, "日本")
        XCTAssertEqual(copy(a, to: try folder("z")).count, 1)
        XCTAssertEqual(names(root + "/z"), [])
        assertQuiet()
    }

    /// FR-52: a tab of a closed window is not an open one.
    func testCopyOfAFileFromAClosedWindow() throws {
        let a = try file("a.txt", "1"), other = secondWindow(), doc = try open(a, in: other)
        try replaceText(of: doc, "2")
        close(other)
        XCTAssertEqual(copy(a), [])
        XCTAssertEqual(read(x + "/a.txt"), "1")
        // The tab follows a move all the same.
        unlink(x + "/a.txt")
        XCTAssertEqual(move(a), [])
        XCTAssertEqual(doc.fileURL?.path, x + "/a.txt")
        XCTAssertEqual([doc.text, read(x + "/a.txt")], ["2", "1"])
    }

    private func secondWindow() -> MainWindowController {
        app.newWindow(nil)
        let w = app.windowControllers.last!
        EditorToolbarTests.keepAlive.append(w)
        return w
    }

    private func close(_ w: MainWindowController) {
        let n = app.windowControllers.count
        setenv("ZNOTES_TEST_ALERT_ANSWER", "closeWindowWithChangedFiles=third,transferFailed=first", 1)
        w.window?.performClose(nil)
        waitUntil("the window is closed") { app.windowControllers.count == n - 1 }
    }

    /// FR-56.
    func testCopyIntoTheSameFolder() throws {
        let a = try file("a.txt")
        XCTAssertEqual(copy(a, to: root), [])
        XCTAssertEqual(copy(a, to: root), [])
        let word = L("копия", "copy")
        XCTAssertEqual(names(root), ["a \(word) 2.txt", "a \(word).txt", "a.txt", "x"].sorted())
        XCTAssertEqual(move(a, to: root), [])
        XCTAssertTrue(exists(a), "it is there already")
        XCTAssertEqual(asked.count, 0)
    }

    /// A link is moved and copied itself, also when a tab shows its file.
    func testLinks() throws {
        let a = try file("a.txt", "1"), link = root + "/link.txt"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: a)
        let doc = try open(link)
        try replaceText(of: doc, "2")
        XCTAssertEqual(copy(link), [])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: x + "/link.txt"), a)
        unlink(x + "/link.txt")
        XCTAssertEqual(move(link), [])
        XCTAssertEqual(doc.fileURL?.path, x + "/link.txt")
        save(doc)
        XCTAssertEqual(read(a), "2")
        assertQuiet()
    }

    // MARK: Failures

    /// AC-33, FR-58.
    func testOneFailureDoesNotStopTheOthers() throws {
        let files = try (1...10).map { try file("\($0).txt", "\($0)") }
        chmod(files[5], 0)
        let shown = Alerts.shown.count
        let failures = paste(files, cut: false)
        XCTAssertEqual(failures.map(\.name), ["6.txt"])
        XCTAssertEqual(failures.first?.reason, L("Нет прав, чтобы прочитать файл.", "You do not have permission to read the file."))
        XCTAssertEqual(names(x), (1...10).filter { $0 != 6 }.map { "\($0).txt" }.sorted())
        XCTAssertEqual(Alerts.shown.suffix(from: shown), ["transferFailed"], "one list")
        XCTAssertTrue(TransferReport.alert(failures, isCopy: true).informativeText.hasPrefix("6.txt: "))
        XCTAssertNotNil(TransferReport.alert(Array(repeating: failures[0], count: 30), isCopy: true).accessoryView)
    }

    func testReasonsLeaveEverythingAsItWas() throws {
        let a = try file("a.txt", "1"), doc = try open(a), locked = try folder("locked")
        try replaceText(of: doc, "2")
        chmod(locked, 0o500)
        XCTAssertEqual(move(a, to: locked).count, 1)
        XCTAssertEqual(copy(a, to: locked).count, 1)
        XCTAssertEqual(move(root + "/gone", x, to: x).count, 2, "folders do not move")
        XCTAssertEqual(copy(a, to: root + "/nowhere").count, 1)
        XCTAssertEqual(copy(a, to: support.path + "/session").count, 1)
        XCTAssertEqual(read(a), "1")
        XCTAssertEqual(doc.fileURL?.path, a)
        XCTAssertEqual(doc.text, "2")
        assertQuiet()
    }

    /// The folder does not let the file go.
    func testFileThatCannotBeMovedStays() throws {
        let locked = try folder("locked"), a = try file("locked/a.txt", "1"), doc = try open(a)
        try replaceText(of: doc, "2")
        chmod(locked, 0o500)
        XCTAssertEqual(move(a).count, 1)
        XCTAssertEqual(names(x), [])
        XCTAssertEqual(doc.fileURL?.path, a)
        // Through a copy, as to another disk.
        var result: JobResult?
        app.relocator.transfer(FileJob(from: a, to: x + "/a.txt", isCopy: false, needsCopy: true), CopyControl()) { result = $0 }
        waitUntil("an answer") { result != nil }
        guard case .failed(let reason) = result else { return XCTFail("\(String(describing: result))") }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(names(x), [], "the copy is gone")
        XCTAssertEqual(read(a), "1")
        XCTAssertEqual(doc.fileURL?.path, a)
        XCTAssertEqual(doc.text, "2")
        assertQuiet()
    }

    // MARK: Taken names

    func testAnswers() throws {
        let files = try ["a.txt", "b.txt", "c.txt"].map { try file($0, "new") }
        for f in files { try file("x/" + FilePath.name(f), "old") }
        answer(.skip)
        XCTAssertEqual(paste(files, cut: false), [])
        XCTAssertEqual(asked.count, 3)
        XCTAssertEqual(asked.map(\.isAboutMore), [true, true, false])
        XCTAssertEqual(asked.first?.freeName, "a 2.txt")
        XCTAssertNil(asked.first?.whyNotReplaced)
        XCTAssertEqual(names(x).count, 3)
        asked = []
        answer(.rename, forAll: true)
        XCTAssertEqual(paste(files, cut: false), [])
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(names(x), ["a 2.txt", "a.txt", "b 2.txt", "b.txt", "c 2.txt", "c.txt"])
        XCTAssertEqual(names(trash), [])
        asked = []
        answer(.replace, forAll: true)
        XCTAssertEqual(paste(files, cut: true), [])
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(names(trash), ["a.txt", "b.txt", "c.txt"])
        XCTAssertEqual(files.map { read(x + "/" + FilePath.name($0)) }, ["new", "new", "new"])
        XCTAssertEqual(names(root), ["x"])
    }

    /// "Replace" for all is not about the files this command has just brought.
    func testFilesOfOneCommandDoNotReplaceEachOther() throws {
        let one = try folder("one"), two = try folder("two")
        let files = try [one, two].map { try file($0 + "/a.txt", FilePath.name($0)) }
        try file("x/a.txt", "old")
        answer(.replace, forAll: true)
        var n = 0
        FileTransfer.answer = { _ in
            n += 1
            return n == 1 ? (.replace, true) : (.rename, false)
        }
        XCTAssertEqual(paste(files, cut: false), [])
        XCTAssertEqual(n, 2)
        XCTAssertEqual([read(x + "/a.txt"), read(x + "/a 2.txt"), read(trash + "/a.txt")], ["one", "two", "old"])
    }

    /// A folder is never replaced.
    func testNameTakenByAFolder() throws {
        let a = try file("a.txt")
        try folder("x/a.txt")
        answer(.rename)
        XCTAssertEqual(move(a), [])
        XCTAssertNotNil(asked.first?.whyNotReplaced)
        XCTAssertEqual(names(x), ["a 2.txt", "a.txt"])
        let q = try XCTUnwrap(asked.first)
        XCTAssertEqual(TransferQuestion.alert(q).buttons.count, 2)
        XCTAssertEqual(TransferQuestion.alert(FileTransfer.Question(name: "a", folder: "x", freeName: "a 2", whyNotReplaced: nil, isAboutMore: true)).buttons.count, 3)
        XCTAssertEqual(TransferQuestion.alert(q).buttons[1].keyEquivalent, "\u{1b}")
    }

    /// AC-32.
    func testReplacedOpenFile() throws {
        let a = try file("a.txt", "new"), old = try file("x/a.txt", "old"), mine = try open(old), theirs = try open(a)
        try replaceText(of: mine, "old edited")
        try replaceText(of: theirs, "new edited")
        answer(.replace)
        XCTAssertEqual(move(a), [])
        XCTAssertEqual([read(old), read(trash + "/a.txt"), read(a)], ["new", "old", nil])
        XCTAssertEqual([mine.text, theirs.text], ["old edited", "new edited"])
        XCTAssertEqual(theirs.fileURL?.path, old)
        XCTAssertNil(mine.fileURL)
        XCTAssertTrue(mine.isDirty)
        XCTAssertEqual(mine.displayName, "a.txt")
        assertQuiet()
        save(theirs)
        XCTAssertEqual(read(old), "new edited")
        XCTAssertEqual(mine.text, "old edited")
        // The next session keeps the name.
        app.flushSession(synchronously: true)
        let loaded = app.store.load()
        let tab = try XCTUnwrap(loaded.state.windows.flatMap(\.tabs).first { $0.id == mine.id })
        XCTAssertNil(tab.filePath)
        XCTAssertEqual(tab.suggestedName, "a.txt")
        XCTAssertEqual(loaded.contents[mine.id], "old edited")
        // ⌘S asks for a place.
        app.save(mine, in: wc)
        waitUntil("the panel") { wc.window?.attachedSheet is NSSavePanel }
        let panel = try XCTUnwrap(wc.window?.attachedSheet as? NSSavePanel)
        XCTAssertEqual(panel.nameFieldStringValue, "a.txt")
        wc.window?.endSheet(panel, returnCode: .cancel)
        waitUntil("closed") { wc.window?.attachedSheet == nil }
    }

    /// Texts nobody has looked at: a tab that was not read yet, and the tab of a closed window.
    func testReplacedFileOfAnUnreadTabAndAClosedWindow() throws {
        let a = try file("a.txt", "new"), old = try file("x/a.txt", "old"), other = secondWindow(), closed = try open(old, in: other)
        try replaceText(of: closed, "closed edited")
        close(other)
        let unread = Document(id: UUID(), text: "", fileURL: URL(fileURLWithPath: old), untitledNumber: nil, encoding: .utf8, hasBOM: false,
                              lineEnding: .lf, lineEndingChosen: false, isDirty: false)
        unread.needsLoadFromDisk = true
        wc.addDocument(unread, activate: false)
        XCTAssertTrue(unread.needsLoadFromDisk)
        answer(.replace)
        XCTAssertEqual(copy(a), [])
        XCTAssertEqual([unread.text, closed.text], ["old", "closed edited"])
        XCTAssertNil(unread.fileURL)
        XCTAssertNil(closed.fileURL)
        XCTAssertTrue(unread.isDirty)
        XCTAssertEqual([read(old), read(trash + "/a.txt")], ["new", "old"])
        app.flushSession(synchronously: true)
        let contents = app.store.load().contents
        XCTAssertEqual([contents[unread.id], contents[closed.id]], ["old", "closed edited"])
    }

    func testUnreadTabThatCannotBeRead() throws {
        let a = try file("a.txt", "new"), old = try file("x/a.txt", "old")
        let unread = Document(id: UUID(), text: "", fileURL: URL(fileURLWithPath: old), untitledNumber: nil, encoding: .utf8, hasBOM: false,
                              lineEnding: .lf, lineEndingChosen: false, isDirty: false)
        unread.needsLoadFromDisk = true
        wc.addDocument(unread, activate: false)
        chmod(old, 0)
        answer(.replace)
        XCTAssertEqual(move(a).count, 1)
        chmod(old, 0o600)
        XCTAssertEqual([read(a), read(old)], ["new", "old"])
        XCTAssertEqual(unread.fileURL?.path, old)
        XCTAssertEqual(names(trash), [])
    }

    /// Whatever does not work after the tab let its file go, the tab gets it back.
    func testFailedReplacing() throws {
        let a = try file("a.txt", "new"), old = try file("x/a.txt", "old"), doc = try open(old)
        try replaceText(of: doc, "edited")
        doc.undoManager.removeAllActions()
        answer(.replace)
        func check(_ what: String, line: UInt = #line) {
            XCTAssertEqual([read(a), read(old)], ["new", "old"], what, line: line)
            XCTAssertEqual(doc.fileURL?.path, old, what, line: line)
            XCTAssertEqual(doc.displayName, "a.txt", what, line: line)
            XCTAssertEqual(doc.text, "edited", what, line: line)
            XCTAssertTrue(doc.isDirty, what, line: line)
            XCTAssertEqual(names(trash), [], what, line: line)
        }
        // No Trash.
        let trashing = app.relocator.trash
        app.relocator.trash = { _ in throw CocoaError(.featureUnsupported) }
        XCTAssertEqual(move(a).count, 1)
        check("no Trash")
        // The new file cannot come: it has gone just now, and another one has taken the name.
        app.relocator.trash = { [root] url in
            let place = try trashing(url)
            rename(a, root! + "/moved")
            return place
        }
        XCTAssertEqual(move(a).count, 1)
        rename(root + "/moved", a)
        check("the file is gone")
        // The session with the released tab is not on the disk.
        app.relocator.trash = trashing
        struct Full: Error {}
        app.fileClipboard = FileClipboard(paths: [a], isCut: true)
        var isReady = false
        app.relocator.willRename = { [app] in
            guard !isReady else { return }
            isReady = true
            app!.sessionQueue.sync {}
            app!.store.didChangeDisk = { throw Full() }
        }
        app.paste(into: x, from: wc)
        let transfer = app.transfer
        waitUntil("the end") { app.transfer == nil }
        XCTAssertEqual(transfer?.failures.count, 1)
        check("the session")
        app.store.didChangeDisk = {}
        app.relocator.willRename = {}
        XCTAssertEqual(move(a), [])
        XCTAssertEqual(read(old), "new")
        XCTAssertNil(doc.fileURL)
    }

    /// The tab that got its file back knows what was saved: undone edits are no edits.
    func testTabThatGotItsFileBack() throws {
        let old = try file("x/a.txt", "old"), a = try file("a.txt"), doc = try open(old)
        doc.undoManager.groupsByEvent = false
        doc.undoManager.beginUndoGrouping()
        try replaceText(of: doc, "edited")
        doc.undoManager.endUndoGrouping()
        answer(.replace)
        app.relocator.trash = { _ in throw CocoaError(.featureUnsupported) }
        XCTAssertEqual(move(a).count, 1)
        XCTAssertTrue(doc.isDirty)
        doc.undoManager.undo()
        XCTAssertEqual(doc.text, "old")
        XCTAssertFalse(doc.isDirty)
        assertQuiet()
        setenv("ZNOTES_TEST_ALERT_ANSWER", "changedOnDisk=second", 1)
        try file("x/a.txt", "changed outside")
        app.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        waitUntil("watched again") { doc.text == "changed outside" }
    }

    // MARK: Another disk

    func testMoveToAnotherDiskAndBack() throws {
        try onAnotherDisk { disk in
            let a = try file("a.txt", "1"), to = disk + "/a.txt", doc = try open(a)
            try replaceText(of: doc, "2")
            XCTAssertEqual(move(a, to: disk), [])
            XCTAssertEqual([read(a), read(to), doc.text], [nil, "1", "2"])
            XCTAssertEqual(doc.fileURL?.path, to)
            XCTAssertTrue(doc.isDirty)
            assertQuiet() // exFAT keeps another date
            save(doc)
            XCTAssertEqual([read(a), read(to)], [nil, "2"])
            assertQuiet()
            XCTAssertEqual(move(to, to: root), [])
            XCTAssertEqual([read(a), read(to)], ["2", nil])
            XCTAssertFalse(doc.isDirty)
            assertQuiet()
            // A name that is taken there, and one more that only looks different.
            try file(disk + "/A.TXT", "old")
            answer(.replace)
            XCTAssertEqual(move(a, to: disk), [])
            XCTAssertEqual(asked.count, 1)
            XCTAssertEqual(visible(disk), ["a.txt"])
            XCTAssertEqual(read(to), "2")
            XCTAssertEqual(names(trash).count, 1)
        }
    }

    /// AC-34.
    func testNoRoomOnTheOtherDisk() throws {
        try onAnotherDisk { disk in
            // All but 1 MB is taken.
            let free = try XCTUnwrap(FileManager.default.attributesOfFileSystem(forPath: disk)[.systemFreeSize] as? Int)
            try Data(count: free - 1 << 20).write(to: URL(fileURLWithPath: disk + "/filler"))
            let a = try file("a.txt", String(repeating: "0123456789abcde\n", count: 1 << 17)), doc = try open(a)
            let tv = try XCTUnwrap(doc.editor).textView
            tv.insertText("edit ", replacementRange: NSRange(location: 0, length: 0))
            for cut in [true, false] {
                let failures = paste([a], cut: cut, to: disk)
                XCTAssertEqual(failures.map(\.reason), [L("На диске не хватает места.", "There is not enough room on the disk.")])
                XCTAssertEqual(visible(disk), ["filler"])
                XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: a)[.size] as? Int, 2 << 20)
                XCTAssertEqual(doc.fileURL?.path, a)
                XCTAssertTrue(doc.isDirty)
                XCTAssertTrue(doc.text.hasPrefix("edit "))
            }
            assertQuiet()
        }
    }

    /// ⌘S while the file is on its way: the saved text is at the new place, and nothing is at the old one.
    func testSavedDuringTheMove() throws {
        try onAnotherDisk { disk in
            let a = try file("a.txt", "1"), doc = try open(a)
            try replaceText(of: doc, "2")
            var times = 0
            app.relocator.willRename = { [unowned self] in // the copy of "1" is ready
                times += 1
                if times == 1 { XCTAssertNil(app.saveFiles([doc]).first?.failure.reason) }
            }
            XCTAssertEqual(move(a, to: disk), [])
            XCTAssertEqual(times, 2, "copied again")
            XCTAssertEqual([read(a), read(disk + "/a.txt")], [nil, "2"])
            XCTAssertFalse(doc.isDirty)
            assertQuiet()
        }
    }

    /// Another program writes the file all the time.
    func testFileThatKeepsChanging() throws {
        try onAnotherDisk { disk in
            let a = try file("a.txt", "1")
            var times = 0
            app.relocator.willRename = { [unowned self] in
                times += 1
                _ = try? file("a.txt", "changed \(times)")
            }
            XCTAssertEqual(move(a, to: disk).count, 1)
            XCTAssertEqual(times, 3)
            XCTAssertEqual(read(a), "changed 3")
            XCTAssertEqual(visible(disk), [])
        }
    }

    /// FR-59: typing goes on, and "Stop" works in the middle of a file.
    func testStop() throws {
        try onAnotherDisk(size: "40m") { disk in
            let big = try file("big.txt", String(repeating: "0123456789abcdef", count: 1 << 20)), small = try file("a.txt"), last = try file("z.txt")
            app.fileClipboard = FileClipboard(paths: [small, big, last], isCut: true)
            app.paste(into: disk, from: wc)
            let transfer = try XCTUnwrap(app.transfer)
            let reached = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
            var isFirst = true // on the queue that copies
            transfer.control.onProgress = {
                guard isFirst, transfer.control.copiedBytes > 1 << 19 else { return }
                isFirst = false
                reached.signal()
                goOn.wait()
            }
            var isReached = false
            waitUntil("the middle of the file") {
                isReached = isReached || reached.wait(timeout: .now()) == .success
                return isReached
            }
            XCTAssertFalse(names(disk).filter { $0.hasPrefix(".znotes") }.isEmpty)
            var reason: String??
            app.relocator.rename(last, to: "y.txt") { reason = .some($0) }
            XCTAssertNotNil(reason ?? nil, "nothing is renamed meanwhile")
            showRoot()
            select(last)
            app.fileClipboard = FileClipboard(paths: [last], isCut: false)
            XCTAssertEqual(wc.editorToolbar.state(of: "paste")?.enabled, false, "one at a time")
            waitUntil("the panel") { NSApp.windows.contains { $0 is TransferPanel && $0.isVisible } }
            XCTAssertFalse(NSApp.windows.contains { $0 is TransferPanel && $0.isKeyWindow })
            transfer.stop()
            goOn.signal()
            waitUntil("the end") { app.transfer == nil }
            XCTAssertEqual(transfer.failures, [])
            XCTAssertEqual(visible(disk), ["a.txt"], "what is done stays")
            XCTAssertEqual(names(disk).filter { $0.hasPrefix(".znotes") }, [])
            XCTAssertEqual([exists(small), exists(big), exists(last)], [false, true, true])
            XCTAssertFalse(NSApp.windows.contains { $0 is TransferPanel && $0.isVisible })
        }
    }

    // MARK: Dropping on a folder

    /// Drags the selected rows over a row (nil: the empty space) of a tree, as AppKit asks its destination.
    private func drag(over path: String?, of target: FolderTree? = nil, _ change: (TestDrag) -> Void = { _ in }) -> (NSDragOperation, TestDrag) {
        let target = target ?? tree, drag = TestDrag(tree)
        target.view.window?.layoutIfNeeded()
        drag.hover(target, path)
        change(drag)
        _ = target.outline.draggingEntered(drag)
        return (target.outline.draggingUpdated(drag), drag)
    }

    /// Drops the selected rows and waits for what follows. False: the tree does not take them.
    @discardableResult
    private func drop(on path: String?, of target: FolderTree? = nil, line: UInt = #line, _ change: (TestDrag) -> Void = { _ in }) -> Bool {
        let target = target ?? tree, (operation, drag) = drag(over: path, of: target, change)
        guard operation == .move, target.outline.prepareForDragOperation(drag), target.outline.performDragOperation(drag) else {
            target.outline.draggingExited(drag)
            return false
        }
        target.outline.concludeDragOperation(drag)
        pause(0.05) // the question, and its answer
        waitUntil("the end", line: line) { app.canStartTransfer }
        app.sessionQueue.sync {}
        XCTAssertFalse(exists(journal), "the journal", line: line)
        return true
    }

    private var moveQuestions: Int { Alerts.shown.filter { $0 == "moveFiles" }.count }

    private func answerMove(_ button: String) { setenv("ZNOTES_TEST_ALERT_ANSWER", "transferFailed=first,moveFiles=\(button)", 1) }

    /// AC-30, FR-48: one question for all the files; "Cancel" leaves everything, "Move" moves.
    func testDroppedFilesAreMovedAfterOneQuestion() throws {
        let files = try ["a.txt", "b.txt", "c.txt"].map { try file($0, $0) }
        showRoot()
        select(files[0], files[1], files[2])
        let before = moveQuestions
        answerMove("second")
        XCTAssertTrue(drop(on: x))
        XCTAssertEqual(moveQuestions, before + 1)
        XCTAssertEqual(visible(x), [])
        XCTAssertTrue(files.allSatisfy(exists))
        answerMove("first")
        XCTAssertTrue(drop(on: x))
        XCTAssertEqual(moveQuestions, before + 2)
        XCTAssertEqual(visible(x), ["a.txt", "b.txt", "c.txt"])
        XCTAssertFalse(files.contains(where: exists))
        waitUntil("the tree") { tree.testRow(files[0]) == nil }
    }

    /// FR-48: the names and the folder; a long list is shortened; ↩ moves and Esc cancels.
    func testTextOfTheQuestion() throws {
        let one = MoveQuestion.alert([root + "/a.txt"], to: x)
        XCTAssertTrue(one.messageText.contains("a.txt") && one.messageText.contains("x"), one.messageText)
        XCTAssertTrue(one.informativeText.hasSuffix((x as NSString).abbreviatingWithTildeInPath))
        XCTAssertEqual(one.buttons.map(\.keyEquivalent), ["\r", "\u{1b}"])
        let many = MoveQuestion.alert((1...14).map { root + "/f\($0).txt" }, to: x)
        XCTAssertTrue(many.messageText.contains("14"), many.messageText)
        let lines = many.informativeText.components(separatedBy: "\n")
        XCTAssertTrue(lines.contains("f10.txt"))
        XCTAssertFalse(lines.contains("f11.txt"))
        XCTAssertTrue(lines.contains(L("И ещё файлов: \(4)", "More files: \(4)")))
    }

    /// The sheet itself, answered by its buttons. Until then nothing moves and nothing else starts.
    func testSheetOfADrop() throws {
        let a = try file("a.txt")
        showRoot()
        select(a)
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        app.fileClipboard = FileClipboard(paths: [a], isCut: false)
        for button in [1, 0] {
            let (operation, drag) = drag(over: x)
            XCTAssertEqual(operation, .move)
            XCTAssertTrue(tree.outline.performDragOperation(drag))
            waitUntil("the question") { wc.window?.attachedSheet != nil }
            XCTAssertFalse(app.canStartTransfer)
            XCTAssertEqual(self.drag(over: x).0, [], "no second drop")
            XCTAssertTrue(exists(a))
            XCTAssertTrue(Alerts.click(button))
            waitUntil("answered") { wc.window?.attachedSheet == nil && app.canStartTransfer }
            XCTAssertEqual(exists(a), button == 1)
        }
        XCTAssertEqual(visible(x), ["a.txt"])
        XCTAssertEqual(app.fileClipboard.paths, [x + "/a.txt"], "what was copied is where the file is now")
    }

    /// A tab with unsaved changes follows its file, and no other question is asked about it.
    func testDroppedOpenFileKeepsItsTabAndEdits() throws {
        let a = try file("a.txt", "1"), to = x + "/a.txt", doc = try open(a)
        try replaceText(of: doc, "2")
        showRoot()
        select(a)
        XCTAssertTrue(drop(on: x))
        XCTAssertEqual([read(a), read(to), doc.text], [nil, "1", "2"])
        XCTAssertEqual(doc.fileURL?.path, to)
        XCTAssertTrue(doc.isDirty)
        assertQuiet()
        save(doc)
        XCTAssertEqual([read(a), read(to)], [nil, "2"])
    }

    /// AC-31, and what else is not taken.
    func testWhatTheTreeDoesNotTake() throws {
        let a = try file("a.txt"), d = try folder("d"), link = root + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: d)
        showRoot()
        let before = moveQuestions
        for paths in [[d], [link], [a, d], [a, link]] {
            waitUntil("the rows") { paths.allSatisfy { tree.testRow($0) != nil } }
            tree.outline.selectRowIndexes(IndexSet(paths.compactMap { tree.testRow($0) }), byExtendingSelection: false)
            XCTAssertFalse(drop(on: x), "\(paths)")
        }
        select(a)
        XCTAssertFalse(drop(on: x) { $0.draggingSource = nil }, "from Finder or another znotes")
        XCTAssertFalse(drop(on: x) { $0.draggingSourceOperationMask = .copy }, "⌥ asks for a copy")
        XCTAssertFalse(drop(on: a), "a file")
        XCTAssertFalse(drop(on: nil), "the empty space")
        XCTAssertEqual(moveQuestions, before)
        XCTAssertEqual(visible(root), ["a.txt", "d", "link", "x"])
        XCTAssertEqual(visible(d) + visible(x), [])
    }

    /// FR-49: into the folder they are in — nothing, not even a question.
    func testDropIntoTheSameFolder() throws {
        let a = try file("x/a.txt")
        try FileManager.default.createSymbolicLink(atPath: root + "/to-x", withDestinationPath: x)
        showRoot()
        tree.reveal(x, expandsLast: true)
        select(a)
        let before = moveQuestions
        for folder in [x, root + "/to-x"] {
            XCTAssertTrue(drop(on: folder))
            XCTAssertEqual(read(a), "text")
        }
        XCTAssertEqual(moveQuestions, before)
    }

    /// The files come from the tree of another window.
    func testDropInAnotherWindow() throws {
        let a = try file("a.txt")
        showRoot()
        app.newWindow(nil)
        let second = app.windowControllers[1]
        EditorToolbarTests.keepAlive.append(second)
        second.window?.setFrame(NSRect(x: 200, y: 100, width: 900, height: 500), display: true)
        if !second.treeSplit.isPanelShown { second.toggleTree(nil) }
        let other = try XCTUnwrap(second.folderTree)
        other.reveal(root, expandsLast: true)
        waitUntil("the other tree") { other.testRow(x) != nil && !other.model.isRevealing }
        select(a)
        XCTAssertTrue(drop(on: x, of: other))
        XCTAssertEqual(visible(x), ["a.txt"])
    }

    /// FR-49: a collapsed folder under the pointer takes the drop. Opening it after a while is the outline's own work,
    /// which follows the real pointer: it is in the checks by hand (README).
    func testCollapsedFolderTakesTheDrag() throws {
        let a = try file("a.txt")
        showRoot()
        select(a)
        XCTAssertFalse(tree.model.isExpanded(x))
        let (operation, drag) = drag(over: x)
        XCTAssertEqual(operation, .move)
        XCTAssertTrue(tree.outline.isExpandable(tree.outline.item(atRow: try XCTUnwrap(tree.testRow(x)))))
        tree.outline.draggingExited(drag)
        XCTAssertTrue(exists(a))
    }

    // MARK: Found by the review of "Paste"

    /// One disk does not tell `a.txt` from `A.txt`: "Replace" for all must not throw away what this command has brought.
    func testReplaceForAllDoesNotCareAboutTheCase() throws {
        let one = try folder("one"), two = try folder("two")
        let files = [try file(one + "/a.txt", "one"), try file(two + "/A.txt", "two")]
        try file("x/a.txt", "old")
        var n = 0
        FileTransfer.answer = { _ in
            n += 1
            return n == 1 ? (.replace, true) : (.rename, false)
        }
        XCTAssertEqual(paste(files, cut: true), [])
        XCTAssertEqual(n, 2)
        XCTAssertEqual([read(x + "/a.txt"), read(x + "/A 2.txt"), read(trash + "/a.txt")], ["one", "two", "old"])
    }

    /// An operation that is refused at once does not leave those behind it waiting forever.
    func testQueueGoesOnAfterARefusal() throws {
        for isTransfer in [true, false] {
            let a = try file("a.txt"), b = try file("b.txt")
            var first = false, refused: String?, last: String??
            if isTransfer {
                app.relocator.transfer(FileJob(from: a, to: x + "/a.txt", isCopy: false), CopyControl()) { _ in first = true }
            } else {
                app.relocator.rename(a, to: "c.txt") { _ in first = true }
            }
            app.relocator.rename(root + "/gone", to: "y") { refused = $0 }
            app.relocator.rename(b, to: "d.txt") { last = .some($0) }
            waitUntil("all of them") { first && refused != nil && last != nil }
            XCTAssertFalse(app.relocator.isBusy)
            XCTAssertTrue(exists(root + "/d.txt"))
            app.sessionQueue.sync {}
            for path in [x + "/a.txt", root + "/c.txt", root + "/d.txt"] { unlink(path) }
        }
    }

    // MARK: Commands in the tree

    /// From AC-31.
    func testCommandsForFoldersAndMixedSelection() throws {
        let a = try file("a.txt"), b = try file("b.txt"), dir = try folder("dir")
        try FileManager.default.createSymbolicLink(atPath: root + "/dirlink", withDestinationPath: dir)
        let cut = L("Вырезать", "Cut"), copy = L("Копировать", "Copy"), paste = L("Вставить", "Paste")
        func commands() -> [String] { menu().filter { [cut, copy, paste].contains($0.replacingOccurrences(of: "-", with: "")) } }
        showRoot()
        select(a, b)
        XCTAssertEqual(commands(), [cut, copy, "-" + paste])
        XCTAssertEqual(["cut", "copy", "paste"].map { wc.editorToolbar.state(of: $0)?.enabled }, [true, true, false])
        select(a, dir)
        XCTAssertEqual(commands(), ["-" + cut, "-" + copy, "-" + paste])
        XCTAssertEqual(["cut", "copy"].map { wc.editorToolbar.state(of: $0)?.enabled }, [false, false])
        for f in [dir, root + "/dirlink"] {
            select(f)
            XCTAssertEqual(commands(), ["-" + paste], f)
            tree.outline.cut(nil)
            tree.outline.copy(nil)
            XCTAssertEqual(app.fileClipboard.paths, [])
        }
        let general = NSPasteboard(name: .general), before = general.changeCount
        select(a)
        tree.outline.cut(nil)
        XCTAssertEqual(general.changeCount, before, "the clipboard of macOS is not touched")
        XCTAssertEqual(isPale(a), true)
        XCTAssertEqual(isPale(b), false)
        XCTAssertEqual(commands(), [cut, copy, paste])
        select(b)
        tree.outline.copy(nil)
        XCTAssertEqual(isPale(a), false, "the files that were cut are forgotten")
        select(dir)
        XCTAssertEqual(commands(), [paste])
        // Into the folder of a selected file.
        select(a)
        tree.outline.paste(nil)
        waitUntil("the copy") { app.transfer == nil && names(root).count == 6 }
    }

    /// The buttons follow the selection and the end of the pasting by themselves.
    func testButtonsOfTheToolbar() throws {
        let a = try file("a.txt")
        func shown() -> [Bool?] { ["cut", "copy", "paste"].map { wc.editorToolbar.button($0)?.isEnabled } }
        showRoot()
        select(x)
        waitUntil("a folder") { shown() == [false, false, false] }
        select(a)
        waitUntil("a file") { shown() == [true, true, false] }
        app.fileClipboard = FileClipboard(paths: [a], isCut: true)
        waitUntil("cut") { shown() == [true, true, true] }
        select(x)
        tree.outline.paste(nil)
        waitUntil("pasted") { app.transfer == nil && shown() == [false, false, false] }
    }

    private func isPale(_ path: String) -> Bool? {
        guard let row = tree.testRow(path), let cell = tree.outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? TreeEntryView else { return nil }
        return cell.accessibilityLabel()?.contains(L("вырезан", "cut"))
    }

    /// A cut file that was renamed is still the one to be moved.
    func testCutFileIsRenamed() throws {
        let a = try file("a.txt")
        app.fileClipboard = FileClipboard(paths: [a], isCut: true)
        var isDone = false
        app.relocator.rename(a, to: "b.txt") { _ in isDone = true }
        waitUntil("renamed") { isDone }
        XCTAssertEqual(app.fileClipboard.paths, [root + "/b.txt"])
    }

    /// The real sheet: the answers, and the question about the next file after it.
    func testSheet() throws {
        FileTransfer.answer = nil
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        let files = try ["a.txt", "b.txt", "c.txt"].map { try file($0, "new") }
        for f in files { try file("x/" + FilePath.name(f), "old") }
        let doc = try open(x + "/b.txt")
        app.fileClipboard = FileClipboard(paths: files, isCut: false)
        app.paste(into: x, from: wc)
        for (i, button) in [1, 2, 0].enumerated() {
            waitUntil("question \(i)") { wc.window?.attachedSheet != nil }
            let sheet = wc.window?.attachedSheet
            XCTAssertTrue(Alerts.click(button))
            waitUntil("closed \(i)") { wc.window?.attachedSheet !== sheet }
        }
        waitUntil("the end") { app.transfer == nil }
        XCTAssertEqual(["a.txt", "b.txt", "c.txt", "c 2.txt"].map { read(x + "/" + $0) }, ["old", "new", "old", "new"])
        XCTAssertNil(doc.fileURL, "b.txt was replaced")
        XCTAssertNil(wc.window?.attachedSheet, "nothing has failed")
    }
}
