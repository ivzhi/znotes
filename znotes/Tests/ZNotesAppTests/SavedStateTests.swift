import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// A tab is unsaved only while it differs from its file.
final class SavedStateTests: XCTestCase {
    private var support: URL!
    private var folder: URL!
    private var app: AppController!
    private var wc: MainWindowController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-saved-\(UUID().uuidString)")
        folder = support.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        app = AppController()
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        EditorToolbarTests.keepAlive.append(contentsOf: [app!, wc!])
    }

    override func tearDown() {
        for doc in app.allDocuments { doc.isDirty = false }
        app.windowControllers.forEach { $0.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    // MARK: Helpers

    private func open(_ data: Data, _ name: String = "a.txt", watched: Bool = false) throws -> Document {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        let doc = try app.readDocument(url)
        doc.undoManager.groupsByEvent = false
        wc.addDocument(doc)
        if watched { app.watch(doc) }
        return doc
    }

    private func open(_ text: String, watched: Bool = false) throws -> Document { try open(Data(text.utf8), watched: watched) }

    private func replace(_ range: NSRange, _ text: String, in doc: Document) {
        doc.undoManager.beginUndoGrouping()
        doc.editor!.textView.insertText(text, replacementRange: range)
        doc.undoManager.endUndoGrouping()
        doc.editor!.textView.breakUndoCoalescing()
    }

    private func type(_ text: String, in doc: Document) { replace(NSRange(location: 0, length: 0), text, in: doc) }

    private func save(_ doc: Document) {
        var result: Bool?
        app.save(doc, in: wc) { result = $0 }
        waitUntil("saved") { result != nil }
        XCTAssertEqual(result, true)
    }

    private func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { pause(0.02) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func menu(_ action: (Any?) -> Void, _ encoding: TextEncoding) {
        let item = NSMenuItem()
        item.tag = TextEncoding.allCases.firstIndex(of: encoding)!
        action(item)
    }

    private func onDisk(_ doc: Document) throws -> String { try String(contentsOf: doc.fileURL!, encoding: .utf8) }

    /// The document, its tab and the title say the same. The tree: `FolderTreeTests.testMarkerFollowsUndo`.
    private func check(_ doc: Document, unsaved: Bool, _ what: String = "", line: UInt = #line) {
        XCTAssertEqual(doc.isDirty, unsaved, what, line: line)
        XCTAssertEqual(doc.asksToSaveOnClose, unsaved, what, line: line)
        XCTAssertEqual(doc.hasUnsavedFile, unsaved, what, line: line)
        let i = wc.index(of: doc)!
        XCTAssertEqual(wc.tabBar.items[i].isDirty, unsaved, "tab \(what)", line: line)
        if doc === wc.activeDocument { XCTAssertEqual(wc.window?.isDocumentEdited, unsaved, "title \(what)", line: line) }
    }

    // MARK: Text

    func testUndoingEverythingMakesTheTabSaved() throws {
        let doc = try open("on disk")
        type("one ", in: doc)
        type("two ", in: doc)
        check(doc, unsaved: true)
        doc.undoManager.undo()
        check(doc, unsaved: true, "one edit is left")
        doc.undoManager.undo()
        XCTAssertEqual(doc.text, "on disk")
        check(doc, unsaved: false)
        doc.undoManager.redo()
        check(doc, unsaved: true, "redo")
        doc.undoManager.undo()
        let shown = Alerts.shown.count
        wc.requestCloseTab(at: wc.index(of: doc)!)
        XCTAssertNil(wc.index(of: doc))
        XCTAssertEqual(Alerts.shown.count, shown, "closed without a question")
    }

    func testTextTypedBackOrBroughtBackByACommand() throws {
        let doc = try open("b\na\n"), view = doc.editor!.textView
        replace(NSRange(location: 0, length: 1), "x", in: doc)
        check(doc, unsaved: true)
        replace(NSRange(location: 0, length: 1), "b", in: doc)
        check(doc, unsaved: false, "typed")
        for expected in [true, false] {
            view.apply([TextEdit(NSRange(location: 0, length: 4), expected ? "a\nb\n" : "b\na\n")])
            check(doc, unsaved: expected, "command")
        }
        // Several edits at once, and the undo of all of them.
        view.apply([TextEdit(NSRange(location: 0, length: 0), "1"), TextEdit(NSRange(location: 2, length: 1), "22"),
                    TextEdit(NSRange(location: 4, length: 0), "3")])
        check(doc, unsaved: true)
        view.apply([TextEdit(NSRange(location: 0, length: 1), ""), TextEdit(NSRange(location: 3, length: 2), "a"),
                    TextEdit(NSRange(location: 6, length: 1), "")])
        XCTAssertEqual(doc.text, "b\na\n")
        check(doc, unsaved: false, "several edits")
    }

    func testSavingMovesThePointOfReference() throws {
        let doc = try open("on disk")
        type("new ", in: doc)
        save(doc)
        check(doc, unsaved: false)
        doc.undoManager.undo()
        XCTAssertEqual(doc.text, "on disk")
        check(doc, unsaved: true, "undo past the save")
        doc.undoManager.redo()
        check(doc, unsaved: false, "redo back to it")
        doc.undoManager.undo()
        save(doc)
        XCTAssertEqual(try onDisk(doc), "on disk")
        check(doc, unsaved: false)
        doc.undoManager.redo()
        check(doc, unsaved: true)
    }

    func testReloadingMovesThePointOfReference() throws {
        let doc = try open("old")
        type("edit ", in: doc)
        try Data("new".utf8).write(to: doc.fileURL!)
        app.reload(doc, in: wc, encoding: nil, confirm: false)
        check(doc, unsaved: false)
        replace(NSRange(location: 0, length: 3), "old", in: doc)
        check(doc, unsaved: true)
        doc.undoManager.undo()
        check(doc, unsaved: false)
    }

    // MARK: What else ⌘S writes

    func testLineBreaksAreCompared() throws {
        let doc = try open("a\r\nb\n")
        for ending in [LineEnding.lf, .crlf, .cr] {
            let done = expectation(description: "converted")
            doc.undoManager.beginUndoGrouping()
            MainActor.assumeIsolated { _ = doc.editor!.convertLineEndings(to: ending) { done.fulfill() } }
            wait(for: [done], timeout: 10)
            doc.undoManager.endUndoGrouping()
            check(doc, unsaved: true, "\(ending)")
            doc.undoManager.undo()
            XCTAssertEqual(doc.text, "a\r\nb\n")
            check(doc, unsaved: false, "\(ending) undone")
        }
    }

    func testEncodingAndBOMAreCompared() throws {
        for (i, bom) in [false, true].enumerated() {
            let doc = try open(Data((bom ? TextEncoding.utf8.bom! : []) + Array("текст".utf8)), "\(i).txt")
            XCTAssertEqual(doc.hasBOM, bom)
            for other in [TextEncoding.windows1251, .utf16LE] {
                menu(wc.convertEncoding, other)
                check(doc, unsaved: true, "\(other)")
                type("x", in: doc)
                doc.undoManager.undo()
                check(doc, unsaved: true, "\(other), the text is the old one")
                menu(wc.convertEncoding, .utf8)
                check(doc, unsaved: false, "\(other) and back")
                XCTAssertEqual(doc.hasBOM, bom, "\(other)")
            }
            wc.toggleBOM(nil)
            check(doc, unsaved: true, "BOM")
            wc.toggleBOM(nil)
            check(doc, unsaved: false, "BOM and back")
            type("x", in: doc)
            menu(wc.convertEncoding, .koi8r)
            menu(wc.convertEncoding, .utf8)
            check(doc, unsaved: true, "the text is another one")
        }
    }

    // MARK: The file on disk

    func testVanishedFileStaysUnsavedAfterUndo() throws {
        let doc = try open("text", watched: true), away = support.appendingPathComponent("away")
        type("edit ", in: doc)
        try FileManager.default.moveItem(at: doc.fileURL!, to: away)
        waitUntil("noticed") { doc.vanished != nil }
        doc.undoManager.undo()
        XCTAssertEqual(doc.text, "text")
        check(doc, unsaved: true)
        doc.undoManager.redo()
        doc.undoManager.undo()
        check(doc, unsaved: true)
        // The same file is back, and the edits made before it vanished are undone.
        try FileManager.default.moveItem(at: away, to: doc.fileURL!)
        waitUntil("linked") { doc.vanished == nil }
        check(doc, unsaved: false)
    }

    /// The question about another version was answered with "Keep Mine": the old text is not the one of the file any more.
    func testKeptVersionStaysUnsavedAfterUndo() throws {
        setenv("ZNOTES_TEST_ALERT_ANSWER", "changedOnDisk=first", 1)
        let doc = try open("old")
        type("edit ", in: doc)
        try Data("their version".utf8).write(to: doc.fileURL!)
        let shown = Alerts.shown.count
        app.checkDisk(doc, in: wc)
        waitUntil("asked") { Alerts.shown.count == shown + 1 && doc.fingerprint == FileFingerprint.of(doc.fileURL!) }
        doc.undoManager.undo()
        XCTAssertEqual(doc.text, "old")
        check(doc, unsaved: true)
        XCTAssertEqual(try onDisk(doc), "their version")
    }

    /// Nobody has asked yet: the tab is like any unchanged one with a new version on disk.
    func testNewVersionOnDiskIsNotLostAfterUndo() throws {
        let doc = try open("old")
        type("edit ", in: doc)
        try Data("their version".utf8).write(to: doc.fileURL!)
        doc.undoManager.undo()
        check(doc, unsaved: false)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "overwrite=second", 1)
        var result: Bool?
        app.save(doc, in: wc) { result = $0 }
        waitUntil("answered") { result != nil }
        XCTAssertEqual(result, false, "⌘S asks before it replaces the new version")
        XCTAssertEqual(try onDisk(doc), "their version")
        // A closed tab without edits follows its file.
        wc.requestCloseTab(at: wc.index(of: doc)!)
        app.reopenClosedTab(in: wc)
        XCTAssertEqual(doc.text, "their version")
        check(doc, unsaved: false)
    }

    // MARK: Saved content is not known

    func testRestoredEditsStayUnsaved() throws {
        let url = folder.appendingPathComponent("a.txt")
        try Data("text".utf8).write(to: url)
        let doc = Document(text: "edit text", fileURL: url, isDirty: true)
        doc.fingerprint = FileFingerprint.of(url)
        doc.undoManager.groupsByEvent = false
        wc.addDocument(doc)
        type("x", in: doc)
        doc.undoManager.undo()
        check(doc, unsaved: true)
        replace(NSRange(location: 0, length: 5), "", in: doc)
        XCTAssertEqual(doc.text, "text")
        check(doc, unsaved: true)
        save(doc)
        type("x", in: doc)
        doc.undoManager.undo()
        check(doc, unsaved: false, "known since it was saved")
    }

    func testUnreadFileStaysUnsavedAfterUndo() throws {
        let doc = Document(fileURL: folder.appendingPathComponent("a.txt"))
        doc.needsLoadFromDisk = true
        doc.loadFailed = true
        doc.undoManager.groupsByEvent = false
        wc.addDocument(doc)
        type("x", in: doc)
        doc.undoManager.undo()
        XCTAssertTrue(doc.isDirty)
    }

    func testUntitledTabIsAsBefore() throws {
        let doc = app.makeUntitledDocument(text: "given")
        doc.undoManager.groupsByEvent = false
        wc.addDocument(doc)
        XCTAssertFalse(doc.asksToSaveOnClose)
        type("x", in: doc)
        doc.undoManager.undo()
        XCTAssertTrue(doc.isDirty)
        XCTAssertTrue(doc.asksToSaveOnClose)
    }
}
