import Foundation
import XCTest

/// End-to-end: indent choice and migrated settings survive a restart (AC-7, FR-3).
final class IndentE2ETests: XCTestCase {
    var root: URL!
    var support: URL { root.appendingPathComponent("support") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-indent-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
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

    private func launch(_ extraEnv: [String: String]) throws -> Process {
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = support.path
        env["ZNOTES_LANG"] = "ru"
        extraEnv.forEach { env[$0.key] = $0.value }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    private func script(_ steps: [[String: Any]]) throws -> String {
        let url = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: url)
        return url.path
    }

    private func waitFor(_ path: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    /// Starts the app, restores the session and returns the tabs it dumped.
    private func restoredTabs() throws -> [[String: Any]] {
        let dump = root.appendingPathComponent("dump-\(UUID().uuidString).json")
        let p = try launch(["ZNOTES_TEST_DUMP": dump.path])
        let deadline = Date().addingTimeInterval(30)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); XCTFail("restore run did not finish") }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dump)) as? [String: Any]
        return (json?["windows"] as? [[String: Any]] ?? []).flatMap { $0["tabs"] as? [[String: Any]] ?? [] }
    }

    private var settingsURL: URL { support.appendingPathComponent("settings.json") }

    /// AC-7: settings of an older build (tab as default) → 4 spaces once; going back to tabs sticks.
    func testOldSettingsMigrateOnceAndTabChoiceSurvivesRestart() throws {
        try Data(#"{"fontSize": 13, "indentWithSpaces": false}"#.utf8).write(to: settingsURL)
        var tabs = try restoredTabs()
        XCTAssertEqual(tabs.first?["indent"] as? String, "spaces:4", "a new tab indents with 4 spaces")
        var raw = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        XCTAssertEqual(raw?["indentWithSpaces"] as? Bool, true)
        XCTAssertNotNil(raw?["settingsVersion"])

        // The user chooses tabs (View › Indent with Spaces by Default), which writes settings.json.
        raw?["indentWithSpaces"] = false
        try JSONSerialization.data(withJSONObject: raw as Any).write(to: settingsURL)
        tabs = try restoredTabs()
        XCTAssertEqual(tabs.first?["indent"] as? String, "tab", "the later choice is not migrated again")
    }

    func testBrokenSettingsAreNotOverwritten() throws {
        try Data("{ broken".utf8).write(to: settingsURL)
        _ = try restoredTabs()
        XCTAssertEqual(try String(contentsOf: settingsURL, encoding: .utf8), "{ broken")
    }

    /// Several changes in a row, then ⌘Q or SIGTERM before the last ones are due to be written.
    func testLastOfQuickChangesSurvivesQuitting() throws {
        for ending in ["quit", "SIGTERM"] {
            let changed = root.appendingPathComponent("changed-\(ending)").path
            let themes: [[String: Any]] = [1, 2, 0, 1, 2].map { ["op": "theme", "index": $0] }
            let app = try launch(["ZNOTES_TEST_SCRIPT": try script(themes + [
                ["op": "mark", "path": changed], ending == "quit" ? ["op": "quit"] : ["op": "wait", "ms": 20_000], // ended by SIGTERM
            ])])
            XCTAssertTrue(waitFor(changed, timeout: 30), ending)
            if ending == "SIGTERM" { kill(app.processIdentifier, SIGTERM) }
            let deadline = Date().addingTimeInterval(15)
            while app.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if app.isRunning { app.terminate(); XCTFail("\(ending): the app did not finish") }
            let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
            XCTAssertEqual(raw?["theme"] as? String, "dark", ending)
            try FileManager.default.removeItem(at: settingsURL)
        }
    }

    /// FR-3: the style chosen for a tab is kept in the session across a hard kill.
    func testTabIndentChoiceIsRestored() throws {
        let file = root.appendingPathComponent("code.txt")
        try Data("one\ntwo\n".utf8).write(to: file)
        let done = root.appendingPathComponent("done").path
        let app = try launch(["ZNOTES_TEST_SCRIPT": try script([
            ["op": "open", "path": file.path],
            ["op": "indent", "index": 0],
            ["op": "type", "text": "x"],
            ["op": "new"],
            ["op": "indent", "index": 8],
            ["op": "type", "text": "y"],
            ["op": "mark", "path": done],
        ])])
        XCTAssertTrue(waitFor(done, timeout: 30))
        Thread.sleep(forTimeInterval: 1.6) // the usual delay of the session writer (1 s) is a part of the check: no quit writes it here
        kill(app.processIdentifier, SIGKILL)
        app.waitUntilExit()
        let tabs = try restoredTabs()
        XCTAssertEqual(tabs.first { ($0["path"] as? String) == file.path }?["indent"] as? String, "tab")
        XCTAssertEqual(tabs.first { $0["path"] == nil }?["indent"] as? String, "spaces:8")
    }
}
