import Foundation
import XCTest

/// The waits of test scripts: one that has nothing to wait for (a misprint, a renamed key) ends the script with code 3
/// and says why, instead of passing at once.
final class WaitStepE2ETests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-waits-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testUnknownKeyOfTheState() throws {
        let r = try run([["op": "ui-wait", "name": "toolbra", "pattern": "split", "timeout": 1.0]])
        XCTAssertEqual(r.status, 3)
        XCTAssertTrue(r.log.contains("toolbra") && r.log.contains("no such key"), r.log)
        XCTAssertEqual(try run([["op": "ui-wait", "name": "toolbar", "pattern": "split"]]).status, 0, "a key that is there")
    }

    func testFileThatNoStepHasChanged() throws {
        let changed = root.appendingPathComponent("a.txt"), other = root.appendingPathComponent("b.txt").path
        try Data("a".utf8).write(to: changed)
        let change: [[String: Any]] = [["op": "open", "path": changed.path], ["op": "write-file", "path": changed.path, "text": "b"]]
        let r = try run(change + [["op": "disk-wait", "path": other]])
        XCTAssertEqual(r.status, 3)
        XCTAssertTrue(r.log.contains("no step has changed") && r.log.contains("b.txt"), r.log)
        // The second wait: znotes has already looked at the file.
        let wait: [String: Any] = ["op": "disk-wait", "path": changed.path]
        XCTAssertEqual(try run(change + [wait, wait]).status, 0, "a file that a step has changed")
    }

    func testThreadThatDoesNotRun() throws {
        let r = try run([["op": "thread-wait", "name": "no-such-thread", "text": "runs", "timeout": 1.0]])
        XCTAssertEqual(r.status, 3)
        XCTAssertTrue(r.log.contains("no-such-thread"), r.log)
        let misprint = try run([["op": "thread-wait", "name": "no-such-thread", "text": "run"]])
        XCTAssertEqual(misprint.status, 3)
        XCTAssertTrue(misprint.log.contains("unknown text run"), misprint.log)
    }

    private func run(_ steps: [[String: Any]]) throws -> (status: Int32, log: String) {
        let script = root.appendingPathComponent("script.json"), log = root.appendingPathComponent("log")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: script)
        try Data().write(to: log)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = root.appendingPathComponent("support-\(UUID().uuidString)").path
        env["ZNOTES_TEST_SCRIPT"] = script.path
        env["ZNOTES_TEST_ALERT_ANSWER"] = "second" // the file changed on disk: reload it
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = try FileHandle(forWritingTo: log)
        try p.run()
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if p.isRunning { reportStuck(p); kill(p.processIdentifier, SIGKILL); XCTFail("the app did not quit") }
        p.waitUntilExit()
        return (p.terminationStatus, try String(contentsOf: log, encoding: .utf8))
    }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }
}
