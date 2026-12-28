import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// A restored tab whose file could not be read: nothing is saved over the file until the tab has read it.
final class UnreadFileTests: XCTestCase {
    private var support: URL!
    private var file: URL!
    private var app: AppController!
    private var wc: MainWindowController!
    private let original = "первая\nвторая\n"

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-unread-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        file = support.appendingPathComponent("file.txt")
        try Data(original.utf8).write(to: file)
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

    private func access(_ allowed: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: allowed ? 0o644 : 0], ofItemAtPath: file.path)
    }

    private var onDisk: String? { try? String(contentsOf: file, encoding: .utf8) }

    /// The tab as `restoreDocument` makes it, shown while its file cannot be read.
    private func unreadTab() throws -> Document {
        try access(false)
        let doc = Document(fileURL: file)
        doc.needsLoadFromDisk = true
        doc.restoredSelection = NSRange(location: 7, length: 0)
        wc.addDocument(doc)
        XCTAssertTrue(doc.needsLoadFromDisk)
        return doc
    }

    private func type(_ text: String, in doc: Document) throws {
        try XCTUnwrap(doc.editor).textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(doc.isDirty)
    }

    private func save(_ doc: Document) -> Bool? {
        var result: Bool?
        app.save(doc, in: wc) { result = $0 }
        return result
    }

    /// Not an expectation with a predicate: after all the other tests of the bundle it does not see the change.
    private func waitUntilRead(_ doc: Document, line: UInt = #line) {
        let end = Date().addingTimeInterval(10)
        while doc.text != original, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(doc.text, original, line: line)
    }

    func testCleanTabReadsInsteadOfSaving() throws {
        let doc = try unreadTab()
        XCTAssertEqual(save(doc), false)
        try access(true)
        XCTAssertEqual(onDisk, original)
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(doc.text, original)
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(doc.selection.location, 7, "the caret of the session")
        XCTAssertEqual(onDisk, original)
        // From here on saving is as usual.
        try type("новая ", in: doc)
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(onDisk, "первая\nновая вторая\n")
    }

    func testTypedTextMovesToItsOwnTab() throws {
        let doc = try unreadTab()
        try type("набрано", in: doc)
        XCTAssertEqual(save(doc), false)
        XCTAssertEqual(doc.text, "набрано")
        try access(true)
        XCTAssertEqual(onDisk, original)
        wc.activate(0)
        XCTAssertEqual(doc.text, "набрано", "showing the tab does not replace the text")
        XCTAssertEqual(save(doc), false, "the typed text has no file yet")
        XCTAssertEqual(wc.documents.map(\.text), [original, "набрано"])
        XCTAssertEqual(wc.documents.map(\.isDirty), [false, true])
        XCTAssertTrue(wc.documents[1].isUntitled)
        XCTAssertTrue(wc.noticeBar.text.contains(wc.documents[1].displayName), wc.noticeBar.text)
        XCTAssertEqual(onDisk, original)
    }

    /// The new tab is as the user set up the old one.
    func testMovedTextKeepsTheSettingsOfTheTab() throws {
        let swift = support.appendingPathComponent("code.swift")
        try FileManager.default.moveItem(at: file, to: swift)
        file = swift
        let doc = try unreadTab()
        try type("набрано", in: doc)
        (doc.encoding, doc.indentOverride, doc.monospaced, doc.formattedMonospaced) = (.windows1251, .spaces(2), false, true)
        doc.chooseLineEnding(.crlf)
        try access(true)
        XCTAssertEqual(save(doc), false)
        let kept = wc.documents[1]
        XCTAssertEqual(kept.encoding, .windows1251)
        XCTAssertEqual(kept.lineEnding, .crlf)
        XCTAssertTrue(kept.lineEndingChosen)
        XCTAssertEqual(kept.indentOverride, .spaces(2))
        XCTAssertFalse(kept.monospaced)
        XCTAssertTrue(kept.formattedMonospaced)
        XCTAssertEqual(kept.language?.id, "swift")
    }

    func testSaveAllAndClosingKeepTheFile() throws {
        let doc = try unreadTab()
        try type("набрано", in: doc)
        XCTAssertEqual(app.saveFiles([doc]).count, 1)
        try access(true)
        XCTAssertEqual(app.saveFiles([doc]).count, 1, "closing the window or quitting does not overwrite it")
        XCTAssertEqual(doc.text, "набрано")
        XCTAssertEqual(onDisk, original)
    }

    /// The encoding only marks the tab as changed; the line ending is for new lines and does not even do that.
    func testEncodingAndLineEndingOfAnUnreadTab() throws {
        let doc = try unreadTab()
        doc.encoding = .utf16LE
        doc.chooseLineEnding(.crlf)
        doc.isDirty = true
        try access(true)
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(doc.text, original)
        XCTAssertEqual(doc.encoding, .utf8)
        XCTAssertEqual(wc.documents.count, 1)
        XCTAssertEqual(onDisk, original)
    }

    /// Typed text goes to the disk when there is no file to lose.
    func testTypedTextIsSavedWhereTheFileIsGone() throws {
        let doc = try unreadTab()
        try type("набрано", in: doc)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(onDisk, "набрано")
        try type("!", in: doc)
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(onDisk, "набрано!")
    }

    func testTabReadsItsFileWhenAccessIsBack() throws {
        let doc = try unreadTab()
        app.watch(doc)
        try access(true)
        waitUntilRead(doc)
        XCTAssertFalse(doc.isDirty)
    }

    func testTabReadsItsFileWhenTheDiskIsBack() throws {
        let away = support.appendingPathComponent("away.txt")
        try FileManager.default.moveItem(at: file, to: away)
        let doc = Document(fileURL: file)
        doc.needsLoadFromDisk = true
        wc.addDocument(doc)
        app.watch(doc)
        XCTAssertEqual(save(doc), false)
        XCTAssertNil(onDisk, "no empty file is created")
        try FileManager.default.moveItem(at: away, to: file)
        waitUntilRead(doc)
        XCTAssertFalse(doc.isDirty)
    }
}
