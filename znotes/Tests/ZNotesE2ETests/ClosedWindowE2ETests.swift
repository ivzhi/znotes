import Foundation
import XCTest

/// End-to-end: closing a window keeps its tabs. They come back by a click on the Dock, at the next launch and after `kill -9`.
final class ClosedWindowE2ETests: XCTestCase {
    private var root: URL!
    private var launched: [Process] = []
    private let close: [String: Any] = ["op": "action", "name": "closeWindow:"]
    private let reopen: [String: Any] = ["op": "reopen"]
    private let settle: [String: Any] = ["op": "wait", "ms": 400]
    private let dontSave = "closeWindowWithChangedFiles=third"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-closed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for p in launched where p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path("locked"))
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Everything comes back

    /// A file scrolled away from the start with a selection (on the screen), an edited file, a tab without a name, a terminal.
    private func threeTabs() throws -> [[String: Any]] {
        let long = try file("long.txt", (0..<400).map { "line \($0)" }.joined(separator: "\n"))
        let edited = try file("edited.txt", "on disk")
        return [["op": "open", "path": long], ["op": "open", "path": edited], ["op": "type", "text": "edit "],
                ["op": "new"], ["op": "type", "text": "no name"],
                ["op": "select-tab", "index": 0], ["op": "select", "range": [1500, 4]], ["op": "scroll", "at": 0.5],
                ["op": "panel-size", "size": 170], ["op": "console-send", "text": "cd '\(root.path)'\n"],
                ["op": "console-wait-cwd", "path": root.path], settle]
    }

    func testDockBringsTheWindowBackAsItWas() throws {
        var steps = try threeTabs() + [dump("0")]
        for i in 1...3 { steps += [close, dump("closed"), reopen, settle, dump("\(i)")] }
        try run(steps, answers: dontSave)
        try run([settle, dump("4")])

        let first = try state("0")
        XCTAssertEqual(first.tabs.map(\.text).dropFirst(), ["edit on disk", "no name"])
        XCTAssertGreaterThan(first.tabs[0].top.first ?? 0, 100)
        XCTAssertEqual(first.tabs[0].selection, [1500, 4])
        XCTAssertEqual(first.panelHeight, 170, accuracy: 1)
        XCTAssertEqual(try windows("closed").count, 0)
        for name in ["1", "2", "3", "4"] { assertSame(try state(name), first, name) }
        XCTAssertEqual(try String(contentsOfFile: path("edited.txt"), encoding: .utf8), "on disk")
    }

    func testUndoWorksInAWindowThatCameBack() throws {
        let file = try file("a.txt", "a")
        try run([["op": "open", "path": file], ["op": "type", "text": "edit "], close, reopen, dump("back"),
                 ["op": "action", "name": "undo:"], dump("undone")], answers: dontSave)
        XCTAssertEqual(try texts("back"), [["edit a"]])
        XCTAssertEqual(try texts("undone"), [["a"]])
    }

    func testClosedWindowComesBackAfterQuitAndKill() throws {
        for (name, wait) in [("quit", nil), ("killed", 0.0), ("killed later", 2.0)] as [(String, Double?)] {
            try? FileManager.default.removeItem(atPath: path("support/session"))
            let steps = try threeTabs() + [["op": "session-wait"], dump("before"), close]
            if let wait {
                try? FileManager.default.removeItem(atPath: path("mark"))
                let p = try launch(steps + [["op": "mark", "path": path("mark")]], answers: dontSave)
                XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: self.path("mark")) }, name)
                Thread.sleep(forTimeInterval: wait) // longer than the usual delay of the session writer, which the kill must not hurt
                kill(p.processIdentifier, SIGKILL)
                p.waitUntilExit()
            } else {
                try run(steps, answers: dontSave)
            }
            try run([settle, dump("after")])
            assertSame(try state("after"), try state("before"), name)
        }
    }

    func testAllWindowsComeBackAtTheNextLaunch() throws {
        let file = try file("a.txt", "a")
        try run([["op": "open", "path": file], ["op": "new"], ["op": "type", "text": "first"],
                 ["op": "action", "name": "newWindow:"], ["op": "type", "text": "second", "window": 1],
                 ["op": "action", "name": "closeWindow:", "window": 0], dump("one")])
        XCTAssertEqual(try texts("one"), [["second"]])
        try run([dump("both")])
        XCTAssertEqual(try texts("both"), [["a", "first"], ["second"]])
        XCTAssertEqual(try titles("both"), [["a.txt", "Untitled 1"], ["Untitled 2"]])
    }

    func testDockBringsAllClosedWindowsBack() throws {
        let newWindow: [String: Any] = ["op": "action", "name": "newWindow:"]
        let closeWindow = { (i: Int) -> [String: Any] in ["op": "action", "name": "closeWindow:", "window": i] }
        try run([["op": "type", "text": "first"], newWindow, ["op": "type", "text": "second", "window": 1],
                 newWindow, ["op": "type", "text": "third", "window": 2],
                 closeWindow(1), closeWindow(0), closeWindow(0), ["op": "wait", "ms": 300], reopen, dump("back")])
        XCTAssertEqual(try texts("back"), [["second"], ["first"], ["third"]], "in the order of closing")
        try run([dump("next")])
        XCTAssertEqual(try texts("next"), [["second"], ["first"], ["third"]])
    }

    func testReopenedTabsAreNotDuplicated() throws {
        let file = try file("a.txt", "a")
        try run([["op": "open", "path": file], ["op": "new"], ["op": "type", "text": "one"], ["op": "new"], ["op": "type", "text": "two"],
                 ["op": "action", "name": "newWindow:"], ["op": "type", "text": "other", "window": 1],
                 ["op": "action", "name": "closeWindow:", "window": 0],
                 ["op": "action", "name": "reopenClosedTab:"], ["op": "action", "name": "reopenClosedTab:"], dump("now")])
        XCTAssertEqual(try texts("now"), [["other", "a", "one"]], "from left to right")
        try run([dump("next")])
        XCTAssertEqual(try texts("next"), [["two"], ["other", "a", "one"]])
        XCTAssertEqual(Set(try windows("next").flatMap { $0.tabs.map(\.id) }).count, 4)
    }

    func testWindowWithEmptyTabsOnlyIsForgotten() throws {
        try run([["op": "new"], close, dump("closed"), ["op": "wait", "ms": 300], reopen, dump("again")])
        XCTAssertEqual(try windows("closed").count, 0)
        XCTAssertEqual(try titles("again"), [["Untitled 1"]])
    }

    // MARK: Files

    func testFileOfAClosedWindowOpensWithItsEdits() throws {
        let file = try file("a.txt", "a"), edit: [[String: Any]] = [["op": "open", "path": file], ["op": "type", "text": "edit "]]
        // Another window is open: the tab moves there.
        try run(edit + [["op": "action", "name": "newWindow:"], ["op": "type", "text": "other", "window": 1],
                        ["op": "action", "name": "closeWindow:", "window": 0], ["op": "open", "path": file], dump("moved")], answers: dontSave)
        XCTAssertEqual(try texts("moved"), [["other", "edit a"]])
        try run([dump("next")])
        XCTAssertEqual(try texts("next"), [["other", "edit a"]])

        // No window is open: the closed one returns, another file becomes its tab.
        try? FileManager.default.removeItem(atPath: path("support/session"))
        let new = try self.file("new.txt", "new")
        try run(edit + [close, ["op": "open", "path": file], dump("same"), close, ["op": "open", "path": new], dump("new")], answers: dontSave)
        XCTAssertEqual(try texts("same"), [["edit a"]])
        XCTAssertEqual(try texts("new"), [["edit a", "new"]])
    }

    /// The file was opened again after its tab with edits was closed: ⌘⇧T shows the edits in place of the unchanged tab.
    func testReopenedEditsReplaceTheUnchangedTab() throws {
        let file = try file("a.txt", "a")
        try run([["op": "open", "path": file], ["op": "type", "text": "edit "], ["op": "action", "name": "closeTab:"], settle,
                 ["op": "open", "path": file], dump("disk"), ["op": "action", "name": "reopenClosedTab:"], dump("edits")],
                answers: "closeUnsavedTab=third")
        XCTAssertEqual(try texts("disk"), [["a"]])
        XCTAssertEqual(try texts("edits"), [["edit a"]])
        XCTAssertEqual(try alerts("disk"), ["closeUnsavedTab"])
    }

    func testFilesChangedWhileTheWindowWasClosed() throws {
        let clean = try file("clean.txt", "one\ntwo\n"), edited = try file("edited.txt", "old"), gone = try file("gone.txt", "gone")
        try run([["op": "open", "path": clean], ["op": "select", "range": [5, 0]], ["op": "open", "path": edited], ["op": "type", "text": "edit "],
                 ["op": "open", "path": gone], ["op": "select-tab", "index": 0], close,
                 ["op": "write-file", "path": clean, "text": "zero\none\ntwo\n"], ["op": "write-file", "path": edited, "text": "changed"],
                 ["op": "remove-file", "path": gone], reopen, settle, dump("back")],
                answers: dontSave + ",changedOnDisk=first")
        let tabs = try XCTUnwrap(windows("back").first).tabs
        XCTAssertEqual(tabs.map(\.text), ["zero\none\ntwo\n", "edit old", "gone"])
        XCTAssertEqual(tabs.map(\.dirty), [false, true, true])
        XCTAssertEqual(tabs[0].selection, [10, 0], "the cursor stays at its text")
        XCTAssertEqual(try alerts("back"), ["closeWindowWithChangedFiles", "changedOnDisk"], "only the tab with edits asks")
        XCTAssertEqual(try String(contentsOfFile: edited, encoding: .utf8), "changed")
    }

    // MARK: The question

    func testAnswersToTheQuestion() throws {
        let a = path("a.txt"), b = path("b.txt")
        for (answer, open, content) in [("first", 0, ["edit a", "edit b"]), ("second", 1, ["a", "b"]), ("third", 0, ["a", "b"])] {
            try? FileManager.default.removeItem(atPath: path("support/session"))
            _ = try (file("a.txt", "a"), file("b.txt", "b"))
            try run([["op": "open", "path": a], ["op": "type", "text": "edit "], ["op": "open", "path": b], ["op": "type", "text": "edit "],
                     ["op": "new"], ["op": "type", "text": "no name"], close, settle, dump("closed"), reopen, dump("back")],
                    answers: "closeWindowWithChangedFiles=" + answer)
            XCTAssertEqual(try windows("closed").count, open, answer)
            XCTAssertEqual(try alerts("closed"), ["closeWindowWithChangedFiles"], answer)
            XCTAssertEqual(try [a, b].map { try String(contentsOfFile: $0, encoding: .utf8) }, content, answer)
            let tabs = try XCTUnwrap(windows("back").first).tabs
            XCTAssertEqual(tabs.map(\.text), ["edit a", "edit b", "no name"], answer)
            XCTAssertEqual(tabs.map(\.dirty), [answer != "first", answer != "first", true], answer)
        }
    }

    func testNoQuestionWithoutChangedFiles() throws {
        let a = try file("a.txt", "a")
        try run([["op": "open", "path": a], ["op": "new"], ["op": "type", "text": "no name"], close, dump("closed")])
        XCTAssertEqual(try windows("closed").count, 0)
        XCTAssertEqual(try alerts("closed"), [])
    }

    /// One file is saved, one was changed by another program, one cannot be written.
    func testWindowStaysOpenWhenAFileIsNotSaved() throws {
        let good = try file("good.txt", "good"), changed = try file("changed.txt", "changed")
        try FileManager.default.createDirectory(atPath: path("locked"), withIntermediateDirectories: true)
        let locked = try file("locked/locked.txt", "locked")
        for (item, mode) in [(locked, 0o444), (path("locked"), 0o555)] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: item)
        }
        let edits = [good, changed, locked].flatMap { [["op": "open", "path": $0], ["op": "type", "text": "edit "]] as [[String: Any]] }
        try run(edits + [["op": "write-file", "path": changed, "text": "theirs"], close, ["op": "wait", "ms": 150], dump("open")],
                answers: "closeWindowWithChangedFiles=first,saveFailed=first,changedOnDisk=first")
        let window = try XCTUnwrap(windows("open").first)
        XCTAssertEqual(Array(try alerts("open").prefix(2)), ["closeWindowWithChangedFiles", "saveFailed"], "one message for both files")
        XCTAssertEqual(window.tabs.map(\.text), ["edit good", "edit changed", "edit locked"])
        XCTAssertEqual(window.tabs.map(\.dirty), [false, true, true])
        XCTAssertEqual(window.activeTab, 1, "the first file that was not saved")
        XCTAssertEqual(try [good, changed, locked].map { try String(contentsOfFile: $0, encoding: .utf8) }, ["edit good", "theirs", "locked"])
    }

    /// Real sheets, no ready answers: another program changes a file while the question about closing is open.
    func testFileChangedDuringTheQuestion() throws {
        let question = "closeWindowWithChangedFiles", wait: [String: Any] = ["op": "wait", "ms": 800] // the closed window stays away
        let answer = { (name: String) -> [String: Any] in ["op": "answer", "name": name] }
        let onScreen = { (name: String) in try XCTUnwrap(self.json(name)["windowsOnScreen"] as? Int, name) }
        func start(_ theirs: String) throws -> [[String: Any]] {
            try? FileManager.default.removeItem(atPath: path("support/session"))
            let a = try file("a.txt", "a"), b = try file("b.txt", "b")
            return [["op": "open", "path": b], ["op": "open", "path": a], ["op": "type", "text": "edit "], close, ["op": "alert-wait", "name": question],
                    ["op": "write-file", "path": path(theirs), "text": "theirs"], ["op": "disk-wait", "path": path(theirs)], dump("asked")]
        }

        // Don't Save: the window goes away at once, the clean tab comes back with the new text.
        try run(try start("b.txt") + [answer("third"), wait, dump("closed"), reopen, settle, dump("back")])
        XCTAssertEqual(try alerts("asked"), [question])
        XCTAssertEqual(try windows("closed").count, 0)
        XCTAssertEqual(try onScreen("closed"), 0)
        XCTAssertEqual(try texts("back"), [["theirs", "edit a"]])
        XCTAssertEqual(try onScreen("back"), 1)
        XCTAssertEqual(try alerts("back"), [question])

        // Save: the same.
        try run(try start("b.txt") + [answer("first"), wait, dump("closed"), reopen, settle, dump("back")])
        XCTAssertEqual(try onScreen("closed"), 0)
        XCTAssertEqual(try texts("back"), [["theirs", "edit a"]])
        XCTAssertEqual(try String(contentsOfFile: path("a.txt"), encoding: .utf8), "edit a")

        // Cancel: the question about the changed file comes now.
        try run(try start("b.txt") + [answer("second"), dump("open"), answer("second"), dump("reloaded")])
        XCTAssertEqual(try alerts("open"), [question, "changedOnDisk"])
        XCTAssertEqual(try onScreen("open"), 1)
        XCTAssertEqual(try texts("reloaded"), [["theirs", "edit a"]])

        // The edited file itself changed: Save fails, and then the user chooses the version.
        try run(try start("a.txt") + [answer("first"), dump("failed"), answer("first"), dump("open"), answer("second"), dump("reloaded")])
        XCTAssertEqual(try alerts("failed"), [question, "saveFailed"])
        XCTAssertEqual(try alerts("open"), [question, "saveFailed", "changedOnDisk"])
        XCTAssertEqual(try texts("open"), [["b", "edit a"]])
        XCTAssertEqual(try texts("reloaded"), [["b", "theirs"]])
        XCTAssertEqual(try String(contentsOfFile: path("a.txt"), encoding: .utf8), "theirs")
    }

    func testQuitQuestionWhenTurnedOn() throws {
        for (answer, quits, content) in [("first", true, "edit a"), ("second", false, "a"), ("third", true, "a")] {
            try? FileManager.default.removeItem(atPath: path("support/session"))
            _ = try file("support/settings.json", #"{"settingsVersion":1,"askToSaveOnQuit":true}"#)
            let a = try file("a.txt", "a")
            try? FileManager.default.removeItem(atPath: path("still.json"))
            let p = try launch([["op": "type", "text": "no name"], ["op": "open", "path": a], ["op": "type", "text": "edit "], ["op": "quit"], dump("still")],
                               answers: "quitWithUnsavedDocuments=" + answer)
            XCTAssertTrue(waitUntil { !p.isRunning || FileManager.default.fileExists(atPath: self.path("still.json")) })
            XCTAssertEqual(!FileManager.default.fileExists(atPath: path("still.json")), quits, answer)
            if p.isRunning { kill(p.processIdentifier, SIGTERM); p.waitUntilExit() }
            XCTAssertEqual(try String(contentsOfFile: a, encoding: .utf8), content, answer)
            try run([dump("next")], answers: "quitWithUnsavedDocuments=third")
            XCTAssertEqual(try texts("next"), [["no name", "edit a"]], answer)
        }
        // A file that cannot be saved cancels quitting; tabs without a file do not ask.
        try? FileManager.default.removeItem(atPath: path("support/session"))
        let a = try file("a.txt", "a")
        let p = try launch([["op": "open", "path": a], ["op": "type", "text": "edit "], ["op": "write-file", "path": a, "text": "theirs"],
                            ["op": "quit"], dump("failed")], answers: "first")
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: self.path("failed.json")) })
        XCTAssertTrue(p.isRunning)
        XCTAssertEqual(Array(try alerts("failed").prefix(2)), ["quitWithUnsavedDocuments", "saveFailed"])
        XCTAssertEqual(try String(contentsOfFile: a, encoding: .utf8), "theirs")
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
        try? FileManager.default.removeItem(atPath: path("support/session"))
        try run([["op": "type", "text": "no name"]])
    }

    // MARK: Without windows

    func testShortcutsWithoutWindows() throws {
        let key = { (name: String) -> [String: Any] in ["op": "main-menu-key", "name": name] }
        try run([["op": "type", "text": "x"], key("cmd+n"), key("cmd+shift+t"), dump("open"),
                 close, key("cmd+n"), dump("new"), close, key("cmd+shift+t"), dump("reopened")])
        XCTAssertEqual(try titles("open"), [["Untitled 1"]], "an open window has its own menu")
        XCTAssertEqual(try titles("new"), [["Untitled 1", "Untitled 2"]])
        XCTAssertEqual(try titles("reopened"), [["Untitled 1", "Untitled 2"]])
    }

    // MARK: Helpers

    private func assertSame(_ now: Window, _ before: Window, _ message: String, line: UInt = #line) {
        XCTAssertEqual(now.tabs, before.tabs, message, line: line)
        XCTAssertEqual(now.activeTab, before.activeTab, message, line: line)
        XCTAssertEqual(now.frame, before.frame, message, line: line)
        XCTAssertEqual(now.folders, before.folders, message, line: line)
        XCTAssertEqual(now.panelHeight, before.panelHeight, accuracy: 1, message, line: line)
    }

    private struct Tab: Equatable {
        var id = "", title = "", text = "", dirty = false, selection: [Int] = []
        /// Line and column of the first row on the screen (only of the shown tab). Not the height: it is an estimate.
        var top: [Int] = []
    }

    private struct Window {
        var tabs: [Tab] = [], activeTab = 0, frame: [Double] = [], folders: [String] = [], panelHeight = 0.0
    }

    private func windows(_ name: String) throws -> [Window] {
        try XCTUnwrap(json(name)["windows"] as? [[String: Any]]).map { w in
            let tabs = (w["tabs"] as? [[String: Any]] ?? []).map { t in
                Tab(id: t["id"] as? String ?? "", title: t["title"] as? String ?? "", text: t["text"] as? String ?? "",
                    dirty: t["dirty"] as? Bool ?? false, selection: t["selection"] as? [Int] ?? [], top: t["top"] as? [Int] ?? [])
            }
            let console = w["console"] as? [String: Any] ?? [:]
            return Window(tabs: tabs, activeTab: w["activeTab"] as? Int ?? -1, frame: w["frame"] as? [Double] ?? [],
                          folders: (console["tabs"] as? [[String: Any]] ?? []).map { $0["cwd"] as? String ?? "" },
                          panelHeight: console["panelHeight"] as? Double ?? -1)
        }
    }

    /// The only window.
    private func state(_ name: String) throws -> Window {
        let all = try windows(name)
        XCTAssertEqual(all.count, 1, name)
        return try XCTUnwrap(all.first, name)
    }

    private func texts(_ name: String) throws -> [[String]] { try windows(name).map { $0.tabs.map(\.text) } }
    private func titles(_ name: String) throws -> [[String]] { try windows(name).map { $0.tabs.map(\.title) } }
    private func alerts(_ name: String) throws -> [String] { try XCTUnwrap(json(name)["alerts"] as? [String]) }
    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }
    private func dump(_ name: String) -> [String: Any] { ["op": "dump", "path": path(name + ".json")] }

    private func json(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path(name + ".json")))) as? [String: Any], name)
    }

    private func file(_ name: String, _ text: String) throws -> String {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path(name)))
        return path(name)
    }

    private func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(60)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        return condition()
    }

    private func run(_ steps: [[String: Any]], answers: String? = nil, line: UInt = #line) throws {
        let p = try launch(steps + [["op": "quit"]], answers: answers)
        XCTAssertTrue(waitUntil { !p.isRunning }, "the app did not quit", line: line)
        if p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        XCTAssertEqual(p.terminationReason, .exit, line: line)
        XCTAssertEqual(p.terminationStatus, 0, "a wait step timed out", line: line)
    }

    private func launch(_ steps: [[String: Any]], answers: String?) throws -> Process {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_LANG"] = "en"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        // The start-up files of a shell run programs just before its prompt. On a loaded machine that is when the app quits: it asks
        // about the running process, and without an answer it would wait forever.
        env["ZNOTES_TEST_ALERT_ANSWER"] = ["quitWithRunningProcesses=first", answers].compactMap { $0 }.joined(separator: ",")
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
