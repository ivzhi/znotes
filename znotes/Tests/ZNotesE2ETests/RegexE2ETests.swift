import Foundation
import XCTest

/// End-to-end: the regex editor in the real app. AC-22 (a catastrophic pattern does not hang the window) and
/// FR-34 (fields survive a restart, even after a hard kill).
final class RegexE2ETests: XCTestCase {
    var root: URL!
    var support: URL { root.appendingPathComponent("support") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-regex-e2e-\(UUID().uuidString)")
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
        let url = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: url)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = support.path
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = url.path
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    private func waitFor(_ path: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    private func readJSON(_ path: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
    }

    private func stop(_ p: Process) {
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        p.waitUntilExit()
    }

    /// AC-22: `(a+)+$` over 40 `a` and a `b`: the window keeps answering, after 2 s the interruption is shown.
    func testCatastrophicPatternKeepsWindowResponsive() throws {
        let opened = root.appendingPathComponent("opened.json").path
        let early = root.appendingPathComponent("early.json").path
        let late = root.appendingPathComponent("late.json").path
        let app = try launch([
            ["op": "new"],
            ["op": "action", "name": "showRegexEditor:"],
            ["op": "regex-dump", "path": opened],
            ["op": "measure-main-latency-start"],
            ["op": "regex", "pattern": "(a+)+$", "text": String(repeating: "a", count: 40) + "b"],
            ["op": "wait", "ms": 1000], // the search is stopped after 2 s, not before
            ["op": "regex-dump", "path": early],
            ["op": "regex-wait"],
            ["op": "measure-main-latency-stop"],
            ["op": "regex-dump", "path": late],
        ])
        defer { stop(app) }
        XCTAssertTrue(waitFor(late, timeout: 30), "the script finished")
        XCTAssertEqual(try readJSON(opened)["visible"] as? Bool, true, "Search › Regular Expression Editor opened the window")
        let first = try readJSON(early)
        XCTAssertNil(first["interrupted"], "still searching after 1 s")
        let second = try readJSON(late)
        XCTAssertEqual(second["interrupted"] as? Bool, true)
        XCTAssertTrue((second["status"] as? String ?? "").contains("прерван"), "\(second["status"] ?? "")")
        let latency = try XCTUnwrap(second["mainLatencyMaxMs"] as? Double)
        XCTAssertLessThan(latency, 250, "the main thread was never blocked for long")
    }

    /// FR-34: pattern, replacement, test text and flags are restored after a hard kill and a new launch.
    func testFieldsSurviveRestart() throws {
        let done = root.appendingPathComponent("done").path
        let app = try launch([
            ["op": "new"],
            ["op": "regex", "pattern": #"(\w+)=(\d+)"#, "replacement": "$2=$1", "text": "a=1\nb=2",
             "flags": ["ignoreCase", "dotAll"]],
            ["op": "mark", "path": done],
        ])
        XCTAssertTrue(waitFor(done, timeout: 30))
        stop(app)

        let dump = root.appendingPathComponent("dump.json").path
        let again = try launch([
            ["op": "regex"],
            ["op": "regex-wait"],
            ["op": "regex-dump", "path": dump],
        ])
        defer { stop(again) }
        XCTAssertTrue(waitFor(dump, timeout: 30))
        let s = try readJSON(dump)
        XCTAssertEqual(s["pattern"] as? String, #"(\w+)=(\d+)"#)
        XCTAssertEqual(s["replacement"] as? String, "$2=$1")
        XCTAssertEqual(s["testText"] as? String, "a=1\nb=2")
        let flags = try XCTUnwrap(s["flags"] as? [String: Bool])
        XCTAssertEqual(flags, ["ignoreCase": true, "multiline": false, "dotAll": true, "extended": false])
        XCTAssertEqual(s["rows"] as? Int, 2, "re-evaluated after the restore")
        XCTAssertEqual(s["status"] as? String, "Совпадений: 2")
    }

    /// ⌘Z and ⇧⌘Z in every field: the matches and the preview follow what is on screen.
    func testUndoAndRedoUpdateMatches() throws {
        var steps: [[String: Any]] = [["op": "new"], ["op": "action", "name": "showRegexEditor:"]]
        var checks: [(path: String, field: String, value: String, preview: String, rows: Int)] = []
        // What is typed into a field, then the field and the preview before and after it.
        for (name, key, typed, old, new, oldResult, newResult) in [
            ("", "testText", "b2", "a1 ", "a1 b2", ("a# ", 1), ("a# b#", 2)),
            ("pattern", "pattern", "|a", #"\d"#, #"\d|a"#, ("a# ", 1), ("## ", 2)),
            ("replacement", "replacement", "!", "#", "#!", ("a# ", 1), ("a#! ", 1)),
        ] {
            steps.append(["op": "regex", "pattern": #"\d"#, "replacement": "#", "text": "a1 "])
            steps.append(["op": "regex-type", "name": name, "text": typed])
            for (action, value, result) in [("", new, newResult), ("undo:", old, oldResult), ("redo:", new, newResult)] {
                if !action.isEmpty { steps.append(["op": "regex-action", "name": action]) }
                let path = root.appendingPathComponent("dump-\(checks.count).json").path
                steps.append(["op": "regex-wait"])
                steps.append(["op": "regex-dump", "path": path])
                checks.append((path, key, value, result.0, result.1))
            }
        }
        let app = try launch(steps)
        defer { stop(app) }
        XCTAssertTrue(waitFor(try XCTUnwrap(checks.last).path, timeout: 30))
        for check in checks {
            let s = try readJSON(check.path)
            XCTAssertEqual(s[check.field] as? String, check.value)
            XCTAssertEqual(s["preview"] as? String, check.preview, "\(check.field) \(check.value)")
            XCTAssertEqual(s["rows"] as? Int, check.rows, "\(check.field) \(check.value)")
            XCTAssertEqual(s["status"] as? String, "Совпадений: \(check.rows)")
        }
    }
}
