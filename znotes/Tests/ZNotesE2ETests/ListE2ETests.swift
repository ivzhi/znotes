import Foundation
import XCTest

/// End-to-end: the text after a list command survives a hard kill and is restored (NFR-4).
final class ListE2ETests: XCTestCase {
    var root: URL!
    var support: URL { root.appendingPathComponent("support") }
    private var launched: [Process] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-list-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for p in launched where p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        try? FileManager.default.removeItem(at: root)
    }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    private func launch(_ extraEnv: [String: String]) throws -> Process {
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = support.path
        env["ZNOTES_LANG"] = "ru"
        extraEnv.forEach { env[$0.key] = $0.value }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        launched.append(p)
        return p
    }

    private func script(_ steps: [[String: Any]]) throws -> String {
        let url = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: url)
        return url.path
    }

    private func wait(_ timeout: TimeInterval = 30, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return condition()
    }

    func testTextAfterAListCommandSurvivesAKill() throws {
        let marker = root.appendingPathComponent("done").path
        let app = try launch(["ZNOTES_TEST_SCRIPT": script([
            ["op": "new"], ["op": "type", "text": "milk\nbread"], ["op": "select", "range": [0, 10]],
            ["op": "action", "name": "toggleChecklist:"], ["op": "wait", "ms": 2000], ["op": "mark", "path": marker],
        ])])
        XCTAssertTrue(wait { FileManager.default.fileExists(atPath: marker) }, "script did not finish")
        kill(app.processIdentifier, SIGKILL)
        app.waitUntilExit()

        let text = try restoredState()
        XCTAssertTrue(text.contains(#"- [ ] milk\n- [ ] bread"#), text)
    }

    /// Keys in the running app: Enter continues the list and counts it, Tab nests, Backspace removes the marker.
    func testATypedListSurvivesAKill() throws {
        let marker = root.appendingPathComponent("done").path
        func key(_ name: String) -> [String: Any] { ["op": "command", "name": name] }
        let app = try launch(["ZNOTES_TEST_SCRIPT": script([
            ["op": "new"], ["op": "type", "text": "8. a\n9. b\n   1. x\n10. c"], ["op": "select", "range": [4, 0]],
            key("insertNewline:"), ["op": "type", "text": "new"], key("insertNewline:"), key("insertTab:"), ["op": "type", "text": "deep"],
            key("insertNewline:"), key("deleteBackward:"), ["op": "wait", "ms": 2000], ["op": "mark", "path": marker],
        ])])
        XCTAssertTrue(wait { FileManager.default.fileExists(atPath: marker) }, "script did not finish")
        kill(app.processIdentifier, SIGKILL)
        app.waitUntilExit()

        let text = try restoredState()
        XCTAssertTrue(text.contains(#"8. a\n9. new\n    1. deep\n    \n10. b\n    1. x\n11. c"#), text)
    }

    /// Launches the app again and returns what it restored.
    private func restoredState() throws -> String {
        let dump = root.appendingPathComponent("dump.json")
        let restored = try launch(["ZNOTES_TEST_DUMP": dump.path])
        XCTAssertTrue(wait { !restored.isRunning }, "app did not finish")
        return try String(contentsOf: dump, encoding: .utf8)
    }
}
