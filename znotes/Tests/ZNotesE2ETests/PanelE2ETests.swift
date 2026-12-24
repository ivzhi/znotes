import Foundation
import XCTest

/// End-to-end tests of plugin panels: the real app, the C fixture that keeps two panels in every tab
/// (FIX_PANELS) and the Rust example.
final class PanelE2ETests: XCTestCase {
    private var root: URL!
    private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let id = "dev.znotes.fixture"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-panel-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Tests

    // Criteria 1 and 2: every tab and window keeps its own panel over a restart: which one, edge, width, scroll position.
    func testPanelsOfTabsAndWindowsComeBackAfterRestart() throws {
        let long = try file("long.txt", (0..<400).map { "line \($0)" }.joined(separator: "\n"))
        let other = try file("other.txt", "other")
        let steps: (String) -> [[String: Any]] = { run in
            [["op": "select-tab", "window": 0, "index": 0],
             ["op": "pluginState", "window": 0, "path": self.path("\(run)-long.json")],
             ["op": "select-tab", "window": 0, "index": 1],
             ["op": "pluginState", "window": 0, "path": self.path("\(run)-other.json")],
             ["op": "pluginState", "window": 1, "path": self.path("\(run)-second.json")],
             ["op": "select-tab", "window": 0, "index": 0]]
        }
        try launch([
            ["op": "installPlugin", "path": try fixture(panels: true).path],
            ["op": "open", "path": long.path],
            command("panel-split-left"),
            ["op": "panel-drag", "size": 333],
            ["op": "scroll", "at": 0.5],
            ["op": "open", "path": other.path],
            command("panel-side-right"),
            ["op": "panel-drag", "size": 180],
            ["op": "action", "name": "newWindow:"],
            command("panel-side-left", window: 1),
        ] + steps("before"), env: ["FIXTURE_EVENT_LOG": path("events.log")])
        // Switching tabs and quitting do not hide a panel: a plugin that remembers "hidden" would not bring it back.
        let visibility = try String(contentsOfFile: path("events.log"), encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("10 ") }
        XCTAssertEqual(visibility.count, 3, "one per shown panel")
        XCTAssertTrue(visibility.allSatisfy { $0.hasSuffix("value=1") }, "\(visibility)")
        try launch([["op": "wait", "ms": 300]] + steps("after"))
        for run in ["before", "after"] {
            let long = try panel("\(run)-long.json"), other = try panel("\(run)-other.json"), second = try panel("\(run)-second.json")
            XCTAssertEqual(long["id"] as? String, "split", run)
            XCTAssertEqual(long["edge"] as? String, "left", run)
            XCTAssertEqual(try XCTUnwrap(long["width"] as? Double), 333, accuracy: 1, run)
            XCTAssertEqual(other["id"] as? String, "side", run)
            XCTAssertEqual(other["edge"] as? String, "right", run)
            XCTAssertEqual(try XCTUnwrap(other["width"] as? Double), 180, accuracy: 1, run)
            XCTAssertEqual(second["id"] as? String, "side", run)
            XCTAssertEqual(second["edge"] as? String, "left", run)
        }
        let before = try XCTUnwrap(json("before-long.json")["visibleRange"] as? [Int])
        let after = try XCTUnwrap(json("after-long.json")["visibleRange"] as? [Int])
        XCTAssertGreaterThan(before[0], 500)
        // Within ten lines of nine characters: the session keeps a height, and TextKit estimates the text above anew after
        // a restart. (`visibleRange` used to be such an estimate too and hid that the text on the screen is another one.)
        XCTAssertEqual(Double(after[0]), Double(before[0]), accuracy: 90, "the same place")
    }

    /// A closed window that comes back: its tabs are detached and attached once, and the panel is where it was.
    func testPanelComesBackWithAClosedWindow() throws {
        let long = try file("long.txt", (0..<400).map { "line \($0)" }.joined(separator: "\n"))
        try launch([
            ["op": "installPlugin", "path": try fixture(panels: true).path],
            ["op": "open", "path": long.path], ["op": "new"], ["op": "type", "text": "x"], ["op": "select-tab", "index": 0],
            command("panel-split-left"), ["op": "panel-drag", "size": 333], ["op": "scroll", "at": 0.5], ["op": "wait", "ms": 200],
            ["op": "pluginState", "path": path("before.json")], ["op": "mark", "path": path("events.log")],
            ["op": "action", "name": "closeWindow:"], ["op": "reopen"], ["op": "wait", "ms": 300],
            ["op": "pluginState", "path": path("after.json")],
        ], env: ["FIXTURE_EVENT_LOG": path("events.log")])
        let before = try panel("before.json"), after = try panel("after.json")
        XCTAssertEqual(after["id"] as? String, "split")
        XCTAssertEqual(after["edge"] as? String, "left")
        XCTAssertEqual(try XCTUnwrap(after["width"] as? Double), 333, accuracy: 1)
        XCTAssertEqual(before["width"] as? Double, after["width"] as? Double)
        XCTAssertEqual(try json("after.json")["visibleRange"] as? [Int], try json("before.json")["visibleRange"] as? [Int])
        let events = try String(contentsOfFile: path("events.log"), encoding: .utf8).split(separator: "\n")
        let types = events.compactMap { Int($0.prefix { $0 != " " }) }.prefix { $0 != 13 }
        XCTAssertEqual(types.filter { $0 == 1 || $0 == 2 }, [2, 2, 1, 1], events.joined(separator: "\n"))
    }

    // Criterion 2: a hidden panel stays hidden.
    func testHiddenPanelStaysHiddenAfterRestart() throws {
        try launch([
            ["op": "installPlugin", "path": try fixture(panels: true).path],
            ["op": "type", "text": "abc"],
            command("panel-split-right"),
            command("panel-hide"),
        ])
        try launch([["op": "wait", "ms": 300], ["op": "pluginState", "path": path("s.json")],
                    command("panel-show-split"), ["op": "pluginState", "path": path("shown.json")]])
        XCTAssertEqual(try panel("s.json")["visible"] as? Bool, false)
        XCTAssertEqual(try panel("shown.json")["id"] as? String, "split")
    }

    // Criterion 4: exactly one event for every way a file gets, changes or loses its name.
    func testAttachAndDetachFollowTheFileName() throws {
        let a = try file("a.md", "a"), b = try file("b.md", "b")
        let log = path("events.log")
        try launch([
            ["op": "installPlugin", "path": try fixture(panels: false, activation: #"{"extensions": ["md"]}"#).path],
            ["op": "open", "path": a.path],                       // replaces the empty tab: 1
            ["op": "open", "path": b.path],                       // new tab: 1
            ["op": "action", "name": "closeTab:"],                // 2
            ["op": "action", "name": "reopenClosedTab:"],         // 1
            ["op": "save-as", "path": path("b.txt")],             // 5 under the old name, 2
            ["op": "wait", "ms": 100],
            ["op": "save-as", "path": path("c.md")],              // 1
            ["op": "wait", "ms": 100],
            ["op": "save"],                                       // still the same name
            ["op": "action", "name": "newDocument:"],
            ["op": "type", "text": "x"],
            ["op": "save-as", "path": path("new.md")],            // 1
            ["op": "wait", "ms": 100],
        ], env: ["FIXTURE_EVENT_LOG": log])
        let events = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let types = events.compactMap { Int($0.prefix { $0 != " " }) }
        let running = types.prefix { $0 != 13 } // before the app quits
        XCTAssertEqual(running.filter { $0 == 1 || $0 == 2 }, [1, 1, 2, 1, 2, 1, 1], events.joined(separator: "\n"))
    }

    // Criterion 8: the terminal works next to an open panel and keeps its height; the panel keeps its width.
    func testTerminalWorksTogetherWithAnOpenPanel() throws {
        try launch([
            ["op": "installPlugin", "path": try fixture(panels: true).path],
            ["op": "type", "text": "abc"],
            ["op": "console-toggle"],
            ["op": "panel-size", "size": 170],
            ["op": "dump", "path": path("alone.json")],
            command("panel-side-left"),
            ["op": "panel-drag", "size": 210],
            ["op": "console-send", "text": "echo __ZN_OK''_1__\\n"],
            ["op": "console-wait-for", "text": "__ZN_OK_1__"],
            ["op": "dump", "path": path("both.json")],
            ["op": "console-toggle"],
            ["op": "dump", "path": path("closed.json")],
        ])
        let alone = try window("alone.json"), both = try window("both.json"), closed = try window("closed.json")
        let height = { (w: [String: Any]) in (w["console"] as? [String: Any])?["panelHeight"] as? Double }
        let width = { (w: [String: Any]) in (w["panel"] as? [String: Any])?["width"] as? Double }
        XCTAssertEqual(try XCTUnwrap(height(alone)), 170, accuracy: 1)
        XCTAssertEqual(height(both), height(alone))
        XCTAssertEqual(try XCTUnwrap(width(both)), 210, accuracy: 1)
        XCTAssertEqual(width(closed), width(both), "closing the terminal does not touch the panel")
    }

    // Criterion 1: the example's panels on both sides, their content, scrolling together, and the restart.
    func testRustExamplePanels() throws {
        let example = try rustExample()
        let text = try file("words.txt", (0..<300).map { "слово \($0)" }.joined(separator: "\n"))
        let ex = { (c: String) in self.command(c, plugin: "dev.znotes.uppercase") }
        try launch([
            ["op": "installPlugin", "path": example.path],
            ["op": "open", "path": text.path],
            ex("words-right"), ["op": "pluginState", "path": path("words-right.json")],
            ex("words-left"), ["op": "pluginState", "path": path("words-left.json")],
            ex("split-right"), ["op": "pluginState", "path": path("split-right.json")],
            ex("split-left"), ["op": "scroll", "at": 0.5], ["op": "wait", "ms": 200],
            ["op": "pluginState", "path": path("split-left.json")],
        ])
        for (name, id, edge) in [("words-right", "words", "right"), ("words-left", "words", "left"),
                                 ("split-right", "preview", "right"), ("split-left", "preview", "left")] {
            let s = try json("\(name).json"), p = try panel("\(name).json")
            XCTAssertEqual(p["id"] as? String, id, name)
            XCTAssertEqual(p["edge"] as? String, edge, name)
            XCTAssertEqual(s["notifications"] as? [String], [], name)
            let shown = p["text"] as? String ?? ""
            if id == "words" { XCTAssertEqual(shown, "Слов: 600", name) } else { try assertPreview(s, shown, name) }
        }
        try launch([["op": "wait", "ms": 500], ["op": "pluginState", "path": path("restart.json")]])
        let s = try json("restart.json"), p = try panel("restart.json")
        XCTAssertEqual(p["id"] as? String, "preview")
        XCTAssertEqual(p["edge"] as? String, "left")
        try assertPreview(s, p["text"] as? String ?? "", "restart")
        XCTAssertGreaterThan((s["visibleRange"] as? [Int])?[0] ?? 0, 500, "still scrolled")
    }

    // The preview shows the lines the editor shows after typing, a paste-sized insertion, a deletion and undo.
    func testRustExamplePreviewFollowsEdits() throws {
        let example = try rustExample()
        let text = try file("words.txt", (0..<300).map { "слово \($0)" }.joined(separator: "\n"))
        let state = { (name: String) -> [[String: Any]] in
            [["op": "wait", "ms": 300], ["op": "pluginState", "path": self.path("\(name).json")]]
        }
        let open: [[String: Any]] = [
            ["op": "installPlugin", "path": example.path],
            ["op": "open", "path": text.path],
            command("split-right", plugin: "dev.znotes.uppercase"),
        ]
        let type: [[String: Any]] = [["op": "type", "text": "раз\nдва\nтри\n", "intervalMs": 20]]
        let insert: [[String: Any]] = [["op": "type", "text": "четыре\nпять\n"]]
        let undo: [[String: Any]] = [["op": "action", "name": "undo:"]]
        let delete: [[String: Any]] = [["op": "select", "range": [0, 30]], ["op": "command", "name": "deleteBackward:"]]
        try launch(open + state("before") + type + state("typing") + insert + state("insertion") + undo + state("undo")
                    + delete + state("deletion"))
        var previous = try json("before.json")["visibleRange"] as? [Int]
        for name in ["typing", "insertion", "undo", "deletion"] {
            let s = try json("\(name).json"), range = s["visibleRange"] as? [Int]
            XCTAssertNotEqual(range, previous, "\(name) moved the lines")
            try assertPreview(s, try panel("\(name).json")["text"] as? String ?? "", name)
            previous = range
        }
    }

    private func assertPreview(_ s: [String: Any], _ shown: String, _ message: String) throws {
        let r = try XCTUnwrap(s["visibleRange"] as? [Int], message), text = try XCTUnwrap(s["text"] as? String)
        XCTAssertEqual(shown, (text as NSString).substring(with: NSRange(location: r[0], length: r[1])).uppercased(), message)
    }

    // MARK: Helpers

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func command(_ name: String, plugin: String? = nil, window: Int? = nil) -> [String: Any] {
        var step: [String: Any] = ["op": "pluginCommand", "name": "\(plugin ?? id)/\(name)"]
        if let window { step["window"] = window }
        return step
    }

    private func json(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(name))) as? [String: Any], name)
    }

    private func panel(_ name: String) throws -> [String: Any] { try XCTUnwrap(json(name)["panel"] as? [String: Any], name) }

    private func window(_ name: String) throws -> [String: Any] { try XCTUnwrap((json(name)["windows"] as? [[String: Any]])?.first, name) }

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

    private func fixture(panels: Bool, activation: String = "\"global\"") throws -> URL {
        let folder = root.appendingPathComponent("fixture-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["clang", "-dynamiclib", "-arch", "arm64", "-O1",
                       "-I", packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                       packageRoot.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path,
                       "-o", folder.appendingPathComponent("libfixture.dylib").path] + (panels ? ["-DFIX_PANELS"] : [])
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        _ = try file("fixture-plugin/plugin.json", """
        {"id": "\(id)", "name": "Fixture", "version": "1.0.0", "api_version": 1, "library": "libfixture.dylib",
         "permissions": ["editor.read", "editor.write", "ui"], "activation": \(activation)}
        """)
        return folder
    }

    private func launch(_ steps: [[String: Any]], env extra: [String: String] = [:]) throws {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: script)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        p.environment = env.merging(extra) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL); XCTFail("app did not quit") }
        XCTAssertEqual(p.terminationReason, .exit)
        XCTAssertEqual(p.terminationStatus, 0, "a wait step timed out")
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
