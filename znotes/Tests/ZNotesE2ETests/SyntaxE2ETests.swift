import Foundation
import XCTest

/// End-to-end: the language chosen for a tab survives a restart (AC-11).
final class SyntaxE2ETests: XCTestCase {
    var root: URL!
    var support: URL { root.appendingPathComponent("support") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-syntax-e2e-\(UUID().uuidString)")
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
        return p
    }

    private func script(_ steps: [[String: Any]]) throws -> String {
        let url = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: url)
        return url.path
    }

    private func waitFor(_ path: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    /// Starts the app, restores the session and returns the tabs it dumped.
    private func restoredTabs() throws -> [[String: Any]] {
        let dump = root.appendingPathComponent("dump-\(UUID().uuidString).json")
        let p = try launch(["ZNOTES_TEST_DUMP": dump.path])
        let deadline = Date().addingTimeInterval(30)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); XCTFail("restore run did not finish") }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dump)) as? [String: Any]
        return (json?["windows"] as? [[String: Any]] ?? []).flatMap { $0["tabs"] as? [[String: Any]] ?? [] }
    }

    /// AC-11: SQL chosen for a tab without a name, plain text for a file that has a language of its own.
    func testLanguageChoiceIsRestored() throws {
        let file = root.appendingPathComponent("code.js")
        try Data("let a\n".utf8).write(to: file)
        let other = root.appendingPathComponent("other.py")
        try Data("pass\n".utf8).write(to: other)
        let done = root.appendingPathComponent("done").path
        let app = try launch(["ZNOTES_TEST_SCRIPT": try script([
            ["op": "open", "path": other.path],
            ["op": "open", "path": file.path],
            ["op": "tab-language", "name": "plain"],
            ["op": "new"],
            ["op": "tab-language", "name": "sql"],
            ["op": "type", "text": "select 1"],
            ["op": "mark", "path": done],
        ])])
        XCTAssertTrue(waitFor(done, timeout: 30))
        Thread.sleep(forTimeInterval: 1.6) // the usual delay of the session writer (1 s) is a part of the check: no quit writes it here
        kill(app.processIdentifier, SIGKILL)
        app.waitUntilExit()
        let tabs = try restoredTabs()
        let query = try XCTUnwrap(tabs.first { ($0["text"] as? String) == "select 1" })
        XCTAssertEqual(query["language"] as? String, "sql")
        let code = try XCTUnwrap(tabs.first { ($0["path"] as? String) == file.path })
        XCTAssertNil(code["language"], "plain text")
        XCTAssertEqual(tabs.first { ($0["path"] as? String) == other.path }?["language"] as? String, "python", "by the extension")
    }
}
