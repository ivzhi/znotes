import Foundation
import XCTest

/// End-to-end: the real app installs the C fixture plugin from a folder, shows its menu and toolbar,
/// runs its command over a block selection by shortcut and undoes it in one step; the plugin stays enabled after restart.
final class PluginE2ETests: XCTestCase {
    var root: URL!
    let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-plugin-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { if ProcessInfo.processInfo.environment["KEEP"] == nil { try? FileManager.default.removeItem(at: root) } else { print(root.path) } }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    /// Plugin folder with the C fixture: plugin.json + libfixture.dylib.
    private func fixtureFolder(shortcut: String = "ctrl+option+cmd+u") throws -> URL {
        let folder = root.appendingPathComponent("fixture-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["clang", "-dynamiclib", "-O1",
                       "-I", packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                       packageRoot.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path,
                       "-o", folder.appendingPathComponent("libfixture.dylib").path, "-DFIX_SHORTCUT=\"\(shortcut)\""]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        try """
        {"id": "dev.znotes.fixture", "name": {"ru": "Фикстура", "en": "Fixture"}, "version": "1.0.0", "api_version": 1,
         "library": "libfixture.dylib", "permissions": ["editor.read", "editor.write", "ui"], "activation": "global"}
        """.write(to: folder.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        return folder
    }

    private func run(_ steps: [[String: Any]], extraEnv: [String: String] = [:]) throws {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: script)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = root.appendingPathComponent("support").path
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        extraEnv.forEach { env[$0.key] = $0.value }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { reportStuck(p); kill(p.processIdentifier, SIGKILL); XCTFail("app did not quit") }
        XCTAssertEqual(p.terminationReason, .exit)
    }

    private func state(_ name: String) throws -> [String: Any] {
        let url = root.appendingPathComponent(name)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any], name)
    }

    func testInstallRunByShortcutOverBlockSelectionAndUndo() throws {
        let folder = try fixtureFolder()
        let s = { (n: String) in self.root.appendingPathComponent(n).path }
        try run([
            ["op": "pluginState", "path": s("before.json")],
            ["op": "type", "text": "abc def\nghi jkl"],
            ["op": "installPlugin", "path": folder.path],
            ["op": "pluginState", "path": s("installed.json")],
            ["op": "block", "range": [0, 0, 1, 3]],
            ["op": "key", "name": "ctrl+option+cmd+u"],
            ["op": "pluginState", "path": s("upper.json")],
            ["op": "action", "name": "undo:"],
            ["op": "pluginState", "path": s("undone.json")],
        ])
        let before = try state("before.json")
        XCTAssertEqual((before["plugins"] as? [Any])?.count, 0)
        XCTAssertEqual(before["toolbarVisible"] as? Bool, false)

        let installed = try state("installed.json")
        let plugins = try XCTUnwrap(installed["plugins"] as? [[String: Any]])
        XCTAssertEqual(plugins.first?["id"] as? String, "dev.znotes.fixture")
        XCTAssertEqual(plugins.first?["loaded"] as? Bool, true)
        let menu = try XCTUnwrap(installed["menu"] as? [[String: Any]])
        XCTAssertEqual(menu.first?["title"] as? String, "Управление плагинами…")
        let sub = try XCTUnwrap(menu.first { $0["title"] as? String == "Фикстура" }?["items"] as? [[String: Any]])
        let upper = try XCTUnwrap(sub.first { $0["title"] as? String == "В верхний регистр" })
        XCTAssertEqual(upper["key"] as? String, "u")
        XCTAssertEqual(installed["toolbarVisible"] as? Bool, true)
        XCTAssertEqual((installed["toolbar"] as? [[String: Any]])?.first?["id"] as? String, "upper-button")
        XCTAssertEqual(installed["notifications"] as? [String], [])

        XCTAssertEqual(try state("upper.json")["text"] as? String, "ABC def\nGHI jkl")
        let undone = try state("undone.json")
        XCTAssertEqual(undone["text"] as? String, "abc def\nghi jkl", "the whole plugin edit is one undo step")

        // Next launch: the plugin is still installed and enabled.
        try run([["op": "pluginState", "path": s("restart.json")]])
        let again = try XCTUnwrap(try state("restart.json")["plugins"] as? [[String: Any]])
        XCTAssertEqual(again.first?["loaded"] as? Bool, true)
    }

    /// ⌃⌘U belongs to Edit › Case › Title Case: the plugin command stays in the menu without a shortcut, the conflict is reported.
    func testShortcutTakenByHostIsNotStolen() throws {
        let folder = try fixtureFolder(shortcut: "ctrl+cmd+u")
        try run([
            ["op": "type", "text": "abc"],
            ["op": "installPlugin", "path": folder.path],
            ["op": "select", "range": [0, 3]],
            ["op": "key", "name": "ctrl+cmd+u"],
            ["op": "pluginState", "path": root.appendingPathComponent("s.json").path],
        ])
        let s = try state("s.json")
        let plugins = try XCTUnwrap(s["plugins"] as? [[String: Any]])
        XCTAssertEqual(plugins.first?["conflicts"] as? [String], ["upper:znotes"])
        let sub = (s["menu"] as? [[String: Any]])?.first { $0["title"] as? String == "Фикстура" }?["items"] as? [[String: Any]]
        XCTAssertNil(sub?.first?["key"])
        XCTAssertNotEqual(s["text"] as? String, "ABC", "the plugin must not get the host's shortcut")
    }

    /// Disabling without a restart removes the menu item, the shortcut and the toolbar button; enabling brings them back.
    func testDisableAndEnableWithoutRestart() throws {
        let folder = try fixtureFolder()
        let p = { (n: String) in self.root.appendingPathComponent(n).path }
        try run([
            ["op": "type", "text": "abc"],
            ["op": "installPlugin", "path": folder.path],
            ["op": "disablePlugin", "name": "dev.znotes.fixture"],
            ["op": "select", "range": [0, 3]],
            ["op": "key", "name": "ctrl+option+cmd+u"],
            ["op": "pluginState", "path": p("off.json")],
            ["op": "enablePlugin", "name": "dev.znotes.fixture"],
            ["op": "pluginState", "path": p("on.json")],
        ])
        let off = try state("off.json")
        XCTAssertNil((off["menu"] as? [[String: Any]])?.first { $0["title"] as? String == "Фикстура" })
        XCTAssertEqual(off["toolbarVisible"] as? Bool, false)
        XCTAssertEqual(off["text"] as? String, "abc")
        XCTAssertEqual((off["plugins"] as? [[String: Any]])?.first?["enabled"] as? Bool, false)
        let on = try state("on.json")
        XCTAssertNotNil((on["menu"] as? [[String: Any]])?.first { $0["title"] as? String == "Фикстура" })
        XCTAssertEqual(on["toolbarVisible"] as? Bool, true)
    }

    /// The Rust example built by sdk/rust/examples/uppercase/build.sh (CI: scripts/sdk.sh, required there).
    private func rustExample() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        let dist = env["ZNOTES_RUST_EXAMPLE"].map { URL(fileURLWithPath: $0) }
            ?? packageRoot.appendingPathComponent("sdk/rust/examples/uppercase/dist/uppercase")
        guard FileManager.default.fileExists(atPath: dist.appendingPathComponent("plugin.json").path) else {
            if env["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("Rust example not built at \(dist.path)") }
            throw XCTSkip("Rust example not built (sdk/rust/examples/uppercase/build.sh)")
        }
        return dist
    }

    /// The example highlights TODO and hides `**` off the line of the cursor. The file, Undo, the search and a block
    /// selection have the source; without the plugin nothing is decorated.
    func testRustExampleDecoratesTheText() throws {
        let dist = try rustExample(), p = { (n: String) in self.root.appendingPathComponent(n).path }
        let id = "dev.znotes.uppercase", source = "TODO **one** x\r\nтекст 😀 **two**\r\nend"
        let file = root.appendingPathComponent("note.txt")
        try Data(source.utf8).write(to: file)
        func shown(_ n: String) throws -> String? { (try state(n)["shownText"] as? String)?.replacingOccurrences(of: "\r\n", with: "\n") }
        try run([
            ["op": "installPlugin", "path": dist.path],
            ["op": "open", "path": file.path],
            ["op": "select", "range": [(source as NSString).length, 0]],
            ["op": "wait", "ms": 200],
            ["op": "pluginState", "path": p("away.json")],
            ["op": "select", "range": [8, 0]],
            ["op": "wait", "ms": 100],
            ["op": "pluginState", "path": p("line.json")],
            ["op": "block", "range": [0, 5, 1, 7]],
            ["op": "wait", "ms": 100],
            ["op": "pluginState", "path": p("block.json")],
            ["op": "find", "path": "**"],
            ["op": "wait", "ms": 200],
            ["op": "find-dump", "path": p("find.json")],
            ["op": "select", "range": [(source as NSString).length, 0]],
            ["op": "save"],
            ["op": "disablePlugin", "name": id],
            ["op": "wait", "ms": 100],
            ["op": "pluginState", "path": p("off.json")],
            ["op": "enablePlugin", "name": id],
            ["op": "wait", "ms": 200],
            ["op": "pluginState", "path": p("on.json")],
            ["op": "type", "text": "!"],
            ["op": "pluginState", "path": p("typed.json")],
            ["op": "action", "name": "undo:"],
            ["op": "wait", "ms": 100],
            ["op": "pluginState", "path": p("undone.json")],
        ])
        XCTAssertEqual(try shown("away.json"), "TODO one x\nтекст 😀 two\nend")
        XCTAssertEqual(try shown("line.json"), "TODO **one** x\nтекст 😀 two\nend")
        XCTAssertEqual(try shown("block.json"), "TODO **one** x\nтекст 😀 **two**\nend", "all lines of the block")
        let status = try XCTUnwrap(state("find.json")["status"] as? String)
        XCTAssertTrue(status.contains("4"), "the search sees what is hidden: \(status)")
        XCTAssertEqual(try shown("off.json"), "TODO **one** x\nтекст 😀 **two**\nend")
        XCTAssertEqual(try shown("on.json"), "TODO one x\nтекст 😀 two\nend")
        XCTAssertEqual(try shown("typed.json"), "TODO one x\nтекст 😀 two\nend!")
        let away = try state("away.json"), undone = try state("undone.json")
        XCTAssertEqual(away["dirty"] as? Bool, false)
        XCTAssertEqual(away["canUndo"] as? Bool, false)
        XCTAssertEqual(undone["text"] as? String, source)
        XCTAssertEqual(undone["canUndo"] as? Bool, false, "one key, one step")
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8), "saved as it was read")
    }

    /// No shortcut by default; the `shortcut` setting adds one without a restart.
    func testRustExampleButtonAndOptionalShortcut() throws {
        let dist = try rustExample()
        let p = { (n: String) in self.root.appendingPathComponent(n).path }
        let id = "dev.znotes.uppercase"
        try run([
            ["op": "type", "text": "привет мир 😀 ok"],
            ["op": "installPlugin", "path": dist.path],
            ["op": "select", "range": [0, 6]],
            ["op": "key", "name": "ctrl+option+cmd+u"],
            ["op": "pluginState", "path": p("a.json")],
            ["op": "pluginCommand", "name": "\(id)/upper"], // what the toolbar button and the menu item run
            ["op": "pluginState", "path": p("b.json")],
            ["op": "action", "name": "undo:"],
            ["op": "pluginSettings", "name": id, "text": "{\"shortcut\": \"ctrl+option+cmd+u\"}"],
            ["op": "select", "range": [7, 3]],
            ["op": "key", "name": "ctrl+option+cmd+u"],
            ["op": "pluginState", "path": p("c.json")],
            ["op": "pluginSettings", "name": id, "text": "{\"shortcut\": \"ctrl+cmd+u\"}"],
            ["op": "pluginState", "path": p("d.json")],
        ])
        func upperItem(_ s: [String: Any]) -> [String: Any]? {
            let sub = (s["menu"] as? [[String: Any]])?.first { $0["title"] as? String == "Uppercase" }?["items"] as? [[String: Any]]
            return sub?.first { $0["title"] as? String == "В верхний регистр" }
        }
        let a = try state("a.json")
        XCTAssertEqual((a["plugins"] as? [[String: Any]])?.first?["loaded"] as? Bool, true)
        XCTAssertNotNil(upperItem(a))
        XCTAssertNil(upperItem(a)?["key"], "no shortcut by default")
        XCTAssertEqual(a["text"] as? String, "привет мир 😀 ok", "the key does nothing without the setting")
        XCTAssertEqual((a["toolbar"] as? [[String: Any]])?.first?["id"] as? String, "upper-button")
        XCTAssertEqual(try state("b.json")["text"] as? String, "ПРИВЕТ мир 😀 ok")
        let c = try state("c.json")
        XCTAssertEqual(upperItem(c)?["key"] as? String, "u", "the setting adds the shortcut without a restart")
        XCTAssertEqual(c["text"] as? String, "привет МИР 😀 ok", "undo restored the first edit, the shortcut made the second")
        XCTAssertEqual(c["notifications"] as? [String], [])
        let d = try state("d.json")
        XCTAssertNil(upperItem(d)?["key"], "a shortcut of znotes is not given to the plugin")
        XCTAssertEqual((d["plugins"] as? [[String: Any]])?.first?["conflicts"] as? [String], ["upper:znotes"])
        XCTAssertEqual((d["plugins"] as? [[String: Any]])?.first?["loaded"] as? Bool, true)
    }

    /// ⌘S on an unchanged tab writes nothing, but plugins still get the «saved» event.
    func testSaveOfUnchangedFileSendsDidSaveWithoutWriting() throws {
        let folder = try fixtureFolder()
        let file = root.appendingPathComponent("mixed.txt")
        let original = Data("one\r\ntwo\nthree\r".utf8)
        try original.write(to: file)
        let log = root.appendingPathComponent("events.log")
        try run([["op": "installPlugin", "path": folder.path]])
        try run([["op": "open", "path": file.path], ["op": "save"]], extraEnv: ["FIXTURE_EVENT_LOG": log.path])
        XCTAssertEqual(try Data(contentsOf: file), original)
        let events = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(events.filter { $0.hasPrefix("5 ") /* ZN_EV_DID_SAVE */ }.count, 1, "\(events)")
    }

    func testDeclinedInstallLeavesNothing() throws {
        let folder = try fixtureFolder()
        try run([
            ["op": "installPlugin", "path": folder.path, "confirm": false],
            ["op": "pluginState", "path": root.appendingPathComponent("s.json").path],
        ])
        XCTAssertEqual((try state("s.json")["plugins"] as? [Any])?.count, 0)
    }
}
