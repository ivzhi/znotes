import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The file of a tab was deleted, renamed or replaced: the message, ⌘S and the way back.
final class VanishedFileTests: XCTestCase {
    private var support: URL!
    private var folder: URL!
    private var app: AppController!
    private var wc: MainWindowController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-vanished-\(UUID().uuidString)")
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

    private func open(_ name: String, _ text: String = "text", in owner: MainWindowController? = nil, watched: Bool = true) throws -> Document {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        let doc = try app.readDocument(url)
        (owner ?? wc).addDocument(doc)
        if watched { app.watch(doc) }
        return doc
    }

    private func type(_ text: String, in doc: Document) throws {
        try XCTUnwrap(doc.editor).textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func onDisk(_ doc: Document) -> String? { doc.fileURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
    private func alerts() -> Int { Alerts.shown.filter { $0 == "overwrite" || $0 == "changedOnDisk" || $0 == "error" }.count }

    /// Not an expectation with a predicate: that one looks once a second.
    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { pause(0.02) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func save(_ doc: Document) -> Bool? {
        var result: Bool?
        app.save(doc, in: wc) { result = $0 }
        let end = Date().addingTimeInterval(5)
        while result == nil, Date() < end { pause(0.02) }
        return result
    }

    // MARK: Message

    /// AC-1.
    func testDeletedFileIsReportedWithoutStoppingTheUser() throws {
        let doc = try open("a.txt")
        wc.rootView.layoutSubtreeIfNeeded()
        let content = try XCTUnwrap(wc.rootView.content).frame, focus = wc.window?.firstResponder, shown = alerts()
        XCTAssertTrue(wc.noticeBar.isHidden)
        try FileManager.default.removeItem(at: doc.fileURL!)
        waitUntil("the message") { !self.wc.noticeBar.text.isEmpty }
        wc.rootView.layoutSubtreeIfNeeded()
        XCTAssertTrue(wc.noticeBar.text.contains("a.txt"))
        XCTAssertFalse(wc.noticeBar.isHidden)
        XCTAssertNil(wc.window?.attachedSheet)
        XCTAssertEqual(alerts(), shown)
        XCTAssertTrue(wc.window?.firstResponder === focus)
        XCTAssertTrue(focus === doc.editor?.textView)
        let now = try XCTUnwrap(wc.rootView.content).frame
        XCTAssertEqual(now.minY, content.minY, "the top of the text stays")
        XCTAssertEqual(now.maxY, wc.noticeBar.frame.minY)
        XCTAssertEqual(wc.noticeBar.frame.maxY, wc.statusBar.frame.minY)
        XCTAssertTrue(doc.isDirty)

        try type("typed ", in: doc)
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(onDisk(doc), "typed text")
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(wc.noticeBar.text, "", "the file is there again")
    }

    /// AC-3, in the window that is in front.
    func testFilesDeletedTogetherMakeOneMessage() throws {
        let second = app.makeWindow(frame: NSRect(x: 120, y: 120, width: 800, height: 500))
        let docs = try ["1", "2", "3"].map { try open("\($0).txt") } + ["4", "5"].map { try open("\($0).txt", in: second) }
        var messages: [String] = []
        for bar in [wc.noticeBar, second.noticeBar] {
            let relayout = bar.onChange
            bar.onChange = { messages.append(bar.text); relayout?() }
        }
        try FileManager.default.removeItem(at: folder)
        waitUntil("the message") { !messages.isEmpty }
        pause(1)
        XCTAssertEqual(messages.count, 1, "\(messages)")
        for doc in docs { XCTAssertTrue(messages[0].contains(doc.displayName), messages[0]) }
        app.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        pause(0.7)
        XCTAssertEqual(messages.count, 1, "reported once")
        let bar = wc.noticeBar.text.isEmpty ? second.noticeBar : wc.noticeBar
        XCTAssertEqual(bar.toolTip?.split(separator: "\n").count, 5)
        bar.closeButton.performClick(nil)
        XCTAssertEqual(bar.text, "")
    }

    func testLongListIsShortened() {
        let files = { (n: Int) in (1...n).map { MissingFile(id: UUID(), name: "f\($0).txt", path: "/f\($0).txt", textIsInTab: true) } }
        XCTAssertTrue(MissingFile.message(files(10)).contains("f10.txt"))
        let long = MissingFile.message(files(14))
        XCTAssertFalse(long.contains("f11.txt"))
        XCTAssertTrue(long.contains("4"), long)
    }

    func testLongMessageStaysInsideANarrowWindow() {
        let bar = NoticeBar()
        bar.missing = (0..<10).map { MissingFile(id: UUID(), name: String(repeating: "long name ", count: 12) + "\($0)", path: "/\($0)", textIsInTab: true) }
        XCTAssertLessThan(bar.height(forWidth: 420), 90)
        XCTAssertGreaterThan(bar.height(forWidth: 420), 40)
    }

    /// Ten long names take all four lines: where the typed text went must still be visible.
    func testOtherMessageComesBeforeALongList() throws {
        let bar = NoticeBar()
        bar.missing = (0..<10).map { MissingFile(id: UUID(), name: String(repeating: "long name ", count: 12) + "\($0)", path: "/\($0)", textIsInTab: true) }
        let list = bar.text
        bar.message = "The text is in the next tab."
        XCTAssertEqual(bar.text, "The text is in the next tab.\n" + list)
        XCTAssertLessThan(bar.height(forWidth: 420), 90)
        bar.missing = []
        XCTAssertEqual(bar.text, "The text is in the next tab.")
    }

    /// The only vanished file is saved at once: the next one gets a delay of its own, not the rest of the old one.
    func testDelayStartsAnewAfterTheOnlyFileWasSaved() throws {
        let a = try open("a.txt", watched: false), b = try open("b.txt", watched: false)
        try FileManager.default.removeItem(at: a.fileURL!)
        app.checkDisk(a, in: wc)
        pause(0.3)
        XCTAssertEqual(save(a), true)
        try FileManager.default.removeItem(at: b.fileURL!)
        app.checkDisk(b, in: wc)
        let reported = Date()
        waitUntil("the message") { !self.wc.noticeBar.text.isEmpty }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(reported), AppController.vanishedFilesDelay - 0.02)
        XCTAssertFalse(wc.noticeBar.text.contains("a.txt"), wc.noticeBar.text)
    }

    /// Another editor writes a temporary file and renames it over the old one.
    func testReplacedFileIsNotReported() throws {
        setenv("ZNOTES_TEST_ALERT_ANSWER", "changedOnDisk=second", 1)
        let doc = try open("a.txt"), new = folder.appendingPathComponent("a.tmp")
        var messages = 0
        wc.noticeBar.onChange = { messages += 1 }
        try Data("new version".utf8).write(to: new)
        XCTAssertEqual(rename(new.path, doc.fileURL!.path), 0)
        waitUntil("the new text") { doc.text == "new version" }
        pause(1)
        XCTAssertEqual(messages, 0)
        XCTAssertFalse(doc.isDirty)
    }

    /// Deleted first and written a moment later: the usual question, not a message.
    func testFileRewrittenInTwoStepsIsNotReported() throws {
        setenv("ZNOTES_TEST_ALERT_ANSWER", "changedOnDisk=second", 1)
        let doc = try open("a.txt")
        var messages = 0
        wc.noticeBar.onChange = { messages += 1 }
        try FileManager.default.removeItem(at: doc.fileURL!)
        waitUntil("noticed") { doc.isDirty }
        try Data("new version".utf8).write(to: doc.fileURL!)
        waitUntil("the new text") { doc.text == "new version" }
        XCTAssertEqual(messages, 0)
        XCTAssertFalse(doc.isDirty)
    }

    // MARK: The file is back

    private func moveAway(_ doc: Document) throws -> URL {
        let away = support.appendingPathComponent("away")
        try FileManager.default.moveItem(at: doc.fileURL!, to: away)
        waitUntil("the message") { !self.wc.noticeBar.text.isEmpty }
        return away
    }

    func testSameFileComesBack() throws {
        let doc = try open("a.txt"), shown = alerts()
        let away = try moveAway(doc)
        XCTAssertTrue(doc.isDirty)
        try FileManager.default.moveItem(at: away, to: doc.fileURL!)
        waitUntil("clean again") { !doc.isDirty }
        XCTAssertEqual(wc.noticeBar.text, "")
        XCTAssertEqual(alerts(), shown)
        try type("more ", in: doc)
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(onDisk(doc), "more text")
        XCTAssertEqual(alerts(), shown)
    }

    /// Edits, also those of the status bar, stay unsaved; the file is known, so saving does not ask.
    func testSameFileComesBackToATabWithEdits() throws {
        let edits: [(Document) throws -> Void] = [{ try self.type("more ", in: $0) }, { $0.encoding = .utf16LE }]
        for (i, edit) in edits.enumerated() {
            let doc = try open("\(i).txt"), shown = alerts()
            let away = try moveAway(doc)
            try edit(doc)
            try FileManager.default.moveItem(at: away, to: doc.fileURL!)
            waitUntil("linked") { doc.vanished == nil }
            XCTAssertTrue(doc.isDirty)
            XCTAssertEqual(save(doc), true)
            XCTAssertEqual(alerts(), shown)
        }
    }

    /// AC-2.
    func testAnotherFileAtThePlaceIsNotTouched() throws {
        let doc = try open("a.txt")
        _ = try moveAway(doc)
        try Data("theirs".utf8).write(to: doc.fileURL!)
        pause(1.5)
        XCTAssertEqual(doc.text, "text")
        XCTAssertTrue(doc.isDirty)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "overwrite=second", 1)
        let shown = alerts()
        XCTAssertEqual(save(doc), false)
        XCTAssertEqual(alerts(), shown + 1)
        XCTAssertEqual(onDisk(doc), "theirs")
        XCTAssertEqual(app.saveFiles([doc]).count, 1)
        XCTAssertEqual(onDisk(doc), "theirs")
        setenv("ZNOTES_TEST_ALERT_ANSWER", "overwrite=first", 1)
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(onDisk(doc), "text")
    }

    // MARK: The folder is gone

    func testSaveAsksForAPlaceWhenTheFolderIsGone() throws {
        let doc = try open("a.txt"), other = try open("b.txt"), old = doc.fileURL!, new = support.appendingPathComponent("new.txt")
        try FileManager.default.removeItem(at: folder)
        waitUntil("the message") { !self.wc.noticeBar.text.isEmpty }
        var asked: [String] = [], answer: URL?
        app.chooseSavePlace = { name, _, message, _, done in
            XCTAssertNotNil(message)
            asked.append(name)
            done(answer)
        }
        XCTAssertEqual(save(doc), false)
        XCTAssertEqual(asked, ["a.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(doc.isDirty)
        answer = new
        XCTAssertEqual(save(doc), true)
        XCTAssertEqual(doc.fileURL, new)
        XCTAssertEqual(onDisk(doc), "text")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(wc.noticeBar.text.contains("a.txt"))
        // "Save All" asks too.
        asked = []
        answer = support.appendingPathComponent("other.txt")
        app.saveAll(in: wc)
        XCTAssertEqual(asked, ["b.txt"])
        XCTAssertEqual(onDisk(other), "text")
    }

    // MARK: The path changes while a question is open

    /// A sheet is attached only to a window on the screen.
    private func showWindow() { wc.window?.orderFront(nil) }

    /// Real sheets: the answer comes after the path has changed.
    private func answer(_ button: Int, after change: () throws -> Void) throws {
        waitUntil("the question") { self.wc.window?.attachedSheet != nil }
        try change()
        let sheet = wc.window?.attachedSheet
        XCTAssertTrue(Alerts.click(button))
        waitUntil("the question is closed") { self.wc.window?.attachedSheet !== sheet }
    }

    func testOverwritingGoesToThePathOfNow() throws {
        showWindow()
        let doc = try open("a.txt", watched: false), old = doc.fileURL!, new = folder.appendingPathComponent("b.txt")
        doc.isDirty = true
        try Data("theirs".utf8).write(to: old)
        var saved: Bool?
        app.save(doc, in: wc) { saved = $0 }
        try answer(0) {
            try FileManager.default.moveItem(at: old, to: new)
            doc.fileURL = new
        }
        waitUntil("saved") { saved != nil }
        XCTAssertEqual(saved, true)
        XCTAssertEqual(onDisk(doc), "text")
        XCTAssertEqual(doc.fileURL, new)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }

    /// The answer was not about the file that is at the new path.
    func testAnotherFileAtTheNewPathIsAskedAbout() throws {
        showWindow()
        let doc = try open("a.txt", watched: false), new = folder.appendingPathComponent("b.txt")
        doc.isDirty = true
        try Data("theirs".utf8).write(to: doc.fileURL!)
        try Data("somebody else's".utf8).write(to: new)
        var saved: Bool?
        app.save(doc, in: wc) { saved = $0 }
        try answer(0) { doc.fileURL = new }
        XCTAssertNil(saved)
        try answer(1) {}
        waitUntil("cancelled") { saved != nil }
        XCTAssertEqual(saved, false)
        XCTAssertEqual(onDisk(doc), "somebody else's")
    }

    func testReloadingReadsThePathOfNow() throws {
        showWindow()
        let doc = try open("a.txt", watched: false), new = folder.appendingPathComponent("b.txt")
        try type("edit ", in: doc)
        app.reload(doc, in: wc, encoding: nil, confirm: true)
        waitUntil("the question") { self.wc.window?.attachedSheet != nil }
        try FileManager.default.moveItem(at: doc.fileURL!, to: new)
        doc.fileURL = new
        let sheet = try XCTUnwrap(wc.window?.attachedSheet)
        wc.window?.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        waitUntil("read") { doc.text == "text" }
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(doc.fingerprint, FileFingerprint.of(new))
    }
}
