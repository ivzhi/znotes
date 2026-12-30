import Foundation
import XCTest

/// End-to-end tests of a panel in place of the text, the plugin's text in the status bar and commands for any tab:
/// the real app and the C fixture with such a panel (FIX_COVER).
final class CoverE2ETests: XCTestCase {
    private var root: URL!
    private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let id = "dev.znotes.cover"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-cover-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Tests

    func testTheCoverComesBackAfterRestartAndGoesWithItsPlugin() throws {
        let csv = try file("a.csv", "a,b\n1,2\n"), other = try file("b.csv", "c,d\n")
        try launch([
            ["op": "installPlugin", "path": try fixture().path],
            ["op": "open", "path": other.path], ["op": "open", "path": csv.path],
            state("text"), command("cover"), command("status", text: "2, b"), state("covered"),
            ["op": "select-tab", "index": 0], state("other"), ["op": "select-tab", "index": 1],
        ])
        XCTAssertEqual(try cover("text")["textHidden"] as? Bool, false)
        try assertCovered("covered")
        XCTAssertEqual(try json("covered")["status"] as? String, "2, b")
        XCTAssertEqual(try cover("other")["textHidden"] as? Bool, false)
        XCTAssertEqual(try json("other")["status"] as? String, "", "the status belongs to its tab")

        try launch([
            ["op": "wait", "ms": 300], state("restarted"),
            command("status", text: "x"), state("status"), ["op": "disablePlugin", "name": id], ["op": "wait", "ms": 100], state("disabled"),
            ["op": "dump", "path": path("disabled.ui")], ["op": "press", "name": "z"], ["op": "wait", "ms": 100], state("typed"),
        ])
        try assertCovered("restarted")
        XCTAssertEqual(try json("status")["status"] as? String, "x")
        XCTAssertEqual(try cover("disabled")["textHidden"] as? Bool, false)
        XCTAssertNil(try cover("disabled")["id"])
        XCTAssertEqual(try json("disabled")["status"] as? String, "")
        XCTAssertEqual(try dirtyTabs("disabled.ui"), [false, false])
        XCTAssertEqual(try json("disabled")["text"] as? String, "a,b\n1,2\n")
        XCTAssertEqual((try json("typed")["text"] as? String)?.count, 9, "the text has the focus")
    }

    func testKeysUnderTheCover() throws {
        let csv = try file("a.csv", "a,b\n")
        try launch([
            ["op": "installPlugin", "path": try fixture().path],
            ["op": "open", "path": csv.path], ["op": "select", "range": [0, 0]], ["op": "type", "text": "x"],
            command("cover"), ["op": "press", "name": "q"], ["op": "press", "name": "return"], state("typed"),
            ["op": "system-key", "name": "cmd+z"], state("undo"),
            ["op": "system-key", "name": "shift+cmd+z"], state("redo"),
            ["op": "system-key", "name": "cmd+s"], ["op": "wait", "ms": 300], ["op": "dump", "path": path("saved.ui")], state("saved"),
            command("swap"), state("swap"), ["op": "system-key", "name": "cmd+z"], state("swap-undone"),
            ["op": "system-key", "name": "cmd+f"], ["op": "wait", "ms": 100], state("find"),
            command("cover"), state("again"),
        ])
        for (name, text) in [("typed", "xa,b\n"), ("undo", "a,b\n"), ("redo", "xa,b\n"), ("saved", "xa,b\n"),
                             ("swap", "xa;b\n"), ("swap-undone", "xa,b\n"), ("again", "xa,b\n")] {
            XCTAssertEqual(try json(name)["text"] as? String, text, name)
            try assertCovered(name)
        }
        XCTAssertEqual(try String(contentsOf: csv, encoding: .utf8), "xa,b\n")
        XCTAssertEqual(try dirtyTabs("saved.ui"), [false])
        XCTAssertEqual(try cover("find")["textHidden"] as? Bool, false)
        XCTAssertNil(try cover("find")["id"])
    }

    /// The plugin works in .csv files. In a .txt it gets nothing until its command for any tab is called there,
    /// and the tabs behind are not read from disk for it.
    func testACommandForAnyTabInAnotherFile() throws {
        let files = try ["a.txt", "b.txt", "c.txt"].map { try file($0, "a,b\n") }, log = path("events.log")
        try launch([["op": "installPlugin", "path": try fixture().path]] + files.map { ["op": "open", "path": $0.path] }
                    + [["op": "select-tab", "index": 1], ["op": "wait", "ms": 200]])
        try launch([
            ["op": "wait", "ms": 300], ["op": "type", "text": "x"], ["op": "mark", "path": log],
            command("cover-hide"), state("before"), command("cover"), state("covered"),
            ["op": "wait", "ms": 300], state("later"),
        ], env: ["FIXTURE_EVENT_LOG": log])
        try assertCovered("covered")
        XCTAssertEqual(try cover("before")["textHidden"] as? Bool, false)
        XCTAssertEqual(try json("later")["tabsReadFromDisk"] as? Int, 1, "only the active tab")
        // 7: ACTIVE_DOC_CHANGED, which every plugin gets for every tab; 13: the app quits.
        let lines = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let calls = lines.prefix { !$0.hasPrefix("13 ") }.map { $0.split(separator: " ").prefix($0.hasPrefix("command") ? 2 : 1).joined(separator: " ") }
        let attached = try XCTUnwrap(calls.firstIndex(of: "1"), "\(lines)")
        XCTAssertFalse(calls[..<attached].contains { ["1", "2", "3", "4", "5", "6"].contains($0) }, "\(lines)")
        XCTAssertEqual(calls[attached...].first { $0.hasPrefix("command") }, "command cover", "\(lines)")
        XCTAssertEqual(calls.filter { $0 == "1" }.count, 1, "\(lines)")
    }

    /// The text behind the panel keeps its place over restarts, also when nobody looks at it in between.
    func testTheTextKeepsItsPlaceOverRestarts() throws {
        let csv = try file("a.csv", (0..<3000).map { "\($0),some text,\($0 * 7)" }.joined(separator: "\n") + "\n")
        let other = try file("b.txt", "other\n")
        try launch([
            ["op": "installPlugin", "path": try fixture().path], ["op": "open", "path": csv.path],
            ["op": "scroll", "at": 0.6], ["op": "wait", "ms": 300], state("start"), command("cover"), ["op": "wait", "ms": 300],
        ])
        try launch([["op": "wait", "ms": 700], state("second")])
        try launch([["op": "wait", "ms": 700], command("cover-hide"), ["op": "wait", "ms": 500], state("third"), command("cover")])
        // Behind another tab, and a closed tab and window that come back.
        try launch([
            ["op": "wait", "ms": 700], ["op": "open", "path": other.path], ["op": "wait", "ms": 200],
        ])
        try launch([
            ["op": "wait", "ms": 700], ["op": "select-tab", "index": 0], ["op": "wait", "ms": 500], state("tab"),
            ["op": "action", "name": "closeTab:"], ["op": "action", "name": "reopenClosedTab:"], ["op": "wait", "ms": 500], state("closed"),
            ["op": "action", "name": "closeWindow:"], ["op": "reopen"], ["op": "wait", "ms": 500], state("reopened"),
            command("cover-hide"), ["op": "wait", "ms": 500], state("end"),
        ])
        for name in ["second", "tab", "closed", "reopened"] { try assertCovered(name) }
        let start = try XCTUnwrap(json("start")["visibleRange"] as? [Int])
        XCTAssertGreaterThan(start[0], 10_000)
        XCTAssertEqual(try json("third")["visibleRange"] as? [Int], start)
        XCTAssertEqual(try json("end")["visibleRange"] as? [Int], start)
    }

    /// A restart keeps the panel a command opened in another file. A closed tab does not, and no other command shows it.
    func testThePanelOfAnotherFileAfterRestartAndInAReopenedTab() throws {
        let txt = try file("a.txt", "a,b\n")
        try launch([["op": "installPlugin", "path": try fixture().path], ["op": "open", "path": txt.path], command("cover")])
        try launch([
            ["op": "wait", "ms": 300], state("restarted"), command("cover-hide"), command("status", text: "x"), state("hidden"),
            command("cover"),
            ["op": "action", "name": "closeTab:"], ["op": "action", "name": "reopenClosedTab:"], ["op": "wait", "ms": 200], state("closed"),
            command("status"), ["op": "wait", "ms": 100], state("status"),
        ])
        try launch([["op": "wait", "ms": 300], state("last")])
        try assertCovered("restarted")
        for name in ["hidden", "closed", "status", "last"] { XCTAssertEqual(try cover(name)["textHidden"] as? Bool, false, name) }
        XCTAssertEqual(try json("hidden")["status"] as? String, "x")
    }

    // MARK: Helpers

    private func assertCovered(_ name: String, line: UInt = #line) throws {
        let c = try cover(name)
        XCTAssertEqual(c["textHidden"] as? Bool, true, name, line: line)
        XCTAssertEqual(c["id"] as? String, "cover", name, line: line)
        XCTAssertEqual(c["fillsTextArea"] as? Bool, true, name, line: line)
        XCTAssertEqual(c["focused"] as? Bool, true, name, line: line)
    }

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func command(_ name: String, text: String? = nil) -> [String: Any] {
        var step: [String: Any] = ["op": "pluginCommand", "name": "\(id)/\(name)"]
        step["text"] = text
        return step
    }

    private func state(_ name: String) -> [String: Any] { ["op": "pluginState", "path": path(name)] }

    private func json(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(name))) as? [String: Any], name)
    }

    private func cover(_ name: String) throws -> [String: Any] { try XCTUnwrap(json(name)["cover"] as? [String: Any], name) }
    private func window(_ name: String) throws -> [String: Any] { try XCTUnwrap((json(name)["windows"] as? [[String: Any]])?.first, name) }
    private func dirtyTabs(_ name: String) throws -> [Bool] {
        try XCTUnwrap(window(name)["tabs"] as? [[String: Any]], name).map { try XCTUnwrap($0["dirty"] as? Bool, name) }
    }

    private func fixture() throws -> URL {
        let folder = root.appendingPathComponent("fixture-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["clang", "-dynamiclib", "-O1", "-DFIX_COVER",
                       "-I", packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                       packageRoot.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path,
                       "-o", folder.appendingPathComponent("libfixture.dylib").path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        _ = try file("fixture-plugin/plugin.json", """
        {"id": "\(id)", "name": "Fixture", "version": "1.0.0", "api_version": 1, "library": "libfixture.dylib",
         "permissions": ["editor.read", "editor.write", "ui"], "activation": {"extensions": ["csv"]}}
        """)
        return folder
    }

    private func launch(_ steps: [[String: Any]], env extra: [String: String] = [:]) throws {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: script)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        p.environment = env.merging(extra) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { reportStuck(p); kill(p.processIdentifier, SIGKILL); XCTFail("app did not quit") }
        XCTAssertEqual(p.terminationReason, .exit)
        XCTAssertEqual(p.terminationStatus, 0, "a wait step timed out")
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
