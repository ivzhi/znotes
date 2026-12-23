import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesPlugins

/// Criterion 7: the Swift fixture written with ZNotesPluginKit loads through the real loader and runs its command.
final class SwiftKitTests: PluginTestCase {
    /// `libZNTestPluginSwift.dylib`, built by `swift build` next to the test bundle, or in $ZNOTES_TEST_PLUGINS_DIR.
    func swiftFixtureLibrary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        let dirs = [env["ZNOTES_TEST_PLUGINS_DIR"].map { URL(fileURLWithPath: $0) },
                    Bundle(for: Self.self).bundleURL.deletingLastPathComponent()].compactMap { $0 }
        for d in dirs {
            let lib = d.appendingPathComponent("libZNTestPluginSwift.dylib")
            if FileManager.default.fileExists(atPath: lib.path) { return lib }
        }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("libZNTestPluginSwift.dylib not built (swift build --product ZNTestPluginSwift)") }
        throw XCTSkip("libZNTestPluginSwift.dylib not built")
    }

    func testSwiftPluginLoadsAndRunsCommand() throws {
        let folder = root.appendingPathComponent("swift-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try swiftFixtureLibrary(), to: folder.appendingPathComponent("libZNTestPluginSwift.dylib"))
        try """
        {"id": "dev.znotes.swift-fixture", "name": "Swift fixture", "version": "1.0.0", "api_version": 1,
         "library": "libZNTestPluginSwift.dylib", "permissions": ["editor.read", "editor.write", "ui"], "activation": "global"}
        """.write(to: folder.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try install(folder)
        ui.makePanelView = { _ in NSView() }
        let d = doc("abc def ghi")
        let inst = try runtime.enable("dev.znotes.swift-fixture")
        XCTAssertTrue(inst.alive)
        XCTAssertEqual(runtime.commands.commands(of: inst.id).map(\.id), ["upper", "nothing", "panel"])
        XCTAssertEqual(runtime.commands.commands(of: inst.id).first?.shortcut?.description, Shortcut(parsing: "ctrl+option+cmd+s")?.description)
        XCTAssertEqual(runtime.toolbarItems(for: d).map(\.id), ["upper-button"])

        d.selection = PluginSelection(kind: .multi, ranges: [NSRange(location: 0, length: 3), NSRange(location: 8, length: 3)])
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "upper", doc: d), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "ABC def GHI")
        XCTAssertEqual(d.applyCount, 1, "one apply_edits call = one undo step")
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "nothing", doc: d), ZnStatus(ZN_ERR_PLUGIN))
        XCTAssertTrue(inst.alive, "ZN_ERR_PLUGIN keeps the plugin enabled")

        // Panels and scrolling of the kit.
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "panel", doc: d), ZnStatus(ZN_OK))
        let panel = try XCTUnwrap(runtime.visiblePanel(for: d))
        XCTAssertEqual([panel.id, panel.title, panel.edge.name, "\(panel.size)"], ["side", "Swift", "left", "180.0"])
        let label = try XCTUnwrap((panel.view as? NSView)?.subviews.first as? NSTextField)
        XCTAssertEqual(label.stringValue, "0+11")
        XCTAssertEqual(d.scrolls.map(\.offset), [11])

        runtime.disable(inst.id)
        XCTAssertTrue(runtime.commands.commands(of: inst.id).isEmpty)
        XCTAssertTrue(try runtime.enable(inst.id).alive, "enabling again creates a fresh plugin instance")
    }
}
