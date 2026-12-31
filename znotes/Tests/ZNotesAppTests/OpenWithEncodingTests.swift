import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// A file that cannot be read in the detected encoding opens in the one the user chooses.
final class OpenWithEncodingTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!
    /// UTF-16 LE with a BOM, cut in the middle of a character.
    private let cut = Data([0xFF, 0xFE, 0x41, 0x00, 0x42])

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-openenc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        app = AppController()
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        wc.showWindow(nil)
        EditorToolbarTests.keepAlive.append(contentsOf: [app!, wc!])
    }

    override func tearDown() {
        for doc in app.allDocuments { doc.isDirty = false }
        for w in app.windowControllers {
            if let sheet = w.window?.attachedSheet { w.window?.endSheet(sheet) } // a failed test may leave the question
            w.window?.close()
        }
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = support.appendingPathComponent(name).standardizedFileURL
        try data.write(to: url)
        return url
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func popUp() throws -> NSPopUpButton {
        waitUntil("the question") { wc.window?.attachedSheet != nil }
        func find(_ view: NSView) -> NSPopUpButton? { view as? NSPopUpButton ?? view.subviews.lazy.compactMap(find).first }
        return try XCTUnwrap(wc.window?.attachedSheet?.contentView.flatMap(find))
    }

    private func answer(_ button: Int) {
        XCTAssertTrue(Alerts.click(button))
        waitUntil("answered") { wc.window?.attachedSheet == nil }
    }

    private var paths: [String] { wc.documents.compactMap { $0.fileURL?.lastPathComponent } }

    func testOpensInTheChosenEncoding() throws {
        let url = try file("cut.txt", cut)
        app.open([url], in: wc)
        XCTAssertEqual(paths, [])
        let list = try popUp()
        XCTAssertEqual(list.itemTitles, TextEncoding.allCases.filter(\.isSingleByte).map(\.displayName), "only what can read the file")
        XCTAssertEqual(list.titleOfSelectedItem, "Windows-1251")
        list.selectItem(withTitle: "Windows-1252")
        answer(0)
        waitUntil("opened") { paths == ["cut.txt"] }
        let doc = try XCTUnwrap(wc.activeDocument)
        XCTAssertEqual(doc.encoding, .windows1252)
        XCTAssertEqual(doc.text, "ÿþA\0B")
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.hasBOM)
        XCTAssertEqual(try Data(contentsOf: url), cut)
        // Saved after an edit, the bytes that were read are still there.
        doc.editor?.textView.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        var saved: Bool?
        app.save(doc, in: wc) { saved = $0 }
        waitUntil("saved") { saved != nil }
        XCTAssertEqual(try Data(contentsOf: url), cut + Data("!".utf8))
    }

    func testCancelOpensNothing() throws {
        let url = try file("cut.txt", cut)
        let before = wc.documents.count
        app.open([url], in: wc)
        _ = try popUp()
        answer(1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(wc.documents.count, before)
        XCTAssertEqual(paths, [])
        XCTAssertFalse(app.recent.paths.contains(url.path))
        XCTAssertEqual(try Data(contentsOf: url), cut)
    }

    func testOtherFilesOpenAndEveryBrokenOneIsAskedAbout() throws {
        let urls = [try file("one.txt", cut), try file("good.txt", Data("good".utf8)), try file("two.txt", cut)]
        app.open(urls, in: wc)
        XCTAssertEqual(paths, ["good.txt"])
        _ = try popUp()
        let first = wc.window?.attachedSheet
        XCTAssertTrue(Alerts.click(1))
        waitUntil("the next question") { wc.window?.attachedSheet.map { $0 !== first } ?? false }
        XCTAssertTrue(Alerts.click(0))
        waitUntil("the second") { paths == ["good.txt", "two.txt"] }
    }

    /// The file got worse while the question was open: it is asked about again.
    func testChosenEncodingThatNoLongerFits() throws {
        let url = try file("a.txt", Data([0xEF, 0xBB, 0xBF, 0xC3, 0x28, 0x41])) // broken UTF-8, but fine UTF-16
        app.open([url], in: wc)
        let list = try popUp()
        XCTAssertEqual(list.titleOfSelectedItem, "Windows-1251")
        list.selectItem(withTitle: "UTF-16 LE")
        try cut.write(to: url)
        XCTAssertTrue(Alerts.click(0))
        waitUntil("asked again") { Alerts.shown.suffix(2) == ["chooseEncoding", "chooseEncoding"] }
        waitUntil("the first is gone") { (try? popUp())?.itemTitles.contains("UTF-16 LE") == false }
        XCTAssertEqual(paths, [])
        answer(0)
        waitUntil("opened") { paths == ["a.txt"] }
        XCTAssertEqual(wc.activeDocument?.encoding, .windows1251)
    }

    /// A test that ends with a question on the screen closes its window, and the next one has to answer its own question.
    func testQuestionOfAClosedWindowIsNotAnswered() throws {
        let old = try file("old.txt", cut), new = try file("new.txt", cut)
        app.open([old], in: wc)
        _ = try popUp()
        let closed = try XCTUnwrap(wc.window)
        closed.close()
        XCTAssertNotNil(closed.attachedSheet, "AppKit leaves the sheet")
        defer { closed.attachedSheet.map { closed.endSheet($0) } }
        XCTAssertFalse(Alerts.click(0), "nothing is asked on the screen")
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        wc.showWindow(nil)
        EditorToolbarTests.keepAlive.append(wc!)
        app.open([new], in: wc)
        _ = try popUp()
        answer(0)
        waitUntil("opened") { paths == ["new.txt"] }
        XCTAssertFalse(app.allDocuments.contains { $0.fileURL == old })
    }

    func testWithoutAWindow() throws {
        let url = try file("cut.txt", cut)
        wc.window?.close()
        waitUntil("closed") { app.windowControllers.isEmpty }
        setenv("ZNOTES_TEST_ALERT_ANSWER", "second", 1)
        app.open([url], in: nil)
        XCTAssertEqual(app.allDocuments.compactMap(\.fileURL), [])
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        app.open([url], in: nil)
        waitUntil("opened") { app.allDocuments.contains { $0.fileURL == url } }
    }
}
