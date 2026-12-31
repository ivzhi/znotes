import Foundation
import XCTest

/// Runs znotes with a folder of its own and a given list of languages in macOS.
class LanguageE2ECase: XCTestCase {
    var root: URL!
    var launched: [Process] = []
    /// Some launch had a script for the run after a restart, so there may be a copy of znotes that is not in `launched`.
    private var restarts = false
    private var home = ""
    var settings: URL { root.appendingPathComponent("support/settings.json") }

    override func setUpWithError() throws {
        // The folder tree goes here from `/`, and it shows a hundred folders of each on a page. In the temporary folder
        // other programs make folders all the time, so the tests share one there with a name that sorts before theirs,
        // as `treeTestFolder` of ZNotesAppTests does.
        root = FileManager.default.temporaryDirectory.appendingPathComponent("!!znotes-tests/zn-l-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
        home = try makeTestHome(in: root)
    }

    override func tearDownWithError() throws {
        if let run = testRun, run.totalFailureCount > 0 { FileHandle.standardOutput.write(Data(launchReport().utf8)) }
        for p in launched where p.isRunning { killAndWait(p) }
        if restarts { endRestartedCopies() }
        try? FileManager.default.removeItem(at: root)
    }

    /// How each launch ended, what it wrote, and the state that a step of a script left when it gave up waiting,
    /// also of the script for the run after a restart.
    func launchReport() -> String {
        launched.enumerated().map { i, p in
            let output = (try? String(contentsOfFile: path("output-\(i).txt"), encoding: .utf8)) ?? ""
            let end = p.isRunning ? "still running" : "ended with \(p.terminationStatus)"
            let states = [("ZNOTES_TEST_SCRIPT", "the script"), ("ZNOTES_TEST_RESTART_SCRIPT", "the script after the restart")].compactMap { key, name in
                p.environment?[key].flatMap { script -> String? in
                    let part = { try? String(contentsOfFile: script + $0, encoding: .utf8) }
                    guard let state = part(".fail.json") else { return nil }
                    return "--- the state when \(name) failed: \(part(".fail.txt") ?? "")\n\(state)\n"
                }
            }
            return "=== launch \(i): \(end)\n\(output)\n" + states.joined()
        }.joined() + "=== end of the launches\n"
    }

    /// The copy that znotes starts when it restarts itself writes its session when it quits, which can be after the test
    /// has all it needs: without waiting for it that would make the folder again after its removal.
    private func endRestartedCopies() {
        // The restart goes through `/bin/sh`, and `ps` does not show the environment of the programs of macOS: for a moment
        // the list can be empty although the next copy is still to start. So it has to stay empty for a while.
        var lastSeen = Date()
        let ended = wait(10) {
            if !processesOfTheTest().isEmpty { lastSeen = Date() }
            return Date().timeIntervalSince(lastSeen) > 0.5
        }
        if !ended { processesOfTheTest().forEach { kill($0, SIGKILL) } }
    }

    /// The processes that have the folder of znotes of this test in their environment.
    private func processesOfTheTest() -> [pid_t] {
        let ps = Process(), out = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axww", "-E", "-o", "pid=,command="]
        ps.standardOutput = out
        guard (try? ps.run()) != nil else { return [] }
        let list = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        return list.split(separator: "\n").filter { $0.contains("ZNOTES_SUPPORT_DIR=\(root.path)/") }
            .compactMap { $0.split(separator: " ").first.flatMap { pid_t($0) } }
    }

    func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    /// The plugins that come with znotes, put where the app looks for them. The languages, and the Markdown plugin when `markdown`.
    func builtinPlugins(markdown: Bool = false) throws -> String {
        let plugins = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("plugins")
        let out = root.appendingPathComponent("shipped")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for name in try FileManager.default.contentsOfDirectory(atPath: plugins.path) where name.hasPrefix("lang-") && name != "lang-template" {
            try FileManager.default.copyItem(at: plugins.appendingPathComponent(name), to: out.appendingPathComponent(name))
        }
        guard markdown else { return out.path }
        let dist = plugins.appendingPathComponent("markdown/dist/dev.znotes.markdown")
        guard FileManager.default.fileExists(atPath: dist.path) else {
            if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the Markdown plugin is not built") }
            throw XCTSkip("the Markdown plugin is not built (plugins/markdown/build.sh)")
        }
        try FileManager.default.copyItem(at: dist, to: out.appendingPathComponent("dev.znotes.markdown"))
        return out.path
    }

    func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    func write(_ steps: [[String: Any]]) throws -> String {
        let p = path("script-\(UUID().uuidString.prefix(6)).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: URL(fileURLWithPath: p))
        return p
    }

    /// `system`: the list of languages in macOS, `region`: its region settings, such as `ru_RU`. `restart`: the script of the run after the restart.
    @discardableResult
    func launch(system: String, _ steps: [[String: Any]], restart: [[String: Any]]? = nil, env extra: [String: String] = [:],
                region: String? = nil) throws -> Process {
        let p = Process()
        p.executableURL = try binary()
        p.arguments = ["-AppleLanguages", "(\(system))"] + (region.map { ["-AppleLocale", $0] } ?? [])
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("ZNOTES_") }
        env["HOME"] = home
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_TEST_SCRIPT"] = try write(steps)
        if let restart {
            env["ZNOTES_TEST_RESTART_SCRIPT"] = try write(restart)
            restarts = true
        }
        extra.forEach { env[$0.key] = $0.value }
        p.environment = env
        // Shown when the test fails, see `launchReport`.
        let output = path("output-\(launched.count).txt")
        try Data().write(to: URL(fileURLWithPath: output))
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: output))
        defer { try? handle.close() }
        p.standardOutput = handle
        p.standardError = handle
        try p.run()
        launched.append(p)
        return p
    }

    func wait(_ timeout: TimeInterval = 30, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        return condition()
    }

    func dump(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        var json: [String: Any]?
        let found = wait {
            json = FileManager.default.contents(atPath: path(name)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            return json != nil
        }
        if !found { launched.last.map(reportStuck) }
        XCTAssertTrue(found, "no \(name)", file: file, line: line)
        return try XCTUnwrap(json, file: file, line: line)
    }

    func tabs(_ dump: [String: Any]) -> [[String: Any]] {
        (dump["windows"] as? [[String: Any]] ?? []).flatMap { $0["tabs"] as? [[String: Any]] ?? [] }
    }

    /// Runs to the end and returns the language and the title of the first tab.
    func language(system: String, env: [String: String] = [:]) throws -> [String] {
        let name = "d-\(UUID().uuidString.prefix(6)).json"
        let app = try launch(system: system, [["op": "dump", "path": path(name)], ["op": "quit"]], env: env)
        let d = try dump(name)
        XCTAssertTrue(exits(app))
        return [d["language"] as? String ?? "", tabs(d).first?["title"] as? String ?? ""]
    }

    func save(_ json: String) throws { try Data(json.utf8).write(to: settings) }
    func storedLanguage() throws -> String? {
        try (JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])?["language"] as? String
    }
}

/// End-to-end: the language of the interface at launch and after a restart that znotes does itself.
final class LanguageE2ETests: LanguageE2ECase {
    private let russian = ["ru", "Без имени 1"], english = ["en", "Untitled 1"]

    /// AC-1.
    func testLanguageOfMacOS() throws {
        for (list, expected) in [("ru", russian), ("en-GB", english), ("de, ru", russian), ("de", english), ("zh-TW, ru", russian)] {
            XCTAssertEqual(try language(system: "\"" + list.replacingOccurrences(of: ", ", with: "\", \"") + "\""), expected, list)
        }
    }

    /// AC-4, AC-5, AC-6.
    func testSettingAndVariable() throws {
        try save(#"{"settingsVersion":1,"language":"en"}"#)
        XCTAssertEqual(try language(system: "ru"), english)
        XCTAssertEqual(try language(system: "en", env: ["ZNOTES_LANG": "ru"]), russian)
        XCTAssertEqual(try language(system: "ru", env: ["ZNOTES_LANG": "xx"]), english)
        try save(#"{"settingsVersion":1,"language":"xx"}"#)
        let app = try launch(system: "ru", [["op": "action", "name": "toggleWrapLines:"], ["op": "dump", "path": path("d.json")], ["op": "quit"]])
        XCTAssertEqual(try dump("d.json")["language"] as? String, "ru")
        XCTAssertTrue(exits(app))
        XCTAssertEqual(try storedLanguage(), "xx")
        XCTAssertTrue(try String(contentsOf: settings, encoding: .utf8).contains("\"wrapLines\" : false"))
    }

    /// AC-2: "Later".
    func testLaterKeepsTheLanguageUntilTheNextLaunch() throws {
        let app = try launch(system: "en", [["op": "language", "name": "ru"], ["op": "new"], ["op": "dump", "path": path("d.json")], ["op": "quit"]],
                             env: ["ZNOTES_TEST_ALERT_ANSWER": "second"])
        let d = try dump("d.json")
        XCTAssertTrue(exits(app))
        XCTAssertEqual(d["alerts"] as? [String], ["restartForLanguage"])
        XCTAssertEqual(d["language"] as? String, "en")
        XCTAssertEqual(d["languageSetting"] as? String, "ru")
        XCTAssertEqual(tabs(d).map { $0["title"] as? String }, ["Untitled 1", "Untitled 2"])
        XCTAssertEqual(try language(system: "en"), russian)
    }

    /// AC-3: "Restart Now". The first script is not run again, and `LANG` of the console does not follow the interface.
    func testRestartKeepsTabsAndUnsavedText() throws {
        let lang = "echo L=$LANG=\n"
        func console(_ name: String) -> [[String: Any]] {
            [["op": "console-toggle"], ["op": "console-send", "text": lang], ["op": "console-wait-for", "text": "UTF-8="],
             ["op": "dump", "path": path(name)]]
        }
        let app = try launch(system: "en", [["op": "type", "text": "не сохранено"], ["op": "new"], ["op": "type", "text": "second"]] + console("1.json")
                                + [["op": "language", "name": "ru"]],
                             restart: [["op": "console-wait-shell"], ["op": "console-send", "text": lang], ["op": "console-wait-for", "text": "UTF-8="],
                                       ["op": "dump", "path": path("2.json")], ["op": "quit"], ["op": "wait", "ms": 60000] /* cut short by the quit */],
                             env: ["ZNOTES_TEST_ALERT_ANSWER": "first"])
        let first = try dump("1.json")
        XCTAssertTrue(exits(app), "the first copy ends")
        XCTAssertEqual(app.terminationStatus, 0)
        let second = try dump("2.json")
        XCTAssertEqual([first, second].map { $0["language"] as? String }, ["en", "ru"])
        XCTAssertEqual(tabs(second).map { $0["text"] as? String }, ["не сохранено", "second"])
        XCTAssertEqual(tabs(second).map { $0["title"] as? String }, ["Без имени 1", "Без имени 2"])
        func consoleLang(_ d: [String: Any]) throws -> String {
            let text = try XCTUnwrap((d["console"] as? [String: Any])?["activeText"] as? String)
            return String(text[try XCTUnwrap(text.range(of: "L=[^=$]+UTF-8=", options: .regularExpression), text)])
        }
        XCTAssertEqual(try consoleLang(first), try consoleLang(second))
    }

    /// The copy after the restart has no output: the report on a failed test takes the reason from the files of its script.
    func testReportShowsWhyTheScriptAfterTheRestartFailed() throws {
        let app = try launch(system: "en", [["op": "language", "name": "ru"], ["op": "wait", "ms": 60000] /* cut short by the restart */],
                             restart: [["op": "thread-wait", "name": "no-such-thread", "text": "runs", "timeout": 0.5]],
                             env: ["ZNOTES_TEST_ALERT_ANSWER": "first"])
        XCTAssertTrue(exits(app))
        let reported = wait { launchReport().contains("\"language\"") }
        let report = launchReport()
        XCTAssertTrue(reported, report)
        XCTAssertNotNil(report.range(of: "the script after the restart failed: .*no-such-thread", options: .regularExpression), report)
        XCTAssertFalse(report.contains("the state when the script failed"), report)
    }

    /// AC-24: the questions of quitting; "Cancel" is the same as "Later".
    func testCancelledRestart() throws {
        try save(#"{"settingsVersion":1,"askToSaveOnQuit":true}"#)
        try Data("a".utf8).write(to: root.appendingPathComponent("a.txt"))
        let cases: [(steps: [[String: Any]], question: String)] = [
            ([["op": "open", "path": path("a.txt")], ["op": "type", "text": "x"]], "quitWithUnsavedDocuments"),
            // `sleep` only when the shell has run a command: while it starts, another program may have the terminal for a moment.
            ([["op": "console-toggle"], ["op": "console-send", "text": "echo __ZN_OK''_1__\n"], ["op": "console-wait-for", "text": "__ZN_OK_1__"],
              ["op": "console-send", "text": "sleep 1000\n"], ["op": "console-wait-busy"]], "quitWithRunningProcesses"),
        ]
        for (i, c) in cases.enumerated() {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("support/session"))
            try save(#"{"settingsVersion":1,"askToSaveOnQuit":true}"#)
            let app = try launch(system: "en", c.steps + [["op": "language", "name": "ru"], ["op": "wait", "ms": 300],
                                                         ["op": "dump", "path": path("c\(i).json")], ["op": "wait", "ms": 60000] /* killed by the test */],
                                 restart: [["op": "dump", "path": path("again\(i).json")], ["op": "quit"]],
                                 env: ["ZNOTES_TEST_ALERT_ANSWER": "second,restartForLanguage=first"])
            let d = try dump("c\(i).json")
            XCTAssertEqual(d["alerts"] as? [String], ["restartForLanguage", c.question])
            XCTAssertEqual(d["language"] as? String, "en")
            XCTAssertTrue(app.isRunning)
            XCTAssertEqual(try storedLanguage(), "ru")
            // An ordinary end later is not the restart that was cancelled.
            kill(app.processIdentifier, SIGTERM)
            XCTAssertTrue(exits(app))
            Thread.sleep(forTimeInterval: 1) // no new copy starts: nothing to wait for
            XCTAssertFalse(FileManager.default.fileExists(atPath: path("again\(i).json")))
        }
    }
}
