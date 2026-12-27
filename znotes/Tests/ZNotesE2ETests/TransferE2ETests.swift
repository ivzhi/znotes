import XCTest

/// End-to-end: `kill -9` at every step of moving a file in the folder tree. After the next launch the edits are in the tab,
/// the saved version is whole at one place at least, and nothing temporary is left.
final class TransferE2ETests: LanguageE2ECase {
    private func step(_ op: String, _ fields: [String: Any] = [:]) -> [String: Any] { fields.merging(["op": op]) { a, _ in a } }

    /// One znotes with a folder of its own: several run at the same time.
    private struct Case {
        let point: String
        let folder: String
        /// Where the file goes.
        let to: String
        var a: String { folder + "/a.txt" }
        var moved: String { to + "/a.txt" }
        var support: String { folder + "/support" }
        var trash: String { folder + "/trash" }
    }

    private var disk: DiskImage?

    override func setUpWithError() throws {
        try super.setUpWithError()
        // As the app names its files: `/var/…`, not `/private/var/…`.
        root = root.standardizedFileURL
    }

    override func tearDownWithError() throws {
        disk?.detach()
        try super.tearDownWithError()
    }

    private func attach() throws -> String {
        let mount = path("disk")
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
        disk = try DiskImage(at: mount)
        return mount
    }

    private func make(_ point: String, to disk: String? = nil, replaces: Bool = false) throws -> Case {
        let folder = path(point), c = Case(point: point, folder: folder, to: disk.map { $0 + "/" + point } ?? folder + "/x")
        for f in [c.support, c.trash, c.to] { try FileManager.default.createDirectory(atPath: f, withIntermediateDirectories: true) }
        try Data("text".utf8).write(to: URL(fileURLWithPath: c.a))
        if replaces { try Data("old".utf8).write(to: URL(fileURLWithPath: c.moved)) }
        return c
    }

    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    private func names(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { !$0.hasPrefix("._") }.sorted()
    }

    private func start(_ c: Case, _ steps: [[String: Any]], kill: Bool = false) throws -> Process {
        var env = ["ZNOTES_SUPPORT_DIR": c.support, "ZNOTES_TEST_TRASH": c.trash, "ZNOTES_TEST_ALERT_ANSWER": "fileNameTaken=third,first"]
        env["ZNOTES_TEST_KILL_AT"] = kill ? c.point : nil
        env["ZNOTES_TEST_SESSION_DELAY"] = kill ? nil : "50"
        return try launch(system: "en", steps, env: env)
    }

    private func finish(_ apps: [(Case, Process)], killed: Bool, line: UInt = #line) {
        for (c, app) in apps {
            XCTAssertTrue(wait(60) { !app.isRunning }, c.point, line: line)
            guard !app.isRunning else { continue }
            XCTAssertEqual(app.terminationReason == .uncaughtSignal && app.terminationStatus == SIGKILL, killed, c.point, line: line)
            if !killed { XCTAssertEqual(app.terminationStatus, 0, "\(c.point): a step timed out", line: line) }
        }
    }

    /// The file has unsaved changes, and so has the one it replaces; then cut, paste and `kill -9`; then the next launch.
    private func crash(_ cases: [Case], replaces: Bool = false, line: UInt = #line) throws {
        finish(try cases.map { c in
            var steps: [[String: Any]] = replaces ? [step("open", ["path": c.moved]), step("type", ["text": "edit "])] : []
            steps += [step("open", ["path": c.a]), step("type", ["text": "edit "]), step("session-wait"), step("tree-toggle"), step("tree-wait", ["path": c.a])]
            if !c.to.hasPrefix(c.folder) { steps += [step("tree-expand", ["path": path("disk")])] }
            steps += [step("tree-wait", ["path": c.to]), step("tree-cut", ["path": c.a]), step("tree-paste", ["path": c.to]), step("wait", ["ms": 20_000]) /* killed meanwhile */]
            return (c, try start(c, steps, kill: true))
        }, killed: true, line: line)
        for c in cases { // AC-35: the saved version, whole
            XCTAssertTrue([read(c.a), read(c.moved)].contains("text"), c.point, line: line)
        }
        finish(try cases.map { c in
            (c, try start(c, [step("notice-wait"), step("session-wait"), step("dump", ["path": c.folder + "/dump.json"]), step("save"), step("wait", ["ms": 300]), step("quit")]))
        }, killed: false, line: line)
    }

    /// `happened`: the tab is at the new place.
    private func check(_ c: Case, happened: Bool, others: Int = 0, line: UInt = #line) throws {
        let d = try dump("\(c.point)/dump.json"), place = happened ? c.moved : c.a
        let tab = try XCTUnwrap(tabs(d).first { $0["path"] as? String == place }, "\(c.point): \(tabs(d))", line: line)
        XCTAssertEqual(tab["text"] as? String, "edit text", c.point, line: line)
        XCTAssertEqual(tab["dirty"] as? Bool, true, c.point, line: line)
        XCTAssertEqual((d["windows"] as? [[String: Any]])?.compactMap { $0["notice"] as? String }.joined(), "", c.point, line: line)
        XCTAssertEqual(d["alerts"] as? [String], [], "\(c.point): nothing is said about changed files", line: line)
        XCTAssertEqual(read(place), "edit text", "\(c.point): ⌘S", line: line)
        XCTAssertEqual(names(c.to).filter { $0.hasPrefix(".") }, [], "\(c.point): temporary files", line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.support + "/session/moves.json"), c.point, line: line)
    }

    func testKillWhileMoving() throws {
        let cases = try ["journal", "renamed", "session"].map { try make($0) }
        try crash(cases)
        for c in cases {
            try check(c, happened: c.point != "journal")
            XCTAssertEqual(names(c.to) + names(c.folder).filter { $0 == "a.txt" }, ["a.txt"], "\(c.point): one file")
        }
    }

    func testKillWhileMovingToAnotherDisk() throws {
        let mount = try attach(), cases = try ["copying", "copied", "reserved", "placed", "renamed", "session"].map { try make($0, to: mount) }
        try crash(cases)
        for c in cases {
            try check(c, happened: ["renamed", "session"].contains(c.point))
            // The copy was ready and the old file not deleted yet: two whole files, the tab is at the old one.
            XCTAssertEqual(names(c.to), ["placed", "renamed", "session"].contains(c.point) ? ["a.txt"] : [], c.point)
            if c.point == "placed" { XCTAssertEqual(read(c.moved), "text") }
            XCTAssertEqual(FileManager.default.fileExists(atPath: c.a), !["renamed", "session"].contains(c.point), c.point)
        }
    }

    /// The replaced file is open with edits as well: they are in its tab, which has no file or still has its own.
    private func checkReplaced(_ cases: [Case], line: UInt = #line) throws {
        for c in cases {
            let isMoved = ["renamed", "session"].contains(c.point)
            try check(c, happened: isMoved, line: line)
            let old = try XCTUnwrap(tabs(try dump("\(c.point)/dump.json")).first { $0["text"] as? String == "edit old" }, c.point, line: line)
            XCTAssertEqual(old["title"] as? String, "a.txt", c.point, line: line)
            XCTAssertEqual(old["dirty"] as? Bool, true, c.point, line: line)
            XCTAssertNil(old["path"], c.point, line: line)
            // Its saved version is in one place.
            let inTrash = c.point != "released" && c.point != "copied"
            XCTAssertEqual(read(c.trash + "/a.txt"), inTrash ? "old" : nil, c.point, line: line)
            XCTAssertEqual(read(c.moved), isMoved ? "edit text" : inTrash ? (c.point == "placed" ? "text" : nil) : "old", c.point, line: line)
        }
    }

    func testKillWhileReplacing() throws {
        let cases = try ["released", "trashed", "renamed", "session"].map { try make($0, replaces: true) }
        try crash(cases, replaces: true)
        try checkReplaced(cases.filter { $0.point != "session" })
        // `session` is also reached when the released tab is written: nothing has a new path then.
        let c = try XCTUnwrap(cases.last)
        XCTAssertTrue(tabs(try dump("session/dump.json")).contains { $0["text"] as? String == "edit old" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.support + "/session/moves.json"))
    }

    func testKillWhileReplacingOnAnotherDisk() throws {
        let mount = try attach(), cases = try ["released", "trashed", "placed", "renamed"].map { try make($0, to: mount, replaces: true) }
        try crash(cases, replaces: true)
        try checkReplaced(cases)
    }
}
