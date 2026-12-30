import Foundation
import XCTest

/// End-to-end for CrashGuard: the real app crashes inside a plugin in different ways; the next launch disables
/// exactly that plugin, tells the user and restores the tabs. A crash of the host itself, a normal quit and
/// a quit while a plugin thread runs disable nobody.
///
/// A bad pointer the plugin hands to the host is the plugin's crash (the host reads and writes the plugin's
/// memory under the plugin's mark); two host crashes in a row inside calls from one plugin disable that plugin.
///
/// Crashes write system crash reports; CI turns the CrashReporter dialog off (`scripts/ci.sh`).
final class CrashGuardE2ETests: XCTestCase {
    var root: URL!
    let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let a = "dev.znotes.fixture", b = "dev.znotes.fixtureb"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-crash-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    /// The C fixture as a plugin folder with the given id (each folder is its own image).
    private func fixture(_ id: String, defines: [String] = []) throws -> URL {
        let folder = root.appendingPathComponent("src-\(id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["clang", "-dynamiclib", "-O1",
                       "-I", packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                       packageRoot.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path,
                       "-o", folder.appendingPathComponent("libfixture.dylib").path, "-DFIX_SHORTCUT=\"\""] + defines
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        try """
        {"id": "\(id)", "name": {"ru": "Фикстура \(id.suffix(1))", "en": "Fixture"}, "version": "1.0.0", "api_version": 1,
         "library": "libfixture.dylib", "permissions": ["editor.read", "editor.write"], "activation": "global"}
        """.write(to: folder.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        return folder
    }

    /// Runs the app with a script; returns how it ended.
    @discardableResult
    private func launch(_ steps: [[String: Any]], quit: Bool = true, env extra: [String: String] = [:],
                        stderr: URL? = nil) throws -> Process.TerminationReason {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps + (quit ? [["op": "quit"]] : [])).write(to: script)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k.hasPrefix("ZNOTES_") && k != "ZNOTES_E2E_REQUIRED" { env[k] = nil }
        env["ZNOTES_SUPPORT_DIR"] = root.appendingPathComponent("support").path
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        extra.forEach { env[$0.key] = $0.value }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        if let stderr {
            FileManager.default.createFile(atPath: stderr.path, contents: nil)
            p.standardError = try FileHandle(forWritingTo: stderr)
        } else {
            p.standardError = FileHandle.nullDevice
        }
        try p.run()
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { reportStuck(p); kill(p.processIdentifier, SIGKILL); XCTFail("app did not end") }
        return p.terminationReason
    }

    private func path(_ n: String) -> String { root.appendingPathComponent(n).path }

    private func json(_ n: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path(n)))) as? [String: Any], n)
    }

    /// Plugin records by id from a `dump`.
    private func plugins(_ dump: [String: Any]) -> [String: [String: Any]] {
        var m: [String: [String: Any]] = [:]
        for p in dump["plugins"] as? [[String: Any]] ?? [] { if let id = p["id"] as? String { m[id] = p } }
        return m
    }

    private func install(_ ids: [String]) throws -> [[String: Any]] {
        try ids.map { ["op": "installPlugin", "path": try fixture($0).path] }
    }

    private func command(_ id: String, _ cmd: String) -> [String: Any] { ["op": "pluginCommand", "name": "\(id)/\(cmd)"] }

    /// Next launch after a crash: dump, then a plain quit.
    private func relaunch(_ name: String = "after.json") throws -> [String: Any] {
        XCTAssertEqual(try launch([["op": "dump", "path": path(name)]]), .exit)
        return try json(name)
    }

    private func assertDisabledAfterCrash(_ p: [String: Any]?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(p?["enabled"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(p?["loaded"] as? Bool, false, file: file, line: line)
        XCTAssertTrue((p?["disabledReason"] as? String)?.contains("аварийно") == true, "\(String(describing: p))", file: file, line: line)
    }

    private func assertRunning(_ p: [String: Any]?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(p?["enabled"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(p?["loaded"] as? Bool, true, "\(String(describing: p))", file: file, line: line)
    }

    // Criterion 12
    func testAbortInCommandOnMainThreadDisablesThePluginAndRestoresTabs() throws {
        let reason = try launch([["op": "type", "text": "первая вкладка"], ["op": "new"], ["op": "type", "text": "вторая"]]
                                + install([a]) + [["op": "session-wait"], command(a, "crash-abort")], quit: false)
        XCTAssertEqual(reason, .uncaughtSignal, "abort() in the plugin ends the process")
        let after = try relaunch()
        assertDisabledAfterCrash(plugins(after)[a])
        XCTAssertTrue((after["alerts"] as? [String])?.contains("pluginCrashed") == true, "the user is told: \(after["alerts"] ?? "")")
        // AC-23: the saved reason follows the language of the next launch.
        XCTAssertEqual(try launch([["op": "dump", "path": path("en.json")]], env: ["ZNOTES_LANG": "en"]), .exit)
        XCTAssertEqual(plugins(try json("en.json"))[a]?["disabledReason"] as? String, "znotes crashed while this plugin was running last time")
        let tabs = ((after["windows"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
        XCTAssertEqual(tabs, ["первая вкладка", "вторая"], "every tab restored with its content")
        // Stays off on the following launches; the notice is not repeated.
        let third = try relaunch("third.json")
        XCTAssertEqual(plugins(third)[a]?["enabled"] as? Bool, false)
        XCTAssertFalse((third["alerts"] as? [String])?.contains("pluginCrashed") == true)
    }

    // Criterion 13: a thread the plugin created
    func testSegfaultOnPluginThreadDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-thread")
    }

    // The crash is outside the plugin's code; the frames of the thread lead to it.
    func testAbortOnPluginThreadDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-thread-abort")
    }

    // No frame leads to the plugin: only the return address of the bad call (LR, on Intel the top of the stack).
    func testCallToABadAddressOnPluginThreadDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-thread-jump")
    }

    // Criterion 13: a post_to_main callback
    func testAbortInPostToMainCallbackDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-post")
    }

    // Criterion 13: a timer the run loop fires (plugin code AppKit/CF calls without the host)
    func testSegfaultInPluginTimerDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-timer")
    }

    private func crashB(with cmd: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let reason = try launch(install([a, b]) + [command(b, cmd), ["op": "wait", "ms": 3000]], quit: false) // it crashes meanwhile
        XCTAssertEqual(reason, .uncaughtSignal, file: file, line: line)
        let after = try relaunch()
        assertDisabledAfterCrash(plugins(after)[b], file: file, line: line)
        assertRunning(plugins(after)[a], file: file, line: line)
        XCTAssertTrue(alerts(after).contains("pluginCrashed"), "\(alerts(after))", file: file, line: line)
    }

    private func alerts(_ dump: [String: Any]) -> [String] { dump["alerts"] as? [String] ?? [] }

    private let crashInHost = ["ZNOTES_TEST_CRASH_IN_HOST": "1"]

    /// One launch that ends with the host crashing inside log() called by `id`.
    private func hostCrash(from id: String, install ids: [String] = [], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try launch(try install(ids) + [command(id, "crash-host")], quit: false, env: crashInHost), .uncaughtSignal,
                       file: file, line: line)
    }

    // Criterion 13 (plan rev. 2): the host crashing inside a call from the plugin does not blame the plugin.
    func testHostCrashInsideCallFromPluginBlamesNobody() throws {
        let reason = try launch(install([a]) + [command(a, "crash-host")], quit: false, env: ["ZNOTES_TEST_CRASH_IN_HOST": "1"])
        XCTAssertEqual(reason, .uncaughtSignal)
        let after = try relaunch()
        assertRunning(plugins(after)[a])
        XCTAssertFalse((after["alerts"] as? [String])?.contains("pluginCrashed") == true)
    }

    // Criteria 14 and 24: a normal quit, also while a plugin thread runs, and a normal restart disable nobody.
    func testQuitAndRestartDisableNobody() throws {
        XCTAssertEqual(try launch(install([a, b]) + [command(a, "spin"), ["op": "wait", "ms": 300]]), .exit)
        let first = try relaunch()
        assertRunning(plugins(first)[a])
        assertRunning(plugins(first)[b])
        XCTAssertEqual(try launch([command(b, "spin")]), .exit)
        let second = try relaunch("second.json")
        assertRunning(plugins(second)[a])
        assertRunning(plugins(second)[b])
        XCTAssertFalse((second["alerts"] as? [String])?.contains("pluginCrashed") == true)
    }

    // log() with ptr = 0x10 in init used to crash every launch under HOST and disable nobody.
    func testBadPointerToLogInInitDisablesThePluginAtTheFirstCrash() throws {
        XCTAssertEqual(try launch(install([b])), .exit)
        let bad = try fixture(a, defines: ["-DFIX_BAD_INIT_LOG"])
        XCTAssertEqual(try launch([["op": "installPlugin", "path": bad.path]], quit: false), .uncaughtSignal, "init crashes the app")
        let after = try relaunch()
        assertDisabledAfterCrash(plugins(after)[a])
        assertRunning(plugins(after)[b])
        XCTAssertTrue(alerts(after).contains("pluginCrashed"), "\(alerts(after))")
        // The next launch is a normal one: the plugin stays off, no new notice.
        let third = try relaunch("third.json")
        XCTAssertEqual(plugins(third)[a]?["enabled"] as? Bool, false)
        assertRunning(plugins(third)[b])
        XCTAssertFalse(alerts(third).contains("pluginCrashed"))
    }

    // A bad pointer inside the edits array (ZnEdit.text).
    func testBadPointerInsideEditsDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-edits")
    }

    // A bad out-pointer (active_doc writes it).
    func testBadOutPointerDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-out")
    }

    // A bad out-struct (doc_info reads its struct_size).
    func testBadOutStructDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-docinfo")
    }

    // A bad string inside the panel description (ZnPanelDesc.id).
    func testBadPointerInPanelDescDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-panel")
    }

    // log() with a bad pointer from the plugin's timer (no mark outside the host call).
    func testBadPointerToLogFromPluginTimerDisablesOnlyThatPlugin() throws {
        try crashB(with: "crash-timer-log")
    }

    // The host crashes inside calls from the same plugin in two launches in a row.
    func testHostCrashInCallsFromOnePluginTwiceInARowDisablesIt() throws {
        try hostCrash(from: a, install: [a, b])
        try hostCrash(from: a)
        let after = try relaunch()
        assertDisabledAfterCrash(plugins(after)[a])
        XCTAssertTrue((plugins(after)[a]?["disabledReason"] as? String)?.contains("дважды подряд") == true, "\(String(describing: plugins(after)[a]))")
        assertRunning(plugins(after)[b])
        XCTAssertTrue(alerts(after).contains("pluginCrashed"), "\(alerts(after))")
    }

    // A clean run between two host crashes resets the count.
    func testHostCrashesWithACleanRunBetweenDisableNobody() throws {
        try hostCrash(from: a, install: [a, b])
        let clean = try relaunch("clean.json")
        assertRunning(plugins(clean)[a])
        try hostCrash(from: a)
        let after = try relaunch()
        assertRunning(plugins(after)[a])
        assertRunning(plugins(after)[b])
        XCTAssertFalse(alerts(after).contains("pluginCrashed"))
    }

    // Host crashes in calls from different plugins disable nobody.
    func testHostCrashesInCallsFromDifferentPluginsDisableNobody() throws {
        try hostCrash(from: a, install: [a, b])
        try hostCrash(from: b)
        let after = try relaunch()
        assertRunning(plugins(after)[a])
        assertRunning(plugins(after)[b])
        XCTAssertFalse(alerts(after).contains("pluginCrashed"))
    }

    // A directory in place of `inflight` — a normal launch. The launch cleanup of the plugins
    // folder removes it before CrashGuard opens the file, so crashes are tracked again in the same run.
    func testDirectoryInPlaceOfInflightLaunchesNormally() throws {
        XCTAssertEqual(try launch(install([a, b])), .exit)
        let inflight = root.appendingPathComponent("support/plugins/inflight")
        try FileManager.default.removeItem(at: inflight)
        try FileManager.default.createDirectory(at: inflight, withIntermediateDirectories: false)
        XCTAssertEqual(try launch([command(a, "upper"), ["op": "dump", "path": path("first.json")]]), .exit)
        assertRunning(plugins(try json("first.json"))[a])
        assertRunning(plugins(try json("first.json"))[b])
        var isDir: ObjCBool = true
        XCTAssertTrue(FileManager.default.fileExists(atPath: inflight.path, isDirectory: &isDir) && !isDir.boolValue)
        XCTAssertEqual(try launch([command(b, "crash-abort")], quit: false), .uncaughtSignal)
        let after = try relaunch()
        assertDisabledAfterCrash(plugins(after)[b])
        assertRunning(plugins(after)[a])
    }

    // `inflight` cannot be opened — a normal launch and one line in the log, even when
    // a plugin is enabled again in the same run.
    func testUnopenableInflightLaunchesNormallyAndLogsOnce() throws {
        XCTAssertEqual(try launch(install([a, b])), .exit)
        let inflight = root.appendingPathComponent("support/plugins/inflight")
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: inflight.path)
        let log = root.appendingPathComponent("stderr.txt")
        XCTAssertEqual(try launch([command(a, "upper"), ["op": "disablePlugin", "name": b], ["op": "enablePlugin", "name": b],
                                   ["op": "dump", "path": path("after.json")]], stderr: log), .exit)
        let after = try json("after.json")
        assertRunning(plugins(after)[a])
        assertRunning(plugins(after)[b])
        let lines = try String(contentsOf: log, encoding: .utf8).components(separatedBy: "\n").filter { $0.contains("CrashGuard cannot open") }
        XCTAssertEqual(lines.count, 1, "\(lines)")
    }
}
