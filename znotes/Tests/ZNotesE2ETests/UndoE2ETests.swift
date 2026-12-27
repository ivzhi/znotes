import Foundation
import XCTest

/// End-to-end: ⌘Z and ⇧⌘Z change the text like typing does. They reach the session and mark the tab as changed.
final class UndoE2ETests: XCTestCase {
    private var root: URL!
    private var launched: [Process] = []
    private let undo: [String: Any] = ["op": "action", "name": "undo:"]
    private let redo: [String: Any] = ["op": "action", "name": "redo:"]
    private let save: [String: Any] = ["op": "action", "name": "saveDocument:"]
    /// The text before the next step is on the disk.
    private let written: [String: Any] = ["op": "session-wait"]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-undo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for p in launched where p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        try? FileManager.default.removeItem(at: root)
    }

    func testUndoAndRedoComeBackAfterQuitAndKill() throws {
        for killed in [false, true] {
            for (name, steps, text) in [("undo", [written, undo], "on disk"), ("redo", [undo, written, redo], "edit on disk")] {
                let message = "\(name), \(killed ? "kill -9" : "quit")"
                try? FileManager.default.removeItem(atPath: path("support/session"))
                let all = try openAndEdit() + steps + [dump("before")]
                if killed {
                    try? FileManager.default.removeItem(atPath: path("before.json"))
                    let p = try launch(all, answers: nil)
                    XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: self.path("before.json")) }, message)
                    Thread.sleep(forTimeInterval: 2) // longer than the usual delay of the session writer
                    kill(p.processIdentifier, SIGKILL)
                    p.waitUntilExit()
                } else {
                    try run(all)
                }
                XCTAssertEqual(try tab("before").text, text, message)
                try run([dump("after")])
                XCTAssertEqual(try tab("after").text, text, message)
            }
        }
    }

    func testUndoAndRedoAfterSaveMarkTheTabChanged() throws {
        for (name, before, step, saved, text) in [("undo", [], undo, "edit on disk", "on disk"),
                                                  ("redo", [undo], redo, "on disk", "edit on disk")] as [(String, [[String: Any]], [String: Any], String, String)] {
            try? FileManager.default.removeItem(atPath: path("support/session"))
            try run(try openAndEdit() + before + [save, ["op": "wait", "ms": 400], dump("saved"), step, dump("changed"),
                                                  ["op": "action", "name": "closeTab:"], dump("asked")], answers: "closeUnsavedTab=second")
            XCTAssertFalse(try tab("saved").dirty, name)
            XCTAssertEqual(try String(contentsOfFile: path("a.txt"), encoding: .utf8), saved, name)
            XCTAssertEqual(try tab("changed").text, text, name)
            XCTAssertTrue(try tab("changed").dirty, name)
            XCTAssertEqual(try XCTUnwrap(json("asked")["alerts"] as? [String]), ["closeUnsavedTab"], name)
            try run([dump("next")])
            XCTAssertEqual(try tab("next").text, text, name)
            XCTAssertTrue(try tab("next").dirty, name)
        }
    }

    func testUndoneTabIsSavedAlsoAfterRestart() throws {
        try run(try openAndEdit() + [written, undo, dump("undone")])
        XCTAssertFalse(try tab("undone").dirty)
        try Data("changed later".utf8).write(to: URL(fileURLWithPath: path("a.txt")))
        try run([["op": "wait", "ms": 300], dump("next")])
        XCTAssertEqual(try tab("next").text, "changed later")
        XCTAssertFalse(try tab("next").dirty)
    }

    /// After a restart nobody knows what the file had when the edits began.
    func testRestoredEditsStayUnsavedWhenTheTextIsTypedBack() throws {
        try run(try openAndEdit() + [written])
        try run([["op": "select", "range": [0, 5]], ["op": "command", "name": "deleteBackward:"], dump("back")])
        XCTAssertEqual(try tab("back").text, "on disk")
        XCTAssertTrue(try tab("back").dirty)
    }

    // MARK: Helpers

    private func openAndEdit() throws -> [[String: Any]] {
        try Data("on disk".utf8).write(to: URL(fileURLWithPath: path("a.txt")))
        return [["op": "open", "path": path("a.txt")], ["op": "type", "text": "edit "]]
    }

    /// The only tab.
    private func tab(_ name: String) throws -> (text: String, dirty: Bool) {
        let windows = try XCTUnwrap(json(name)["windows"] as? [[String: Any]], name)
        let tabs = windows.flatMap { $0["tabs"] as? [[String: Any]] ?? [] }
        XCTAssertEqual(tabs.count, 1, name)
        let t = try XCTUnwrap(tabs.first, name)
        return (try XCTUnwrap(t["text"] as? String), try XCTUnwrap(t["dirty"] as? Bool))
    }

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }
    private func dump(_ name: String) -> [String: Any] { ["op": "dump", "path": path(name + ".json")] }

    private func json(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path(name + ".json")))) as? [String: Any], name)
    }

    private func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(60)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        return condition()
    }

    private func run(_ steps: [[String: Any]], answers: String? = nil, line: UInt = #line) throws {
        let p = try launch(steps + [["op": "quit"]], answers: answers, sessionDelay: 50)
        XCTAssertTrue(waitUntil { !p.isRunning }, "the app did not quit", line: line)
        if p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        XCTAssertEqual(p.terminationReason, .exit, line: line)
        XCTAssertEqual(p.terminationStatus, 0, "a wait step timed out", line: line)
    }

    private func launch(_ steps: [[String: Any]], answers: String?, sessionDelay: Int? = nil) throws -> Process {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_LANG"] = "en"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        env["ZNOTES_TEST_ALERT_ANSWER"] = answers
        env["ZNOTES_TEST_SESSION_DELAY"] = sessionDelay.map(String.init) // not in a run that is killed
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        launched.append(p)
        return p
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
