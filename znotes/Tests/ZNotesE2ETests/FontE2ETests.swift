import Foundation
import XCTest

/// End-to-end: the two fonts in the real app, across restarts (AC-8, AC-9).
final class FontE2ETests: XCTestCase {
    var root: URL!
    var support: URL { root.appendingPathComponent("support") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-font-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    private func launch(_ steps: [[String: Any]]) throws -> Process {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = support.path
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    private func wait(_ timeout: TimeInterval = 30, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        return condition()
    }

    /// Restarts the app, shows both tabs (a tab gets its editor, and so its font, when first shown) and returns them.
    private func restoredTabs() throws -> [[String: Any]] {
        let dump = root.appendingPathComponent("dump-\(UUID().uuidString).json")
        let p = try launch([["op": "select-tab", "index": 0], ["op": "select-tab", "index": 1],
                            ["op": "dump", "path": dump.path], ["op": "quit"]])
        if !wait(until: { !p.isRunning }) { p.terminate(); XCTFail("app did not finish") }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dump)) as? [String: Any]
        let windows = try XCTUnwrap(json?["windows"] as? [[String: Any]])
        return try XCTUnwrap(windows.first?["tabs"] as? [[String: Any]])
    }

    func testFontChoiceOfATabSurvivesKill9() throws {
        let done = root.appendingPathComponent("done")
        let app = try launch([["op": "type", "text": "first"], ["op": "new"], ["op": "type", "text": "second"],
                              ["op": "select-tab", "index": 0], ["op": "action", "name": "toggleMonospacedFont:"],
                              ["op": "mark", "path": done.path]])
        XCTAssertTrue(wait { FileManager.default.fileExists(atPath: done.path) }, "script did not finish")
        Thread.sleep(forTimeInterval: 2) // the usual delay of the session writer (1 s) is a part of the check: no quit writes it here
        kill(app.processIdentifier, SIGKILL)
        app.waitUntilExit()

        let tabs = try restoredTabs()
        XCTAssertEqual(tabs.map { $0["monospaced"] as? Bool }, [false, true])
        XCTAssertEqual(tabs.map { $0["text"] as? String }, ["first", "second"])
        let fonts = tabs.compactMap { $0["font"] as? String }
        XCTAssertEqual(fonts.count, 2)
        XCTAssertNotEqual(fonts.first, fonts.last, "main font and monospaced font: \(fonts)")
    }

    /// A session and settings as the previous version wrote them: every tab keeps the chosen font.
    func testSettingsAndSessionOfThePreviousVersionKeepTheFont() throws {
        try Data(#"{"settingsVersion":1,"fontName":"Menlo","fontSize":14}"#.utf8)
            .write(to: support.appendingPathComponent("settings.json"))
        let first = try launch([["op": "type", "text": "a"], ["op": "new"], ["op": "type", "text": "b"], ["op": "quit"]])
        if !wait(until: { !first.isRunning }) { first.terminate(); XCTFail("app did not finish") }
        // The previous version did not write the key.
        let session = support.appendingPathComponent("session")
        let journal = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: session, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent == "session.json" })
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        var windows = try XCTUnwrap(state["windows"] as? [[String: Any]])
        let written = try XCTUnwrap(windows[0]["tabs"] as? [[String: Any]])
        windows[0]["tabs"] = written.map { $0.filter { $0.key != "monospaced" } }
        state["windows"] = windows
        try JSONSerialization.data(withJSONObject: state).write(to: journal)

        let tabs = try restoredTabs()
        XCTAssertEqual(tabs.map { $0["monospaced"] as? Bool }, [true, true])
        XCTAssertEqual(tabs.map { $0["font"] as? String }, ["Menlo-Regular", "Menlo-Regular"])
    }
}
