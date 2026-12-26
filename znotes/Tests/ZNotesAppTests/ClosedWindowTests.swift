import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Closed tabs and windows: the order in which they come back, limits, numbers of new tabs, saving without questions.
final class ClosedWindowTests: XCTestCase {
    private var support: URL!
    private var app: AppController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-closed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
    }

    override func tearDown() {
        app.windowControllers.forEach { $0.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func doc(_ text: String) -> Document { Document(text: text, untitledNumber: 1) }
    private func window(_ texts: [String], active: Int = 0) -> ClosedWindow {
        ClosedWindow(state: WindowState(tabs: [], activeTabIndex: active), documents: texts.map(doc))
    }

    func testTabsComeBackFromTheLastClosedItem() {
        var closed = ClosedItems()
        closed.add(doc("tab"))
        closed.add(window(["", "a", "", "b", ""]))
        closed.add(doc(""))
        closed.add(window(["", ""]))
        XCTAssertEqual(closed.windows.count, 1, "nothing to keep in the empty one")
        XCTAssertEqual((0..<4).map { _ in closed.popTab()?.text }, ["a", "b", "tab", nil])
        XCTAssertTrue(closed.isEmpty)
    }

    func testLimitIsForTabsOnly() {
        var closed = ClosedItems()
        closed.add(window(["window"]))
        for i in 0..<40 { closed.add(doc("\(i)")) }
        XCTAssertEqual((0..<30).map { _ in closed.popTab()?.text }, (10..<40).reversed().map { "\($0)" })
        XCTAssertEqual(closed.popTab()?.text, "window")
        for i in 0..<40 { closed.add(window(["\(i)"])) }
        XCTAssertEqual(closed.takeWindows().count, 40)
        XCTAssertTrue(closed.isEmpty)
    }

    func testActiveTabFollowsItsDocument() {
        var closed = ClosedItems()
        let w = window(["a", "b", "c"], active: 1)
        closed.add(w)
        _ = closed.popTab()
        XCTAssertEqual(w.sessionState.activeTabIndex, 0)
        _ = closed.popTab()
        XCTAssertEqual(w.sessionState.activeTabIndex, 0)
        XCTAssertEqual(closed.takeFromWindow { $0.text == "c" }?.text, "c")
        XCTAssertTrue(closed.isEmpty)
    }

    func testNumbersOfNewTabsCountClosedWindows() {
        app.newWindow(nil)
        let first = app.windowControllers[0]
        first.documents[0].text = "text"
        first.window?.close()
        XCTAssertEqual(app.windowControllers.count, 0)
        XCTAssertEqual(app.makeUntitledDocument().untitledNumber, 2)
        app.newDocument(nil)
        XCTAssertEqual(app.windowControllers.flatMap { $0.documents.map(\.untitledNumber) }, [1, 2])
    }

    func testClosedWindowGetsTheSettingsChangedSince() throws {
        app.newWindow(nil)
        let doc = app.windowControllers[0].documents[0]
        doc.text = "text"
        app.windowControllers[0].window?.close()
        app.setSetting("fontSize", .number(31))
        XCTAssertTrue(app.restoreClosedWindows())
        XCTAssertEqual(try XCTUnwrap(doc.editor?.textView.font).pointSize, 31)
    }

    /// Whatever ⌘S would ask about is a failure here, and the file stays as it is.
    func testSaveFilesNeverOverwritesOrConverts() throws {
        func file(_ name: String, _ text: String) throws -> Document {
            let url = support.appendingPathComponent(name)
            try Data("disk".utf8).write(to: url)
            let d = try app.readDocument(url)
            d.text = text
            d.isDirty = true
            return d
        }
        let unknown = try file("unknown.txt", "mine"), changed = try file("changed.txt", "mine"), encoding = try file("encoding.txt", "日本")
        let good = try file("good.txt", "mine"), deleted = try file("deleted.txt", "mine")
        unknown.fingerprint = nil
        try Data("theirs".utf8).write(to: changed.fileURL!)
        encoding.encoding = .windows1251
        try FileManager.default.removeItem(at: deleted.fileURL!)
        let docs = [unknown, changed, encoding, good, deleted]
        let failures = app.saveFiles(docs)
        XCTAssertEqual(failures.map { $0.doc.displayName }, ["unknown.txt", "changed.txt", "encoding.txt"])
        guard case .unknownVersion = failures[0].failure, case .changedOnDisk = failures[1].failure,
              case .unencodable = failures[2].failure else { return XCTFail("\(failures)") }
        XCTAssertEqual(try docs.map { try String(contentsOf: $0.fileURL!, encoding: .utf8) }, ["disk", "theirs", "disk", "mine", "mine"])
        XCTAssertEqual(docs.map(\.isDirty), [true, true, true, false, false])
        XCTAssertEqual(encoding.encoding, .windows1251)
    }
}
