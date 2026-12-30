import Foundation
import XCTest

/// End-to-end: the choice to hide the button bar survives a restart (AC-6).
final class ToolbarE2ETests: XCTestCase {
    var root: URL!
    var support: URL { root.appendingPathComponent("support") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-toolbar-e2e-\(UUID().uuidString)")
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

    /// Runs the app to its end (script `quit` or dump) and waits for it.
    private func run(_ extraEnv: [String: String]) throws {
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
        let deadline = Date().addingTimeInterval(30)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { reportStuck(p); p.terminate(); XCTFail("app did not finish") }
    }

    private func toolbarDump() throws -> [String: Any] {
        let dump = root.appendingPathComponent("dump-\(UUID().uuidString).json")
        try run(["ZNOTES_TEST_DUMP": dump.path])
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dump)) as? [String: Any]
        let windows = try XCTUnwrap(json?["windows"] as? [[String: Any]])
        return try XCTUnwrap(windows.first?["toolbar"] as? [String: Any])
    }

    func testHiddenBarStaysHiddenAfterRestartAndTabsSitUnderTheMenu() throws {
        let shown = try toolbarDump()
        XCTAssertEqual(shown["visible"] as? Bool, true, "the bar is shown by default")
        XCTAssertEqual(shown["tabBarMinY"] as? Double, (shown["menuBarHeight"] as? Double ?? 0) + (shown["height"] as? Double ?? 0))

        let script = root.appendingPathComponent("script.json")
        try JSONSerialization.data(withJSONObject: [["op": "action", "name": "toggleToolbar:"], ["op": "wait", "ms": 300],
                                                    ["op": "quit"]] as [[String: Any]]).write(to: script)
        try run(["ZNOTES_TEST_SCRIPT": script.path])
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: support.appendingPathComponent("settings.json"))) as? [String: Any]
        XCTAssertEqual(raw?["showToolbar"] as? Bool, false)

        let hidden = try toolbarDump()
        XCTAssertEqual(hidden["visible"] as? Bool, false, "the bar is hidden after a restart")
        XCTAssertEqual(hidden["tabBarMinY"] as? Double, hidden["menuBarHeight"] as? Double, "tabs directly under the menu")
    }
}
