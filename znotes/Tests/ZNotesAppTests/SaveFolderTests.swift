import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Where a tab without a file is offered to be saved: the folder the user worked with last in the tree.
final class SaveFolderTests: XCTestCase {
    private var support: URL!
    private var root: String!
    private var app: AppController!
    private var wc: MainWindowController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        // As in FolderTreeTests: "!" keeps the name on the first page of the temporary folder.
        support = FileManager.default.temporaryDirectory.appendingPathComponent("!znotes-save-\(UUID().uuidString.prefix(8))")
        let files = support.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        root = files.standardizedFileURL.path
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        wc = window()
        try FileManager.default.createDirectory(atPath: root + "/a/b", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/c", withIntermediateDirectories: true)
        for name in ["top.txt", "a/x.txt", "a/b/y.txt", "c/z.txt"] { try Data("text".utf8).write(to: URL(fileURLWithPath: root + "/" + name)) }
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
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    // MARK: Helpers

    private func window() -> MainWindowController {
        let w = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 900, height: 500))
        EditorToolbarTests.keepAlive.append(contentsOf: [app!, w])
        w.addDocument(app.makeUntitledDocument())
        w.showWindow(nil)
        w.rootView.layoutSubtreeIfNeeded()
        return w
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func row(_ name: String, in w: MainWindowController? = nil) -> Int? {
        let tree = (w ?? wc!).folderTree!, key = name.isEmpty ? root! : root + "/" + name
        return (0..<tree.outline.numberOfRows).first { tree.node(at: $0)?.key == key }
    }

    private func showRoot(in w: MainWindowController? = nil) {
        let w = w ?? wc!
        w.toggleTree(nil)
        w.folderTree!.reveal(root, expandsLast: true)
        waitUntil("the folder") { row("top.txt", in: w) != nil }
    }

    /// As the triangle does: the row is not selected.
    private func expand(_ name: String, awaiting child: String, in w: MainWindowController? = nil) {
        let outline = (w ?? wc!).folderTree!.outline
        outline.expandItem(outline.item(atRow: row(name, in: w)!))
        waitUntil(child) { row(child, in: w) != nil }
    }

    private func collapse(_ name: String) {
        let outline = wc.folderTree!.outline
        outline.collapseItem(outline.item(atRow: row(name)!))
    }

    private func select(_ names: String...) {
        let rows = IndexSet(names.map { row($0)! })
        wc.folderTree!.outline.selectRowIndexes(rows, byExtendingSelection: false)
    }

    /// The folder the save panel is asked to start in; nil: the choice is left to macOS.
    private func folderOffered(in w: MainWindowController? = nil, saveAs: Bool = false) -> String? {
        let w = w ?? wc!
        var asked: [String?] = []
        app.chooseSavePlace = { _, folder, _, _, done in
            asked.append(folder?.standardizedFileURL.path)
            done(nil)
        }
        app.save(w.activeDocument!, in: w, saveAs: saveAs)
        XCTAssertEqual(asked.count, 1)
        return asked.first ?? nil
    }

    // MARK: Tests

    func testExpandedFolderIsOffered() {
        showRoot()
        XCTAssertEqual(folderOffered(), root, "the tree went there")
        expand("a", awaiting: "a/x.txt")
        wc.newDocument(nil)
        XCTAssertEqual(folderOffered(), root + "/a")
        XCTAssertEqual(folderOffered(saveAs: true), root + "/a")
    }

    func testSelection() {
        showRoot()
        expand("a", awaiting: "a/x.txt")
        expand("c", awaiting: "c/z.txt")
        select("a/x.txt")
        XCTAssertEqual(folderOffered(), root + "/a")
        select("a/b")
        XCTAssertEqual(folderOffered(), root + "/a/b", "a selected folder, also a collapsed one")
        select("c/z.txt", "a/x.txt")
        XCTAssertEqual(folderOffered(), root + "/a/b", "rows of different folders change nothing")
        select("a", "c")
        XCTAssertEqual(folderOffered(), root)
        select("a/b", "a/x.txt")
        XCTAssertEqual(folderOffered(), root + "/a")
        wc.folderTree!.outline.deselectAll(nil)
        XCTAssertEqual(folderOffered(), root + "/a")
    }

    func testCollapse() {
        showRoot()
        expand("a", awaiting: "a/x.txt")
        expand("a/b", awaiting: "a/b/y.txt")
        XCTAssertEqual(folderOffered(), root + "/a/b")
        collapse("a/b")
        XCTAssertEqual(folderOffered(), root + "/a")

        expand("a/b", awaiting: "a/b/y.txt")
        select("a/b/y.txt")
        collapse("a")
        XCTAssertEqual(folderOffered(), root, "the current folder was inside")
        expand("a", awaiting: "a/b/y.txt")
        XCTAssertEqual(folderOffered(), root + "/a", "not the folder that is expanded again with it")

        expand("c", awaiting: "c/z.txt")
        select("c/z.txt", "top.txt")
        collapse("a")
        XCTAssertEqual(folderOffered(), root + "/c", "another folder was collapsed")
    }

    func testReveal() {
        showRoot()
        wc.folderTree!.reveal(root + "/a/x.txt")
        waitUntil("x") { row("a/x.txt") != nil }
        XCTAssertEqual(folderOffered(), root + "/a")
        expand("c", awaiting: "c/z.txt")
        wc.folderTree!.reveal(root + "/a/x.txt")
        XCTAssertEqual(folderOffered(), root + "/a", "the row was selected already")
    }

    func testRefreshAndPagesKeepTheFolder() throws {
        for i in 0..<20 { try Data().write(to: URL(fileURLWithPath: root + "/c/n\(100 + i).txt")) }
        var settings = AppSettings()
        settings.treePageSize = 10
        settings.save()
        app = AppController()
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        wc = window()
        showRoot()
        expand("c", awaiting: "c/n100.txt")
        expand("a", awaiting: "a/x.txt")
        try Data().write(to: URL(fileURLWithPath: root + "/new.txt"))
        wc.folderTree!.refresh()
        waitUntil("new") { row("new.txt") != nil }
        wc.folderTree!.turn(root + "/c", .files, to: 1)
        XCTAssertNil(row("c/n100.txt"))
        XCTAssertEqual(folderOffered(), root + "/a")
    }

    func testMacOSChooses() throws {
        XCTAssertNil(folderOffered(), "no tree yet")
        showRoot()
        expand("a", awaiting: "a/x.txt")
        wc.toggleTree(nil)
        XCTAssertNil(folderOffered(), "the tree is hidden")
        wc.toggleTree(nil)
        XCTAssertEqual(folderOffered(), root + "/a")
        try FileManager.default.removeItem(atPath: root + "/a")
        XCTAssertNil(folderOffered(), "the folder is gone")
    }

    private func rename(_ path: String, to name: String, line: UInt = #line) {
        var answer: String??
        app.relocator.rename(root + "/" + path, to: name) { answer = .some($0) }
        waitUntil("an answer", line: line) { answer != nil }
        XCTAssertEqual(answer, .some(nil), line: line)
    }

    /// In another window and in a hidden tree too.
    func testRenamedFolderIsOfferedByItsNewName() {
        let other = window()
        for w in [wc!, other] {
            showRoot(in: w)
            expand("a", awaiting: "a/x.txt", in: w)
        }
        rename("a", to: "new")
        wc.newDocument(nil)
        XCTAssertEqual(folderOffered(), root + "/new")
        XCTAssertEqual(folderOffered(in: other), root + "/new")
        // The folder above the current one.
        expand("new/b", awaiting: "new/b/y.txt")
        XCTAssertEqual(folderOffered(), root + "/new/b")
        wc.toggleTree(nil)
        rename("new", to: "a2")
        wc.toggleTree(nil)
        XCTAssertEqual(folderOffered(), root + "/a2/b")
        XCTAssertEqual(folderOffered(in: other), root + "/a2")
        rename("c", to: "a3")
        XCTAssertEqual(folderOffered(), root + "/a2/b", "another folder was renamed")
    }

    /// By the field in the row; the user has gone to the text meanwhile.
    func testFolderRenamedInItsRow() throws {
        showRoot()
        expand("a", awaiting: "a/x.txt")
        for (old, new, leaves) in [("a", "new", false), ("new", "last", true)] {
            select(old)
            let tree = wc.folderTree!
            tree.startRenaming()
            let field = try XCTUnwrap(tree.rename)
            field.field.currentEditor()?.selectAll(nil)
            field.field.currentEditor()?.insertText(new)
            if leaves { wc.focusText() } else { field.testCommit(new) }
            waitUntil(new) { tree.rename == nil && FileManager.default.fileExists(atPath: root + "/" + new) }
            wc.newDocument(nil)
            XCTAssertEqual(folderOffered(), root + "/" + new)
        }
    }

    /// The tree goes to a collapsed folder through a link, the folder is renamed where it really is.
    func testCurrentFolderBehindALink() throws {
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/a")
        showRoot()
        expand("link", awaiting: "link/x.txt")
        select("link/b")
        XCTAssertEqual(folderOffered(), root + "/link/b")
        rename("a/b", to: "deep")
        XCTAssertEqual(folderOffered(), root + "/link/deep")
    }

    func testFileKeepsItsFolder() {
        showRoot()
        app.open([URL(fileURLWithPath: root + "/c/z.txt")], in: wc)
        expand("a", awaiting: "a/x.txt")
        XCTAssertEqual(folderOffered(saveAs: true), root + "/c")
    }

    func testEachWindowHasItsFolder() {
        let other = window()
        showRoot()
        showRoot(in: other)
        expand("a", awaiting: "a/x.txt")
        expand("c", awaiting: "c/z.txt", in: other)
        XCTAssertEqual(folderOffered(), root + "/a")
        XCTAssertEqual(folderOffered(in: other), root + "/c")
    }

    func testSaveAskedOnClosingTheTab() {
        showRoot()
        expand("a", awaiting: "a/x.txt")
        wc.activeDocument!.editor!.textView.insertText("text", replacementRange: NSRange(location: NSNotFound, length: 0))
        var asked: [String?] = []
        app.chooseSavePlace = { _, folder, _, _, done in
            asked.append(folder?.standardizedFileURL.path)
            done(nil)
        }
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        wc.closeTab(nil)
        waitUntil("asked") { !asked.isEmpty }
        XCTAssertEqual(asked, [root + "/a"])
    }
}
