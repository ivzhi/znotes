import Foundation
import XCTest

/// End-to-end: files that disappear while znotes runs and between its launches.
final class VanishedFileE2ETests: LanguageE2ECase {
    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path(name))) }
    private func read(_ name: String) -> String? { try? String(contentsOfFile: path(name), encoding: .utf8) }
    private func pause(_ ms: Int) -> [String: Any] { ["op": "wait", "ms": ms] }
    private func open(_ name: String) -> [String: Any] { ["op": "open", "path": path(name)] }
    private func dumpStep(_ name: String) -> [String: Any] { ["op": "dump", "path": path(name)] }
    private func notice(_ name: String) throws -> String {
        try XCTUnwrap((dump(name)["windows"] as? [[String: Any]])?.first?["notice"] as? String)
    }

    private func run(_ steps: [[String: Any]], answers: String? = nil, line: UInt = #line) throws {
        let app = try launch(system: "en", steps + [["op": "quit"]], env: answers.map { ["ZNOTES_TEST_ALERT_ANSWER": $0] } ?? [:])
        XCTAssertTrue(exits(app, within: 60), "the app did not quit", line: line)
    }

    /// Clean tabs whose files disappeared while znotes was closed are named once.
    func testFilesDeletedBetweenLaunches() throws {
        for name in ["a.txt", "b.txt", "c.txt"] { try write(name, name) }
        try run([open("a.txt"), open("b.txt"), open("c.txt")])
        for name in ["a.txt", "b.txt"] { try FileManager.default.removeItem(atPath: path(name)) }
        try run([["op": "notice-wait", "text": "a.txt"], dumpStep("first")])
        XCTAssertEqual(try notice("first"), "Files deleted or renamed: a.txt, b.txt. There were no unsaved changes.")
        XCTAssertEqual(try dump("first")["alerts"] as? [String], [])
        XCTAssertEqual(tabs(try dump("first")).map { $0["title"] as? String }, ["c.txt"])
        try run([pause(1000), dumpStep("second")]) // no message comes
        XCTAssertEqual(try notice("second"), "")
    }

    /// Tabs nobody has looked at since the launch are in the same message, and showing them later says nothing more.
    func testFolderWithTabsThatWereNotReadYet() throws {
        try FileManager.default.createDirectory(atPath: path("folder"), withIntermediateDirectories: true)
        let names = (1...5).map { "folder/\($0).txt" }
        for name in names { try write(name, "text") }
        try run(names.map(open))
        try run([["op": "remove-file", "path": path("folder")], ["op": "notice-wait", "text": "5.txt"], ["op": "select-tab", "index": 0], pause(800), dumpStep("shown")])
        let text = try notice("shown")
        for n in 1...5 { XCTAssertTrue(text.contains("\(n).txt"), text) }
        XCTAssertEqual(try dump("shown")["alerts"] as? [String], [])
    }

    /// The tab had edits, its file was deleted, znotes was killed: the text is there, and a new file is asked about.
    func testKillAfterTheFileWasDeleted() throws {
        try write("a.txt", "text")
        let app = try launch(system: "en", [open("a.txt"), ["op": "type", "text": "edit "], ["op": "remove-file", "path": path("a.txt")],
                                            ["op": "notice-wait", "text": "a.txt"], ["op": "session-wait"], ["op": "mark", "path": path("mark")]])
        XCTAssertTrue(appears(path("mark"), from: app, within: 60))
        kill(app.processIdentifier, SIGKILL)
        app.waitUntilExit()

        try write("a.txt", "theirs")
        try run([["op": "save"], pause(300), dumpStep("kept")], answers: "overwrite=second")
        XCTAssertEqual(tabs(try dump("kept")).map { $0["text"] as? String }, ["edit text"])
        XCTAssertEqual(try dump("kept")["alerts"] as? [String], ["overwrite"])
        XCTAssertEqual(read("a.txt"), "theirs")
        try run([["op": "save"], pause(300)], answers: "overwrite=first")
        XCTAssertEqual(read("a.txt"), "edit text")
    }

    /// Killed right after a file without edits was deleted: only the session has its text.
    func testTextOfADeletedFileIsInTheSession() throws {
        try write("a.txt", "text")
        try run([open("a.txt"), pause(300), ["op": "remove-file", "path": path("a.txt")], ["op": "notice-wait", "text": "a.txt"], dumpStep("now")])
        XCTAssertEqual(try notice("now"), "File deleted or renamed: a.txt. The text is still in the tab.")
        try run([["op": "save"], pause(300), dumpStep("next")])
        XCTAssertEqual(read("a.txt"), "text", "no question: nothing is at its place")
        XCTAssertEqual(try dump("next")["alerts"] as? [String], [])
    }

    func testReplacementByAnotherEditor() throws {
        try write("a.txt", "text")
        try write("a.tmp", "new version")
        try run([open("a.txt"), pause(300), ["op": "move-file", "path": path("a.tmp"), "text": path("a.txt")],
                 ["op": "text-wait", "text": "new version"], pause(700) /* no message about a missing file comes */, dumpStep("now")],
                answers: "changedOnDisk=second")
        XCTAssertEqual(try notice("now"), "")
        XCTAssertEqual(tabs(try dump("now")).map { $0["text"] as? String }, ["new version"])
    }
}
