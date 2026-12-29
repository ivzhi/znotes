import XCTest

/// End-to-end: the folder tree in the real app, over restarts, with the terminal and the Markdown panel.
final class FolderTreeE2ETests: LanguageE2ECase {
    private var files: String { path("files") }

    override func setUpWithError() throws {
        try super.setUpWithError()
        // As the app names its files: `/var/…`, not `/private/var/…`.
        root = root.standardizedFileURL
        try FileManager.default.createDirectory(atPath: files, withIntermediateDirectories: true)
        try save(#"{"settingsVersion":1,"terminal":{"shell":"/bin/bash"}}"#)
    }

    @discardableResult
    private func file(_ name: String, _ text: String = "text") throws -> String {
        try Data(text.utf8).write(to: URL(fileURLWithPath: files + "/" + name))
        return files + "/" + name
    }

    @discardableResult
    private func folder(_ name: String) throws -> String {
        try FileManager.default.createDirectory(atPath: files + "/" + name, withIntermediateDirectories: true)
        return files + "/" + name
    }

    private func step(_ op: String, _ fields: [String: Any] = [:]) -> [String: Any] { fields.merging(["op": op]) { a, _ in a } }
    private func dumpStep(_ name: String) -> [String: Any] { step("dump", ["path": path(name)]) }

    private func run(_ steps: [[String: Any]], env: [String: String] = [:], line: UInt = #line) throws {
        let app = try launch(system: "en", steps + [step("quit")], env: env.merging(["ZNOTES_TEST_ALERT_ANSWER": "first"]) { a, _ in a })
        XCTAssertTrue(wait(60) { !app.isRunning }, "the app did not quit", line: line)
        XCTAssertEqual(app.isRunning ? -1 : app.terminationStatus, 0, "a step timed out", line: line)
    }

    private func part(_ key: String, _ name: String) throws -> [String: Any] {
        try XCTUnwrap((dump(name)["windows"] as? [[String: Any]])?.first?[key] as? [String: Any])
    }

    private func rows(_ name: String) throws -> [String] {
        try (part("tree", name)["rows"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String ?? $0["pager"] as? String }
    }

    /// AC-11, NFR-1.
    func testTreeSurvivesKill9() throws {
        let a = try folder("a"), b = try folder("a/b"), x = try file("a/b/x.txt"), open = try file("open.txt")
        let app = try launch(system: "en", [
            step("dump", ["path": path("first.json")]), step("open", ["path": open]), step("tree-toggle"), step("tree-wait", ["path": open, "name": "open"]),
            step("tree-expand", ["path": a]), step("tree-wait", ["path": b]), step("tree-expand", ["path": b]), step("tree-wait", ["path": x]),
            step("tree-size", ["size": 333]), step("session-wait"), step("mark", ["path": path("ready")]), step("wait", ["ms": 60_000]), // killed meanwhile
        ])
        XCTAssertTrue(wait(60) { FileManager.default.fileExists(atPath: self.path("ready")) })
        kill(app.processIdentifier, SIGKILL)
        app.waitUntilExit()
        XCTAssertEqual(try part("tree", "first.json")["created"] as? Bool, false, "nothing is made or read before it is opened")
        try run([step("tree-wait", ["path": x]), step("tree-wait", ["path": open, "name": "open"]), dumpStep("after.json")])
        let tree = try part("tree", "after.json")
        XCTAssertEqual(try XCTUnwrap(tree["width"] as? Double), 333, accuracy: 1)
        XCTAssertEqual((tree["expanded"] as? [String])?.suffix(2), [a, b])
        XCTAssertEqual(tree["selected"] as? [String], [], "where it was, not at the file")
        XCTAssertEqual(try XCTUnwrap(part("toolbar", "after.json")["tabBarMinX"] as? Double), 334, accuracy: 1, "the tabs are next to it")
    }

    /// AC-17, AC-20: the columns, the order and the favorite folders after a restart, in every window.
    func testViewAndFavoritesSurviveARestart() throws {
        let a = try folder("a"), x = try file("x.txt")
        try run([step("open", ["path": x]), step("tree-toggle"), step("tree-size", ["size": 500]), step("tree-wait", ["path": x]),
                 step("tree-column", ["name": "modified"]), step("tree-column", ["name": "size"]), step("tree-sort", ["name": "size"]),
                 step("tree-favorite", ["path": a]), step("wait", ["ms": 300])])
        try run([step("tree-wait", ["path": x]), dumpStep("after.json")])
        let tree = try part("tree", "after.json")
        XCTAssertEqual(tree["columns"] as? [String], ["modified", "size"])
        XCTAssertEqual(tree["sort"] as? String, "size")
        XCTAssertEqual((tree["favorites"] as? [[String: Any]])?.compactMap { $0["path"] as? String }, [a])
    }

    /// Sessions of older versions, and a damaged part about the tree.
    func testSessionWithoutTheTreeAndWithADamagedOne() throws {
        let a = try file("a.txt", "saved")
        try run([step("open", ["path": a]), step("new"), step("type", ["text": "typed"]), step("wait", ["ms": 100])])
        let journal = root.appendingPathComponent("support/session/session.json")
        for (n, value) in ([nil, "broken", ["width": "x", "expanded": 5, "collapsed": false]] as [Any?]).enumerated() {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
            var windows = try XCTUnwrap(json["windows"] as? [[String: Any]])
            XCTAssertNotNil(windows[0]["tree"])
            windows[0]["tree"] = value
            json["windows"] = windows
            try JSONSerialization.data(withJSONObject: json).write(to: journal)
            try run([step("wait", ["ms": 200]), dumpStep("\(n).json")])
            XCTAssertEqual(try tabs(dump("\(n).json")).map { $0["text"] as? String }, ["saved", "typed"], "\(n)")
            XCTAssertEqual(try part("tree", "\(n).json")["shown"] as? Bool, n == 2, "\(n)")
        }
    }

    /// AC-22, and the same with a folder.
    func testDraggingToTheTerminal() throws {
        let a = try file("a.txt"), b = try file("мой файл.txt"), sub = try folder("моя папка"), inside = try file("моя папка/inside.txt")
        // The end of the last name: a space at the end of a row does not show, and й may be two characters.
        // Not a text that is there before: the path of the first drag stays on the screen, with `/var/folders/` in it.
        func typed(_ path: String) -> [String: Any] { step("console-wait-for", ["text": path, "name": "joined"]) }
        // The first `ls` tells that it ran by a file; the prompt after it by the marker.
        try run([
            step("open", ["path": a]), step("tree-toggle"), step("tree-wait", ["path": b]),
            step("console-toggle"), step("console-send", ["text": "PS1='$ '; clear; echo __ZN_OK''_1__\n"]), step("console-wait-for", ["text": "__ZN_OK_1__"]),
            step("console-send", ["text": "ls "]), step("tree-select", ["paths": [a, b]]), step("tree-drag", ["name": "terminal"]),
            typed("л.txt"),
            dumpStep("before.json"),
            step("console-send", ["text": " > '\(path("two"))'; echo __ZN_OK''_2__\n"]), step("console-wait-for", ["text": "__ZN_OK_2__"]),
            step("console-send", ["text": "ls "]), step("tree-select", ["paths": [sub]]), step("tree-drag", ["name": "terminal"]), typed("папка"),
            step("console-send", ["text": " > '\(path("folder"))'; echo __ZN_OK''_3__\n"]), step("console-wait-for", ["text": "__ZN_OK_3__"]),
            dumpStep("after.json"),
        ])
        let before = try XCTUnwrap(part("console", "before.json")["activeText"] as? String).replacingOccurrences(of: "\n", with: "")
        XCTAssertTrue(before.contains("a.txt "), before)
        XCTAssertFalse(before.contains("No such file"))
        let screen = try part("console", "after.json")["activeText"] as? String ?? ""
        let two = try String(contentsOfFile: path("two"), encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(two), [a, b], "exactly the two files, after ↩\n\(screen)")
        XCTAssertEqual(try String(contentsOfFile: path("folder"), encoding: .utf8), "inside.txt\n", screen)
        for f in [a, b, inside] { XCTAssertTrue(FileManager.default.fileExists(atPath: f)) }
        XCTAssertEqual(try dump("after.json")["alerts"] as? [String], [], "nothing is moved and nothing is asked")
    }

    /// AC-15 in the app, AC-9.
    func testDroppingOnTheEditorAndChangesFromOutside() throws {
        let a = try file("a.txt"), b = try file("b.txt"), c = try file("c.txt")
        try run([
            step("open", ["path": a]), step("tree-toggle"), step("tree-wait", ["path": c]), step("tree-select", ["paths": [a, b, c]]),
            step("tree-drag", ["name": "editor"]), step("tree-wait", ["path": c, "name": "open"]), dumpStep("d.json"),
            step("write-file", ["path": files + "/new.txt", "text": ""]), step("tree-wait", ["path": files + "/new.txt", "timeout": 2.0]),
            step("remove-file", ["path": files + "/new.txt"]), step("tree-wait", ["path": files + "/new.txt", "text": "gone", "timeout": 3.0]),
        ])
        XCTAssertEqual(try tabs(dump("d.json")).compactMap { $0["path"] as? String }, [a, b, c])
    }

    /// NFR-2: 10 000 files.
    func testBigFolderDoesNotStopTheWindow() throws {
        let big = try folder("big")
        for i in 0..<10_000 { XCTAssertTrue(FileManager.default.createFile(atPath: "\(big)/file \(i).txt", contents: nil)) }
        try run([
            step("open", ["path": try file("a.txt")]), step("tree-toggle"), step("tree-wait", ["path": big]), step("wait", ["ms": 500]),
            step("mark", ["path": path("start")]), step("measure-main-latency-start"), step("tree-expand", ["path": big]),
            step("tree-wait", ["path": big + "/file 0.txt"]), step("mark", ["path": path("shown")]),
            step("tree-page", ["path": big, "name": "files", "index": 99]), step("tree-wait", ["path": big + "/file 9999.txt"]),
            step("measure-main-latency-stop"), dumpStep("d.json"),
        ])
        func time(_ name: String) throws -> Double { try XCTUnwrap(Double(String(contentsOfFile: path(name), encoding: .utf8))) }
        XCTAssertLessThan(try time("shown") - time("start"), 2, "1 s in a release build")
        // Not milliseconds: a slow or a busy machine must not fail this.
        let work = try XCTUnwrap(dump("d.json")["mainLatencyLongestTurnWork"] as? Double)
        let place = try XCTUnwrap(dump("d.json")["mainLatencyLongestTurnPlace"] as? String)
        print("znotes e2e: big folder, longest turn of the main thread: \(Int(work)) units of work, \(place)")
        XCTAssertLessThan(work, 100, "usually 10 – 35; reading the folder here takes 170 and more")
        XCTAssertEqual(try rows("d.json").filter { $0.hasPrefix(big + "/") }.count, 100)
    }

    /// AC-8 and the window of 420 pt, with the panel of Markdown, also after a restart.
    func testTreeAndMarkdownPanel() throws {
        let plugins = ["ZNOTES_BUILTIN_PLUGINS_DIR": try builtinPlugins(markdown: true)]
        let note = try file("a.md", "# title")
        let click = step("toolbarClick", ["name": "split"])
        try run([
            step("window-width", ["size": 900.0]), step("open", ["path": note]), click, step("tree-toggle"), step("tree-wait", ["path": note]), dumpStep("wide.json"),
            step("window-width", ["size": 420.0]), dumpStep("tree.json"), click, dumpStep("panel.json"),
            step("tree-toggle"), dumpStep("tree2.json"), click,
        ], env: plugins)
        try run([step("wait", ["ms": 500]), dumpStep("restart.json"), step("window-width", ["size": 900.0]), step("tree-wait", ["path": note]), dumpStep("wide2.json")],
                env: plugins)
        for (name, tree, panel) in [("wide", true, true), ("tree", true, false), ("panel", false, true), ("tree2", true, false),
                                    ("restart", false, true), ("wide2", true, true)] {
            let t = try part("tree", name + ".json"), p = try part("panel", name + ".json")
            XCTAssertEqual(t["shown"] as? Bool, tree, name)
            XCTAssertEqual(p["visible"] as? Bool, panel, name)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(p["editorWidth"] as? Double), 100, "\(name): there is room to type")
        }
        XCTAssertEqual(try XCTUnwrap(part("tree", "wide2.json")["width"] as? Double), 220, accuracy: 1)
    }
}
