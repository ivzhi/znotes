import XCTest

/// End-to-end: renaming in the folder tree and `kill -9` in the middle of it.
final class RenameE2ETests: LanguageE2ECase {
    private func step(_ op: String, _ fields: [String: Any] = [:]) -> [String: Any] { fields.merging(["op": op]) { a, _ in a } }

    /// One znotes with a folder of its own: several run at the same time.
    private struct Case {
        let name: String
        let folder: String
        var support: String { folder + "/support" }
        var x: String { folder + "/x" }
        var journal: String { support + "/session/moves.json" }
        func read(_ path: String) -> String? { try? String(contentsOfFile: folder + "/" + path, encoding: .utf8) }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        // As the app names its files: `/var/…`, not `/private/var/…`.
        root = root.standardizedFileURL
    }

    private func make(_ name: String) throws -> Case {
        let c = Case(name: name, folder: path(name))
        for f in [c.support, c.x] { try FileManager.default.createDirectory(atPath: f, withIntermediateDirectories: true) }
        try Data("text".utf8).write(to: URL(fileURLWithPath: c.x + "/a.txt"))
        return c
    }

    private func start(_ c: Case, _ steps: [[String: Any]], killAt point: String? = nil, answers: String = "first", env: [String: String] = [:]) throws -> Process {
        var env = env.merging(["ZNOTES_SUPPORT_DIR": c.support, "ZNOTES_TEST_ALERT_ANSWER": answers]) { a, _ in a }
        env["ZNOTES_TEST_KILL_AT"] = point
        return try launch(system: "en", steps, env: env)
    }

    private func finish(_ apps: [(Case, Process)], killed: Bool = false, line: UInt = #line) {
        for (c, app) in apps {
            XCTAssertTrue(wait(60) { !app.isRunning }, c.name, line: line)
            guard !app.isRunning else { continue }
            XCTAssertEqual(app.terminationReason == .uncaughtSignal && app.terminationStatus == SIGKILL, killed, c.name, line: line)
            if !killed { XCTAssertEqual(app.terminationStatus, 0, "\(c.name): a step timed out", line: line) }
        }
    }

    private let points = [("journal", false), ("renamed", true), ("session", true)]

    /// The tab is that of the file on the disk, with its edits, and the journal is gone.
    private func check(_ c: Case, tab: String, dirty: Bool, line: UInt = #line) throws {
        let d = try dump("\(c.name)/dump.json")
        let tabs = tabs(d).filter { $0["path"] != nil }
        XCTAssertEqual(tabs.map { $0["path"] as? String }, [c.folder + "/" + tab], c.name, line: line)
        XCTAssertEqual(tabs.first?["text"] as? String, dirty ? "edit text" : "text", c.name, line: line)
        XCTAssertEqual(tabs.first?["dirty"] as? Bool, dirty, c.name, line: line)
        XCTAssertEqual((d["windows"] as? [[String: Any]])?.compactMap { $0["notice"] as? String }.joined(), "", c.name, line: line)
        XCTAssertEqual(d["alerts"] as? [String], [], c.name, line: line)
        XCTAssertEqual(c.read(tab), dirty ? "edit text" : "text", "\(c.name): saved in the file of the tab", line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.journal), c.name, line: line)
    }

    /// For the runs that are not killed.
    private let soon = ["ZNOTES_TEST_SESSION_DELAY": "50"]

    private func lastRun(_ c: Case) -> [[String: Any]] {
        [step("notice-wait"), step("session-wait"), step("dump", ["path": c.folder + "/dump.json"]), step("save"), step("wait", ["ms": 200]), step("quit")]
    }

    func testKillWhileRenamingAFile() throws {
        for dirty in [true, false] {
            let cases = try points.map { try (make("file-\($0.0)-\(dirty)"), $0.0, $0.1) }
            finish(try cases.map { c, point, _ in
                let a = c.x + "/a.txt"
                return (c, try start(c, [step("open", ["path": a])] + (dirty ? [step("type", ["text": "edit "])] : []) + [
                    step("session-wait"), step("tree-toggle"), step("tree-wait", ["path": a]), step("tree-rename", ["path": a, "text": "b.txt"]),
                    step("wait", ["ms": 20_000]), // killed meanwhile
                ], killAt: point))
            }, killed: true)
            for (c, _, happened) in cases { XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: c.x), [happened ? "b.txt" : "a.txt"], c.name) }
            finish(try cases.map { c, _, _ in (c, try start(c, lastRun(c), env: soon)) })
            for (c, _, happened) in cases {
                try check(c, tab: happened ? "x/b.txt" : "x/a.txt", dirty: dirty)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: c.x).count, 1, "\(c.name): no file at the old path")
            }
        }
    }

    /// The tab is in a closed window: an open one would not let the folder be renamed.
    func testKillWhileRenamingAFolder() throws {
        for dirty in [true, false] {
            let cases = try points.map { try (make("folder-\($0.0)-\(dirty)"), $0.0, $0.1) }
            finish(try cases.map { c, point, _ in
                return (c, try start(c, [step("open", ["path": c.x + "/a.txt"])] + (dirty ? [step("type", ["text": "edit "])] : []) + [
                    step("action", ["name": "newWindow:"]), step("wait", ["ms": 300]), step("action", ["name": "closeWindow:", "window": 0]), step("session-wait"),
                    step("open", ["path": c.support + "/settings.json"]), step("tree-toggle"), step("tree-wait", ["path": c.support + "/settings.json"]),
                    step("tree-rename", ["path": c.x, "text": "y"]), step("wait", ["ms": 20_000]), // killed meanwhile
                ], killAt: point, answers: "closeWindowWithChangedFiles=third"))
            }, killed: true)
            for (c, _, happened) in cases { XCTAssertEqual(c.read(happened ? "y/a.txt" : "x/a.txt"), "text", c.name) }
            finish(try cases.map { c, _, _ in
                (c, try start(c, [step("select-tab", ["index": 0, "window": 0]), step("notice-wait"), step("session-wait"), step("dump", ["path": c.folder + "/dump.json"]),
                                  step("save", ["window": 0]), step("wait", ["ms": 200]), step("quit")], env: soon))
            })
            for (c, _, happened) in cases {
                let d = try dump("\(c.name)/dump.json"), tab = try XCTUnwrap(tabs(d).first, c.name)
                XCTAssertEqual(tab["path"] as? String, c.folder + (happened ? "/y/a.txt" : "/x/a.txt"), c.name)
                XCTAssertEqual(tab["text"] as? String, dirty ? "edit text" : "text", c.name)
                XCTAssertEqual(tab["dirty"] as? Bool, dirty, c.name)
                XCTAssertEqual(c.read(happened ? "y/a.txt" : "x/a.txt"), dirty ? "edit text" : "text", c.name)
                XCTAssertFalse(FileManager.default.fileExists(atPath: c.journal), c.name)
                XCTAssertFalse(FileManager.default.fileExists(atPath: c.folder + (happened ? "/x" : "/y")), c.name)
            }
        }
    }

    /// The Markdown panel goes with the extension; the plugin works on.
    func testMarkdownFileBecomesText() throws {
        let plugins = ["ZNOTES_BUILTIN_PLUGINS_DIR": try builtinPlugins(markdown: true)]
        let c = try make("md"), a = c.x + "/a.md", t = c.x + "/b.txt"
        try Data("# title".utf8).write(to: URL(fileURLWithPath: a))
        finish([(c, try start(c, [
            step("window-width", ["size": 1000.0]), step("open", ["path": a]), step("toolbarClick", ["name": "split"]), step("tree-toggle"), step("tree-wait", ["path": a]),
            step("dump", ["path": path("md.json")]), step("tree-rename", ["path": a, "text": "b.txt"]), step("tree-wait", ["path": t, "name": "open"]),
            step("wait", ["ms": 500]), step("dump", ["path": path("txt.json")]), step("tree-rename", ["path": t, "text": "a.md"]),
            step("tree-wait", ["path": a, "name": "open"]), step("wait", ["ms": 300]), step("toolbarClick", ["name": "split"]), step("wait", ["ms": 300]),
            step("dump", ["path": path("again.json")]), step("quit"),
        ], env: plugins))])
        for (name, shown) in [("md", true), ("txt", false), ("again", true)] {
            let d = try dump(name + ".json"), window = try XCTUnwrap((d["windows"] as? [[String: Any]])?.first)
            XCTAssertEqual((window["panel"] as? [String: Any])?["visible"] as? Bool, shown, "\(name): \(window["panel"] ?? "")")
            XCTAssertEqual(d["alerts"] as? [String], [], name)
            XCTAssertEqual((d["plugins"] as? [[String: Any]])?.first { $0["id"] as? String == "dev.znotes.markdown" }?["loaded"] as? Bool, true, name)
        }
    }
}
