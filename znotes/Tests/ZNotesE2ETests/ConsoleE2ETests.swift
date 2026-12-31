import Darwin
import Foundation
import ImageIO
import XCTest

/// End-to-end tests of the embedded terminal: they run the real app with an isolated HOME and support folder,
/// drive it with test-hook scripts (`console-*` steps) and inspect its dumps and processes.
///
/// Shell output is awaited by markers: `echo __ZN_OK''_1__` prints `__ZN_OK_1__`, while the echoed command line
/// contains the quotes, so only the real output matches `console-wait-for __ZN_OK_1__`.
final class ConsoleE2ETests: XCTestCase {
    var root: URL!
    var home: URL!
    var launched: [Process] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("zn-c-\(UUID().uuidString.prefix(8))")
        home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // Empty profiles: no prompt themes, no zsh-newuser-install.
        for f in [".zshrc", ".zprofile", ".zshenv", ".bash_profile"] { FileManager.default.createFile(atPath: home.appendingPathComponent(f).path, contents: Data()) }
        try writeSettings(["terminal": ["env": ["BASH_SILENCE_DEPRECATION_WARNING": "1"]]])
    }

    override func tearDownWithError() throws {
        for p in launched where p.isRunning { killAndWait(p) }
        // Shells orphaned by kill -9 get SIGHUP from the kernel; give them a moment, then clean up the folder.
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    private var settingsURL: URL { root.appendingPathComponent("support/settings.json") }

    private func writeSettings(_ obj: [String: Any]) throws {
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: obj).write(to: settingsURL)
    }

    private func launch(script: [[String: Any]]? = nil, dump: String? = nil, extraEnv: [String: String] = [:]) throws -> Process {
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("ZNOTES_") && k != "ZNOTES_E2E_REQUIRED" { env[k] = nil }
        env["HOME"] = home.path
        env["ZNOTES_SUPPORT_DIR"] = root.appendingPathComponent("support").path
        env["ZNOTES_LANG"] = "ru"
        if let script {
            let url = root.appendingPathComponent("script-\(UUID().uuidString.prefix(6)).json")
            try JSONSerialization.data(withJSONObject: script).write(to: url)
            env["ZNOTES_TEST_SCRIPT"] = url.path
        }
        if let dump { env["ZNOTES_TEST_DUMP"] = dump }
        extraEnv.forEach { env[$0.key] = $0.value }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        launched.append(p)
        return p
    }

    private func waitFor(timeout: TimeInterval = 30, _ cond: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return cond()
    }

    private func waitExit(_ p: Process, timeout: TimeInterval = 30) -> Bool { exits(p, within: timeout) }

    private func pidGone(_ pid: Int32, within t: TimeInterval) -> Bool {
        waitFor(timeout: t) { kill(pid, 0) == -1 && errno == ESRCH }
    }

    private func readDump(_ path: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
    }

    /// Why the app gave up on a step of the script, and what the console showed then: the files are gone after the test.
    private func scriptFailure() -> String {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.contains(".fail.") }.map { url in
            if url.pathExtension == "txt" { return (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
            guard let dump = try? readDump(url.path), let console = try? consoleOf(dump) else { return "" }
            return "console: \(console)"
        }.joined(separator: "\n")
    }

    private func consoleOf(_ dump: [String: Any]) throws -> [String: Any] { try XCTUnwrap(dump["console"] as? [String: Any]) }
    private func tabsOf(_ console: [String: Any]) -> [[String: Any]] { console["tabs"] as? [[String: Any]] ?? [] }
    private func pid(_ tab: [String: Any]) -> Int32 { Int32(tab["shellPid"] as? Int ?? 0) }

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func ok(_ n: Int) -> String { "echo __ZN_OK''_\(n)__" }
    private func marker(_ n: Int) -> String { "__ZN_OK_\(n)__" }

    /// `-zsh` or whatever the account's login shell is.
    private var expectedArgv0: String {
        let sh = getpwuid(getuid()).flatMap { $0.pointee.pw_shell.map { String(cString: $0) } } ?? "/bin/zsh"
        return "-" + (sh as NSString).lastPathComponent
    }

    private func childPIDs(of pid: Int32) -> [Int32] {
        var buf = [Int32](repeating: 0, count: 256)
        let n = proc_listchildpids(pid, &buf, Int32(buf.count * MemoryLayout<Int32>.size))
        return n > 0 ? Array(buf.prefix(Int(n))) : []
    }

    // MARK: PR 1

    func testCollapsedPanelStartsNoProcesses() throws {
        let ready = path("ready")
        let app = try launch(script: [["op": "mark", "path": ready], ["op": "wait", "ms": 6000] /* the test looks and ends */, ["op": "quit"]])
        XCTAssertTrue(appears(ready, from: app))
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(childPIDs(of: app.processIdentifier), [], "a collapsed console must not start any shell")
    }

    func testShellStartsInFolderOfFileWithLoginEnvironment() throws {
        let dir = root.appendingPathComponent("dir")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)
        // A prompt of our own says that the login shell has read its profiles and takes commands: its start, silent and
        // long on a busy machine, is waited for apart from the answer to the command.
        let ready = "__ZN_READY__"
        for f in [".zshrc", ".bash_profile"] { try Data("PS1='\(ready) '\n".utf8).write(to: home.appendingPathComponent(f)) }
        let d = path("d.json")
        let app = try launch(script: [
            ["op": "open", "path": file.path], ["op": "console-toggle"],
            // 20 s, as `console-wait-shell` gives a shell to start.
            ["op": "console-wait-for", "text": ready, "timeout": 20],
            ["op": "console-send", "text": "pwd; echo $0; echo $TERM; echo $SHELL; echo $COLORTERM; \(ok(1))\n"],
            ["op": "console-wait-for", "text": marker(1)], ["op": "dump", "path": d], ["op": "quit"]])
        XCTAssertTrue(waitExit(app))
        XCTAssertEqual(app.terminationStatus, 0, scriptFailure())
        let c = try consoleOf(readDump(d))
        XCTAssertEqual(c["panelHidden"] as? Bool, false, "toggling a collapsed panel makes it visible")
        XCTAssertEqual(try XCTUnwrap(c["panelHeight"] as? Double), try XCTUnwrap(c["size"] as? Double), accuracy: 1, "real frame matches the stored size")
        XCTAssertGreaterThan(try XCTUnwrap(c["panelHeight"] as? Double), 100)
        let text = try XCTUnwrap(c["activeText"] as? String)
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        // A long path is wrapped at the terminal width over several buffer rows: compare the text without line breaks.
        XCTAssertTrue(text.replacingOccurrences(of: "\n", with: "").contains(root.lastPathComponent + "/dir"), "pwd is the file's folder:\n\(text)")
        XCTAssertTrue(lines.contains(expectedArgv0), "login shell argv[0] \(expectedArgv0):\n\(text)")
        XCTAssertTrue(lines.contains("xterm-256color"))
        XCTAssertTrue(lines.contains("truecolor"))
        let pwShell = getpwuid(getuid()).flatMap { $0.pointee.pw_shell.map { String(cString: $0) } } ?? "/bin/zsh"
        XCTAssertTrue(lines.contains(pwShell), "SHELL is pw_shell")
    }

    func testShellChildrenInheritNoDescriptors() throws { try checkShellChildrenInheritNoDescriptors(after: []) }

    /// A tab created once the window is on screen is drawn with Metal: Core Animation opens its shader cache without
    /// O_CLOEXEC, and before the fix those descriptors reached the shell.
    func testShellChildrenInheritNoDescriptorsWhenTabCreatedAfterLaunch() throws {
        try checkShellChildrenInheritNoDescriptors(after: [["op": "wait", "ms": 300]])
    }

    private func checkShellChildrenInheritNoDescriptors(after prefix: [[String: Any]]) throws {
        let d = path("d.json")
        let app = try launch(script: prefix + [
            ["op": "new"], ["op": "type", "text": "один"], ["op": "session-wait"],
            ["op": "console-toggle"], ["op": "console-send", "text": "sleep 60\n"], ["op": "console-wait-busy"],
            ["op": "dump", "path": d], ["op": "wait", "ms": 60000] /* killed by the test */])
        XCTAssertTrue(appears(d, from: app))
        let tab = try XCTUnwrap(tabsOf(consoleOf(readDump(d))).first)
        let fg = tab["foregroundPid"] as? Int ?? 0
        XCTAssertGreaterThan(fg, 0)
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-a", "-p", "\(fg)", "-d", "3-1023", "-Fn"]
        let out = Pipe()
        lsof.standardOutput = out
        lsof.standardError = FileHandle.nullDevice
        try lsof.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        lsof.waitUntilExit()
        XCTAssertFalse(text.contains("\nf"), "the shell's child has descriptors besides 0-2:\n\(text)")
        kill(app.processIdentifier, SIGKILL)
    }

    func testNormalQuitEndsTheShell() throws {
        let d = path("d.json")
        let app = try launch(script: [["op": "console-toggle"], ["op": "console-send", "text": "\(ok(1))\n"],
                                      ["op": "console-wait-for", "text": marker(1)], ["op": "dump", "path": d], ["op": "quit"]])
        XCTAssertTrue(appears(d, from: app))
        let shell = pid(try XCTUnwrap(tabsOf(consoleOf(readDump(d))).first))
        XCTAssertGreaterThan(shell, 0)
        XCTAssertTrue(waitExit(app))
        XCTAssertTrue(pidGone(shell, within: 1), "shell \(shell) must be gone ≤ 1 s after quit")
    }

    func testQuitKillsShellsThatIgnoreHangupAcrossTabsAndWindows() throws {
        let d = path("d.json")
        let trap = "trap '' HUP; \(ok(1))\n"
        let app = try launch(script: [
            ["op": "console-toggle"], ["op": "console-send", "text": trap], ["op": "console-wait-for", "text": marker(1)],
            ["op": "console-new"], ["op": "console-send", "text": "trap '' HUP; \(ok(2))\n"], ["op": "console-wait-for", "text": marker(2)],
            ["op": "action", "name": "newWindow:"], ["op": "wait", "ms": 300], ["op": "console-toggle"],
            ["op": "console-send", "text": "trap '' HUP; \(ok(3))\n"], ["op": "console-wait-for", "text": marker(3)],
            ["op": "dump", "path": d], ["op": "quit"]])
        XCTAssertTrue(appears(d, from: app, within: 40))
        let windows = try XCTUnwrap(readDump(d)["windows"] as? [[String: Any]])
        let pids = windows.flatMap { tabsOf(($0["console"] as? [String: Any]) ?? [:]) }.map(pid).filter { $0 > 0 }
        XCTAssertEqual(pids.count, 3, "3 shells in 2 windows")
        let t0 = Date()
        XCTAssertTrue(waitExit(app))
        for p in pids { XCTAssertTrue(pidGone(p, within: 1), "shell \(p) survived quit") }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 4)
    }

    func testKill9OfTheAppEndsShellAndItsForegroundProcess() throws {
        let d = path("d.json"), pidFile = path("sleep.pid"), mark = path("m")
        let app = try launch(script: [
            ["op": "console-toggle"],
            ["op": "console-send", "text": "sh -c 'echo $$ > \(pidFile); exec sleep 1000'\n"],
            ["op": "console-wait-busy"], ["op": "wait", "ms": 500],
            ["op": "dump", "path": d], ["op": "mark", "path": mark], ["op": "wait", "ms": 60000] /* killed by the test */])
        XCTAssertTrue(appears(mark, from: app))
        XCTAssertTrue(appears(pidFile, from: app))
        let sleepPid = Int32(try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        let shell = pid(try XCTUnwrap(tabsOf(consoleOf(readDump(d))).first))
        killAndWait(app)
        XCTAssertTrue(pidGone(sleepPid, within: 2), "sleep \(sleepPid) must follow the app")
        XCTAssertTrue(pidGone(shell, within: 2), "shell \(shell) must follow the app")
    }

    func testSigtermIsNotInheritedByTheShellsChildren() throws {
        let d = path("d.json")
        let app = try launch(script: [
            ["op": "console-toggle"],
            ["op": "console-send", "text": "sh -c 'kill -TERM $$; echo ali''ve'; \(ok(1))\n"],
            ["op": "console-wait-for", "text": marker(1)], ["op": "dump", "path": d], ["op": "quit"]])
        XCTAssertTrue(waitExit(app))
        let text = try XCTUnwrap(consoleOf(readDump(d))["activeText"] as? String)
        XCTAssertFalse(text.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "alive" }, "SIGTERM must kill the child:\n\(text)")
    }

    func testQuitConfirmationOnlyWhenSomethingRunsInTheConsole() throws {
        // Idle shell: no alert, the app exits although every alert would be answered "cancel".
        var d = path("idle.json")
        var app = try launch(script: [["op": "console-toggle"], ["op": "console-send", "text": "\(ok(1))\n"],
                                      ["op": "console-wait-for", "text": marker(1)], ["op": "quit"]],
                             extraEnv: ["ZNOTES_TEST_ALERT_ANSWER": "second"])
        XCTAssertTrue(waitExit(app), "an idle shell must not block quitting")

        // Busy, answer "Quit": the app exits.
        app = try launch(script: [["op": "console-toggle"], ["op": "console-send", "text": "sleep 1000\n"], ["op": "console-wait-busy"],
                                  ["op": "quit"]], extraEnv: ["ZNOTES_TEST_ALERT_ANSWER": "first"])
        XCTAssertTrue(waitExit(app), "answering Quit must quit")

        // Busy, answer "Cancel": the app lives and recorded the alert.
        d = path("busy.json")
        app = try launch(script: [["op": "console-toggle"], ["op": "console-send", "text": "sleep 1000\n"], ["op": "console-wait-busy"],
                                  ["op": "quit"], ["op": "dump", "path": d], ["op": "wait", "ms": 60000] /* killed by the test */],
                         extraEnv: ["ZNOTES_TEST_ALERT_ANSWER": "second"])
        XCTAssertTrue(appears(d, from: app))
        let dump = try readDump(d)
        XCTAssertEqual(dump["alerts"] as? [String], ["quitWithRunningProcesses"])
        XCTAssertEqual(dump["alive"] as? Bool, true)
        XCTAssertTrue(app.isRunning)
    }

    func testPanelStateSurvivesKill9AndShellStartsAfterWindowIsReady() throws {
        let mark = path("m")
        var app = try launch(script: [["op": "console-toggle"], ["op": "panel-size", "size": 300], ["op": "session-wait"],
                                      ["op": "mark", "path": mark], ["op": "wait", "ms": 60000] /* killed by the test */])
        XCTAssertTrue(appears(mark, from: app))
        killAndWait(app)

        let d = path("restored.json")
        app = try launch(dump: d)
        XCTAssertTrue(waitExit(app))
        let c = try consoleOf(readDump(d))
        XCTAssertEqual(c["collapsed"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(c["size"] as? Double), 300, accuracy: 1)
        XCTAssertEqual(c["panelHidden"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(c["panelHeight"] as? Double), 300, accuracy: 1, "the real frame, not only the stored state")

        let d2 = path("restored2.json")
        app = try launch(script: [["op": "console-wait-shell"], ["op": "dump", "path": d2], ["op": "quit"]])
        XCTAssertTrue(waitExit(app))
        let dump = try readDump(d2)
        let started = try XCTUnwrap(tabsOf(consoleOf(dump)).first?["shellStartedAt"] as? Double, "the restored console starts its shell")
        let ready = try XCTUnwrap(dump["windowReadyAt"] as? Double)
        XCTAssertGreaterThan(started, ready, "shell starts after the window is ready")
    }

    func testBrokenShellKeepsTheTabAndSaysWhy() throws {
        let notExec = path("not-exec")
        try Data("x".utf8).write(to: URL(fileURLWithPath: notExec))
        try writeSettings(["terminal": ["shell": notExec]])
        let d1 = path("d1.json"), d2 = path("d2.json")
        let app = try launch(script: [["op": "console-toggle"], ["op": "console-wait-for", "text": "[znotes]"], ["op": "dump", "path": d1],
                                      ["op": "wait", "ms": 3000], /* nothing is started again */ ["op": "dump", "path": d2], ["op": "quit"]])
        XCTAssertTrue(waitExit(app))
        let t1 = tabsOf(try consoleOf(readDump(d1))), t2 = tabsOf(try consoleOf(readDump(d2)))
        XCTAssertEqual(t1.count, 1)
        XCTAssertEqual(t1.first?["alive"] as? Bool, false)
        XCTAssertEqual(pid(t1[0]), pid(t2[0]), "no restart loop")
        XCTAssertEqual(t2.count, 1, "the tab is not closed")
        XCTAssertTrue((try consoleOf(readDump(d2))["activeText"] as? String ?? "").contains("[znotes] не удалось запустить"))
    }

    // AC-7: messages of znotes itself in the console, in English.

    func testShellThatCannotStartIsReportedInEnglish() throws {
        let notExec = path("not-exec")
        try Data("x".utf8).write(to: URL(fileURLWithPath: notExec))
        try checkEnglishConsole(shell: notExec, says: "[znotes] cannot start \(notExec.prefix(20))")
    }

    func testShellThatEndsAtOnceIsReportedInEnglish() throws {
        try checkEnglishConsole(shell: "/usr/bin/false", says: "[znotes] the process exited with code")
    }

    private func checkEnglishConsole(shell: String, says expected: String, line: UInt = #line) throws {
        try writeSettings(["terminal": ["shell": shell]])
        let d = path("en.json")
        let app = try launch(script: [["op": "console-toggle"], ["op": "console-wait-for", "text": expected], ["op": "dump", "path": d], ["op": "quit"]],
                             extraEnv: ["ZNOTES_LANG": "en"])
        XCTAssertTrue(waitExit(app))
        let text = try consoleOf(readDump(d))["activeText"] as? String ?? ""
        XCTAssertTrue(text.contains(expected), text, line: line)
        XCTAssertNil(text.range(of: "[а-яё]", options: [.regularExpression, .caseInsensitive]), text, line: line)
    }

    /// The main thread must keep answering while a program prints as fast as it can. Neither a slow nor a busy machine
    /// may fail this, so the average wait of an event (drawing aside) is compared with a fixed piece of work done on
    /// the same thread during the same flood, not with a number of milliseconds.
    func testOutputFloodDoesNotBlockTheUI() throws {
        let d = path("d.json")
        let app = try launch(script: [
            ["op": "console-toggle"], ["op": "measure-main-latency-start"],
            ["op": "console-send", "text": "seq 1 1000000; \(ok(1))\n"], ["op": "console-wait-for", "text": marker(1), "timeout": 30],
            ["op": "measure-main-latency-stop"], ["op": "wait", "ms": 100], ["op": "dump", "path": d], ["op": "quit"]])
        // Only a hang guard: the app itself gives up after 30 s without new output.
        XCTAssertTrue(waitExit(app, timeout: 600))
        XCTAssertEqual(app.terminationStatus, 0, "3: the output stopped before the marker")
        let dump = try readDump(d)
        let wait = try XCTUnwrap(dump["mainLatencyMeanWaitMs"] as? Double)
        let reference = try XCTUnwrap(dump["mainLatencyReferenceMs"] as? Double)
        let longest = try XCTUnwrap(dump["mainLatencyLongestTurnMs"] as? Double)
        // Not checked: the timer is late by itself on a loaded machine, but only it shows that drawing got slower.
        let timer = try XCTUnwrap(dump["mainLatencyMaxMs"] as? Double)
        let ratio = wait / reference
        let summary = String(format: "mean wait %.2f ms, reference %.2f ms, ratio %.2f, longest turn %.0f ms, timer late by %.0f ms",
                             wait, reference, ratio, longest, timer)
        print("znotes e2e: main thread during `seq 1 1000000`: \(summary)")
        XCTAssertLessThanOrEqual(ratio, 10, summary)
    }

    func testClosingATabEndsItsShellAndForegroundProcess() throws { try closeTab(ignoresHangup: false) }
    func testClosingATabEndsAShellThatIgnoresHangup() throws { try closeTab(ignoresHangup: true) }

    private func closeTab(ignoresHangup: Bool) throws {
        do {
            let d = path("close-\(ignoresHangup).json"), pidFile = path("sleep-\(ignoresHangup).pid"), mark = path("m-\(ignoresHangup)")
            let trap = ignoresHangup ? "trap '' HUP; " : ""
            let app = try launch(script: [
                ["op": "console-toggle"], ["op": "console-new"],
                ["op": "console-send", "text": "\(trap)sh -c 'trap \"\" HUP; echo $$ > \(pidFile); exec sleep 1000'\n"],
                ["op": "console-wait-busy"], ["op": "wait", "ms": 500],
                ["op": "dump", "path": d], ["op": "console-close"], ["op": "mark", "path": mark], ["op": "wait", "ms": 60000] /* killed by the test */])
            XCTAssertTrue(appears(mark, from: app))
            let tabs = tabsOf(try consoleOf(readDump(d)))
            XCTAssertEqual(tabs.count, 2)
            let shell = pid(tabs[1])
            let sleepPid = Int32(try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
            XCTAssertTrue(pidGone(shell, within: 1.5), "closed tab's shell \(shell) must end (ignoresHangup=\(ignoresHangup))")
            XCTAssertTrue(pidGone(sleepPid, within: 1.5), "its sleep \(sleepPid) must end")
            killAndWait(app)
        }
    }

    // MARK: PR 2

    func testConsoleTabsAndTheirFoldersSurviveKill9() throws {
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let mark = path("m")
        var app = try launch(script: [
            ["op": "console-toggle"], ["op": "console-new"],
            ["op": "console-send", "text": "cd \(other.path)\n"], ["op": "console-wait-cwd", "path": other.path],
            ["op": "session-wait"], ["op": "mark", "path": mark], ["op": "wait", "ms": 60000] /* killed by the test */])
        XCTAssertTrue(appears(mark, from: app))
        killAndWait(app)

        let d = path("restored.json")
        app = try launch(dump: d)
        XCTAssertTrue(waitExit(app))
        let c = try consoleOf(readDump(d))
        let tabs = tabsOf(c)
        XCTAssertEqual(tabs.count, 2)
        let resolve = { (p: String) in URL(fileURLWithPath: p).resolvingSymlinksInPath().path }
        XCTAssertEqual(resolve(tabs[1]["cwd"] as? String ?? ""), resolve(other.path))
        XCTAssertEqual(resolve(tabs[0]["cwd"] as? String ?? ""), resolve(home.path), "the first tab opened in the home folder")
        XCTAssertEqual(c["active"] as? Int, 1)
    }

    // MARK: PR 3

    func testChangingShellAppliesToNewTabsOnly() throws {
        let d = path("d.json")
        let app = try launch(script: [
            ["op": "console-toggle"], ["op": "console-send", "text": "echo $0; \(ok(1))\n"], ["op": "console-wait-for", "text": marker(1)],
            ["op": "terminal-shell", "path": "/bin/bash"],
            ["op": "console-new"], ["op": "console-send", "text": "echo $0; \(ok(2))\n"], ["op": "console-wait-for", "text": marker(2)],
            ["op": "dump", "path": d], ["op": "console-select", "index": 0], ["op": "dump", "path": path("d0.json")], ["op": "quit"]])
        XCTAssertTrue(waitExit(app))
        let second = try XCTUnwrap(consoleOf(readDump(d))["activeText"] as? String)
        XCTAssertTrue(second.contains("\n-bash\n"), "new tab runs bash:\n\(second)")
        let first = try XCTUnwrap(consoleOf(readDump(path("d0.json")))["activeText"] as? String)
        XCTAssertTrue(first.contains("\n\(expectedArgv0)\n"), "old tab keeps its shell:\n\(first)")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        XCTAssertEqual((saved["terminal"] as? [String: Any])?["shell"] as? String, "/bin/bash")
        XCTAssertEqual(((saved["terminal"] as? [String: Any])?["env"] as? [String: Any])?["BASH_SILENCE_DEPRECATION_WARNING"] as? String, "1", "other terminal keys survive")
    }

    /// An old settings file gets the `colors` section at launch; saving the file in znotes switches the theme and the colors
    /// of the open editor and of output that is already in the terminal.
    func testSavedColorsApplyToOpenEditorAndPrintedOutput() throws {
        try writeSettings(["theme": "light", "custom": 7])
        let dark = ##"{"theme":"dark","colors":{"dark":{"editorBackground":"#203040","terminalAnsi":"wrong"}}}"##
        let before = path("before.png"), after = path("after.png"), copied = path("copied")
        let app = try launch(script: [
            ["op": "mark", "path": copied], ["op": "wait", "ms": 500],
            ["op": "open", "path": settingsURL.path], ["op": "panel-size", "size": 200],
            ["op": "console-send", "text": "printf '\\033[44m%60s\\033[0m\\n' ''; \(ok(1))\n"], ["op": "console-wait-for", "text": marker(1)],
            ["op": "wait", "ms": 300], ["op": "snapshot", "path": before],
            ["op": "command", "name": "selectAll:"], ["op": "type", "text": dark], ["op": "save"],
            ["op": "wait", "ms": 500], ["op": "snapshot", "path": after], ["op": "quit"],
        ], extraEnv: ["ZNOTES_TEST_ALERT_ANSWER": "first"])
        XCTAssertTrue(appears(copied, from: app))
        let migrated = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any])
        XCTAssertEqual(migrated["custom"] as? Int, 7)
        XCTAssertNotNil((migrated["colors"] as? [String: Any])?["light"])
        XCTAssertTrue(waitExit(app))
        XCTAssertTrue(try String(contentsOf: settingsURL, encoding: .utf8).contains("#203040"), "saved from the editor")

        let light = try colorCounts(before), now = try colorCounts(after)
        // Editor background, terminal background, ANSI blue.
        for c in [0xFFFFFF, 0xFDF6E3, 0x0451A5] { XCTAssertGreaterThan(light[c, default: 0], 5000, String(format: "light %06X", c)) }
        for c in [0x203040, 0x21252B, 0x61AFEF] { XCTAssertGreaterThan(now[c, default: 0], 5000, String(format: "dark %06X", c)) }
        for c in [0xFFFFFF, 0xFDF6E3, 0x0451A5] { XCTAssertLessThan(now[c, default: 0], 5000, String(format: "left over %06X", c)) }
    }

    /// Number of pixels of every color in a PNG written by `snapshot`.
    private func colorCounts(_ path: String) throws -> [Int: Int] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var px = [UInt8](repeating: 0, count: img.width * img.height * 4)
        let space = try XCTUnwrap(img.colorSpace) // no color conversion
        px.withUnsafeMutableBytes { b in
            CGContext(data: b.baseAddress, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        }
        var counts: [Int: Int] = [:]
        for i in stride(from: 0, to: px.count, by: 4) { counts[Int(px[i]) << 16 | Int(px[i + 1]) << 8 | Int(px[i + 2]), default: 0] += 1 }
        return counts
    }

    func testBrokenSettingsFileIsNotOverwrittenAndAnAlertIsRaised() throws {
        let broken = Data(#"{"terminal": {"shell": "#.utf8)
        try broken.write(to: settingsURL)
        let d = path("d.json")
        let app = try launch(script: [["op": "terminal-shell", "path": "/bin/bash"], ["op": "dump", "path": d], ["op": "quit"]],
                             extraEnv: ["ZNOTES_TEST_ALERT_ANSWER": "first"])
        XCTAssertTrue(waitExit(app))
        XCTAssertEqual(try readDump(d)["alerts"] as? [String], ["settingsParseError"])
        XCTAssertEqual(try Data(contentsOf: settingsURL), broken)
    }
}
