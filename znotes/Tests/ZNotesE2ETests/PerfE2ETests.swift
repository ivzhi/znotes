import Foundation
import XCTest

/// The step `perf` that scripts/bench-actions.py is made of: every action is measured and really happens.
/// The times are not checked: they depend on the load of the machine.
final class PerfE2ETests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-perf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testEveryActionIsMeasuredAndHappens() throws {
        let lines = (0..<500).map { "<p>line \($0) of the text</p>\n" }.joined()
        for name in ["a.txt", "b.html", "c.html", "d.html"] { try Data(lines.utf8).write(to: URL(fileURLWithPath: path(name))) }
        let names = ["idle", "wrap", "invisibles", "font", "font-after-invisibles", "theme", "caret", "scroll", "resize", "tab", "return", "type"]
        var steps: [[String: Any]] = [["op": "open", "path": path("a.txt")], ["op": "open", "path": path("b.html")]]
        steps += names.map { perf($0, count: 3) }
        steps.append(perf("open", count: 2, text: path("c.html") + "\n" + path("d.html")))
        XCTAssertEqual(try run(steps), 0)

        for name in names + ["open"] {
            let result = try json(name), count = name == "open" ? 2 : 3
            let samples = try XCTUnwrap(result["samples"] as? [String: [Double]], name)
            XCTAssertEqual(Set(samples.keys), ["action", "drawn", "settled", "cpu", "paragraphs"], name)
            for (key, values) in samples { XCTAssertEqual(values.count, count, "\(name), \(key)") }
            for i in 0..<count {
                XCTAssertLessThanOrEqual(samples["action"]![i], samples["drawn"]![i], name)
                XCTAssertLessThanOrEqual(samples["drawn"]![i], samples["settled"]![i], name)
            }
            XCTAssertGreaterThan(try XCTUnwrap(result["load"] as? Double), 0, name)
            if ["wrap", "invisibles", "font", "font-after-invisibles", "return", "type", "open"].contains(name) {
                XCTAssertGreaterThan(samples["paragraphs"]!.min()!, 0, "\(name): nothing was laid out")
            }
        }
        XCTAssertEqual(try json("type")["textLength"] as? Int, lines.utf16.count + 3)
        XCTAssertEqual(try json("idle")["textLength"] as? Int, lines.utf16.count)
    }

    func testAnUnknownActionEndsTheRun() throws {
        try Data("abc".utf8).write(to: URL(fileURLWithPath: path("a.txt")))
        XCTAssertEqual(try run([["op": "open", "path": path("a.txt")], perf("no-such-action", count: 1)]), 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("no-such-action.json")))
    }

    // MARK: Helpers

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func perf(_ name: String, count: Int, text: String? = nil) -> [String: Any] {
        var step: [String: Any] = ["op": "perf", "name": name, "count": count, "intervalMs": 20, "path": path(name + ".json")]
        step["text"] = text
        return step
    }

    private func json(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path(name + ".json")))) as? [String: Any], name)
    }

    /// The exit code of the app.
    private func run(_ steps: [[String: Any]]) throws -> Int32 {
        let script = path("script.json")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: URL(fileURLWithPath: script))
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_LANG"] = "en"
        env["ZNOTES_TEST_SCRIPT"] = script
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if p.isRunning { reportStuck(p); kill(p.processIdentifier, SIGKILL); XCTFail("the app did not quit") }
        p.waitUntilExit()
        return p.terminationStatus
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
