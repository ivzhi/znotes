import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// What a window does with a link of its terminal. What it asks of macOS is replaced: nothing is opened.
final class TerminalLinkActionTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var panel: FakeConsolePanel!
    private var done: [String] = []
    private let mail = URL(fileURLWithPath: "/Applications/Some App.app")

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("znotes-links-\(UUID().uuidString)")
        removeAtExit(support)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        done = []
        app = AppController()
        app.linkSystem = LinkSystem(
            open: { [weak self] in self?.done.append("open \($0)"); return true },
            app: { [mail] _ in mail },
            openIn: { [weak self] in self?.done.append("open \($0) in \($1.lastPathComponent)"); $2(nil) },
            reveal: { [weak self] in self?.done.append("reveal \($0.path)") },
            beep: { [weak self] in self?.done.append("beep") })
        panel = FakeConsolePanel()
        Console.backend = ConsoleBackend(makePanel: { [panel] _ in panel! }, terminateAll: {}, busyDescriptions: { [] })
        let wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        EditorToolbarTests.keepAlive.append(contentsOf: [app!, wc])
        wc.addDocument(app.makeUntitledDocument(text: ""))
        wc.showWindow(nil)
        wc.expandConsole()
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        Console.backend = nil
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func click(_ link: String) throws { try XCTUnwrap(panel.onOpenLink)(TerminalLink(link)) }

    private func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Waits for the first result, then a little for one too many.
    private func result() -> [String] {
        let deadline = Date().addingTimeInterval(10)
        while done.isEmpty, Date() < deadline { pump(0.01) }
        pump(0.05)
        return done
    }

    func testWebPageIsOpenedOnceWithoutAQuestion() throws {
        let before = Alerts.shown.count
        try click("https://a.example/x")
        XCTAssertEqual(result(), ["open https://a.example/x"])
        XCTAssertEqual(Alerts.shown.count, before)
    }

    func testFilesAreOnlyShownInFinder() throws {
        let before = Alerts.shown.count
        for name in ["run.command", "мой файл.txt"] { try Data().write(to: support.appendingPathComponent(name)) }
        for name in ["Some.app", "folder"] {
            try FileManager.default.createDirectory(at: support.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in ["run.command", "мой файл.txt", "Some.app", "folder"] {
            for link in [support.appendingPathComponent(name).absoluteString, support.path + "/" + name, support.path + "/" + name + ":12:4"] {
                done = []
                try click(link)
                XCTAssertEqual(result(), ["reveal \(support.path)/\(name)"], link)
            }
        }
        XCTAssertEqual(Alerts.shown.count, before)
    }

    func testFileWhoseNameEndsLikeALineNumberIsFoundFirst() throws {
        for name in ["a", "a:12"] { try Data().write(to: support.appendingPathComponent(name)) }
        try click(support.path + "/a:12")
        XCTAssertEqual(result(), ["reveal \(support.path)/a:12"])
    }

    func testNothingIsOpenedBeforeTheAnswer() throws {
        let before = Alerts.shown.count
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        try click("ssh://h/x")
        XCTAssertEqual(Array(Alerts.shown[before...]), ["terminalOpenLink"])
        XCTAssertEqual(done, [])
        XCTAssertEqual(result(), ["open ssh://h/x in Some App.app"])
    }

    func testCancelOpensNothing() throws {
        setenv("ZNOTES_TEST_ALERT_ANSWER", "second", 1)
        try click("ssh://h/x")
        pump(0.2)
        XCTAssertEqual(done, [])
    }

    func testSignalWhenThereIsNothingToOpen() throws {
        let before = Alerts.shown.count
        app.linkSystem.app = { _ in nil }
        for link in ["no-such-scheme:x", support.path + "/gone:12", "file://server/a", "src/a.swift", ""] {
            done = []
            try click(link)
            XCTAssertEqual(result(), ["beep"], link)
        }
        XCTAssertEqual(Alerts.shown.count, before)
    }

    func testSignalWhenMacOSCannotOpen() throws {
        app.linkSystem.open = { _ in false }
        try click("https://a.example")
        XCTAssertEqual(result(), ["beep"])
        done = []
        app.linkSystem.openIn = { $2(CocoaError(.fileNoSuchFile)) }
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        try click("ssh://h")
        XCTAssertEqual(result(), ["beep"])
    }

    func testAnswerOfASlowDiskIsDropped() throws {
        let disk = DispatchSemaphore(value: 0)
        app.linkSystem.isThere = { _ in disk.wait(); return true }
        app.linkSystem.patience = 0.1
        try click("/a")
        XCTAssertEqual(result(), ["beep"])
        disk.signal()
        pump(0.3)
        XCTAssertEqual(done, ["beep"], "Finder does not appear later")
    }

    func testQuestionShowsTheWholeAddressAndReturnDoesNotAnswerIt() {
        let address = "ssh://h/" + String(repeating: "a", count: 992)
        let alert = MainWindowController.linkQuestion(URL(string: address)!, appName: "Some App")
        XCTAssertEqual(alert.messageText, L("Открыть ссылку в программе «Some App»?", "Open the link in “Some App”?"))
        XCTAssertEqual(alert.informativeText, address)
        alert.layout()
        XCTAssertEqual(alert.buttons.map(\.title), [L("Открыть", "Open"), L("Отмена", "Cancel")])
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["", "\u{1b}"])
        XCTAssertNil(alert.window.defaultButtonCell)
    }
}
