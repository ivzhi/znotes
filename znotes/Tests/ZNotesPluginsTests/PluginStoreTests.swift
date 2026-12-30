import Darwin
import Foundation
import XCTest
import ZNotesCore
import ZNotesPluginABI
@testable import ZNotesPlugins

/// Criteria 9 (quarantine), 11 (settings and session compatibility), 20 (manifest validation), 8 (layout, Swift side).
final class PluginStoreTests: PluginTestCase {

    private func folder(manifest: String, files: [String: String] = ["libx.dylib": "not really a dylib"]) throws -> URL {
        let f = root.appendingPathComponent("src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        try manifest.write(to: f.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        for (name, content) in files { try content.write(to: f.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        return f
    }

    private func manifest(id: String = "dev.znotes.x", version: String = "1.0.0", library: String = "libx.dylib") -> String {
        """
        {"id": "\(id)", "name": "X", "version": "\(version)", "api_version": 1, "library": "\(library)"}
        """
    }

    /// Everything under the temporary root except the plugin sources (to check nothing leaks out of plugins/).
    private func filesOutsidePlugins() -> [String] {
        let e = FileManager.default.enumerator(atPath: root.path)!
        return e.compactMap { $0 as? String }.filter { !$0.hasPrefix("src-") && !$0.hasPrefix("support/plugins") && $0 != "support" }
    }

    // MARK: Criterion 20

    func testManifestValidationRejectsDangerousValues() throws {
        let cases: [(String, PluginError)] = [
            (manifest(id: "../../x"), .invalidID("../../x")),
            (manifest(id: "dev/znotes"), .invalidID("dev/znotes")),
            (manifest(id: "Dev.Znotes"), .invalidID("Dev.Znotes")),
            (manifest(id: "single"), .invalidID("single")),
            (manifest(version: "1.0"), .invalidVersion("1.0")),
            (manifest(version: "../1.0.0"), .invalidVersion("../1.0.0")),
            (manifest(library: "lib/x.dylib"), .invalidLibraryName("lib/x.dylib")),
            (manifest(library: "/usr/lib/libz.dylib"), .invalidLibraryName("/usr/lib/libz.dylib")),
            (manifest(library: "..dylib"), .invalidLibraryName("..dylib")),
            (manifest(library: "libx.so"), .invalidLibraryName("libx.so")),
        ]
        for (m, expected) in cases {
            let f = try folder(manifest: m)
            XCTAssertThrowsError(try store.inspect(f), m) { e in
                XCTAssertEqual(e as? PluginError, expected)
                XCTAssertFalse((e as! PluginError).message.text(in: .russian).isEmpty)
            }
        }
        XCTAssertEqual(filesOutsidePlugins(), [])
        XCTAssertTrue(store.records.isEmpty)
    }

    func testManifestMistakesAreNamed() throws {
        let noName = try folder(manifest: #"{"id": "dev.znotes.x", "version": "1.0.0", "api_version": 1, "library": "libx.dylib"}"#)
        XCTAssertThrowsError(try store.inspect(noName)) { XCTAssertEqual($0 as? PluginError, .manifestKeyMissing("name")) }
        let activation = manifest().replacingOccurrences(of: "\"name\"", with: "\"activation\": \"always\", \"name\"")
        XCTAssertThrowsError(try store.inspect(try folder(manifest: activation))) {
            XCTAssertEqual($0 as? PluginError, .unknownActivation("always"))
        }
    }

    // MARK: Built-in plugins

    /// The session is saved on the main thread, which must not wait for the disk.
    func testBuiltinPluginsAreReadOnlyOnce() throws {
        let dir = root.appendingPathComponent("builtin")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder(manifest: manifest()), to: dir.appendingPathComponent("x"))
        makeRuntime()
        let id = try XCTUnwrap(store.records.first).id
        let tab = UUID()
        runtime.restoreTabState(tab, [id: TabPluginState(attached: true), "dev.znotes.gone": TabPluginState(attached: true)])
        try FileManager.default.removeItem(at: dir)
        XCTAssertEqual(runtime.tabStateForSession(tab).map { Array($0.keys) }, [id])
        store.setEnabled(id, false)
        XCTAssertEqual(store.records.map(\.enabled), [false], "what the user chooses is seen at once")
        makeRuntime()
        XCTAssertTrue(store.records.isEmpty, "the next launch reads them again")
    }

    // MARK: Why a plugin was disabled (AC-23)

    private func installed() throws -> String {
        try store.install(store.inspect(folder(manifest: manifest())), stripQuarantine: false).id
    }

    func testReasonIsShownInTheLanguageOfTheNextLaunch() throws {
        let id = try installed()
        store.setEnabled(id, false, reason: PluginError.initFailed(7).message)
        let next = try XCTUnwrap(PluginStore(root: store.root, builtinRoot: nil).record(id))
        XCTAssertEqual(next.disabledReason(in: .russian), "Инициализация плагина не удалась (код 7).")
        XCTAssertEqual(next.disabledReason(in: .english), "The plugin failed to initialize (code 7).")
        // Also in a language that comes with znotes.
        let shipped = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("plugins/lang-es/strings.json")
        let spanish = LanguageTag("es")!
        L10n.catalog = try L10nCatalog(language: spanish, strings: Data(contentsOf: shipped))
        defer { L10n.catalog = nil }
        XCTAssertEqual(next.disabledReason(in: spanish), "El plugin no se ha podido inicializar (código 7).")
        // The words of the plugin itself stay as they are.
        store.setEnabled(id, false, reason: LMessage(verbatim: "сбой {0}"))
        XCTAssertEqual(PluginStore(root: store.root, builtinRoot: nil).record(id)?.disabledReason(in: .english), "сбой {0}")
        store.setEnabled(id, true)
        XCTAssertNil(PluginStore(root: store.root, builtinRoot: nil).record(id)?.disabledReason(in: .english))
    }

    func testReasonSavedByAnOlderVersionStaysAsItWasWritten() throws {
        let id = try installed()
        store.setEnabled(id, false, reason: PluginError.initFailed(7).message)
        let url = store.root.appendingPathComponent("state.json")
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var plugins = try XCTUnwrap(state["plugins"] as? [String: [String: Any]])
        XCTAssertNotNil(plugins[id]?["disabledReason"] as? String, "an older version still reads the file")
        plugins[id]?["disabledMessage"] = nil
        plugins[id]?["disabledReason"] = "готовая фраза"
        state["plugins"] = plugins
        try JSONSerialization.data(withJSONObject: state).write(to: url)
        for language in [LanguageTag.russian, .english] {
            XCTAssertEqual(PluginStore(root: store.root, builtinRoot: nil).record(id)?.disabledReason(in: language), "готовая фраза")
        }
    }

    // MARK: Files

    func testSymlinksAnywhereInThePluginAreRejected() throws {
        let f = try folder(manifest: manifest(library: "libx.dylib"), files: ["real.dylib": "x"])
        try FileManager.default.createSymbolicLink(atPath: f.appendingPathComponent("libx.dylib").path, withDestinationPath: "/usr/lib/libz.dylib")
        XCTAssertThrowsError(try store.inspect(f)) { XCTAssertEqual($0 as? PluginError, .symlinkInPlugin("libx.dylib")) }
        let g = try folder(manifest: manifest())
        try FileManager.default.createDirectory(at: g.appendingPathComponent("res"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: g.appendingPathComponent("res/escape").path, withDestinationPath: "/etc")
        XCTAssertThrowsError(try store.inspect(g)) { XCTAssertEqual($0 as? PluginError, .symlinkInPlugin("res/escape")) }
        // The plugin folder itself being a link.
        let link = root.appendingPathComponent("src-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try folder(manifest: manifest()))
        XCTAssertThrowsError(try store.inspect(link))
        XCTAssertEqual(filesOutsidePlugins().filter { !$0.hasPrefix("src") }, [])
    }

    func testMissingLibraryAndBuiltinConflict() throws {
        XCTAssertThrowsError(try store.inspect(try folder(manifest: manifest(library: "libother.dylib")))) {
            XCTAssertEqual($0 as? PluginError, .libraryMissing("libother.dylib"))
        }
        let builtin = root.appendingPathComponent("builtin/x")
        try FileManager.default.createDirectory(at: builtin, withIntermediateDirectories: true)
        try manifest().write(to: builtin.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        makeRuntime()
        XCTAssertThrowsError(try store.inspect(try folder(manifest: manifest()))) {
            XCTAssertEqual($0 as? PluginError, .builtinConflict("dev.znotes.x"))
            XCTAssertTrue(($0 as! PluginError).message.text(in: .russian).contains("Встроенный плагин"))
        }
        XCTAssertEqual(store.record("dev.znotes.x")?.builtin, true)
    }

    private func addBuiltin() throws -> URL {
        let dir = root.appendingPathComponent("builtin/x")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try manifest().write(to: dir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try "x".write(to: dir.appendingPathComponent("libx.dylib"), atomically: true, encoding: .utf8)
        return dir
    }

    func testBuiltinIsOnFromTheStartAndCannotBeRemoved() throws {
        let dir = try addBuiltin()
        makeRuntime()
        XCTAssertEqual(store.record("dev.znotes.x")?.enabled, true)
        store.uninstall("dev.znotes.x")
        XCTAssertNotNil(store.record("dev.znotes.x"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
    }

    /// A build without a built-in plugin whose state is saved (it was turned off): nothing to load, no error.
    func testBuiltinMissingInThisBuildIsLeftOut() throws {
        let dir = try addBuiltin()
        makeRuntime()
        store.setEnabled("dev.znotes.x", false)
        try FileManager.default.removeItem(at: dir)
        makeRuntime()
        XCTAssertNil(store.record("dev.znotes.x"))
        XCTAssertTrue(store.records.isEmpty)
        _ = try addBuiltin()
        makeRuntime()
        XCTAssertEqual(store.record("dev.znotes.x")?.enabled, false, "the choice is remembered")
    }

    /// `host.data_dir` outlives the app and an update of the plugin, but not its removal.
    func testPluginDataStaysUntilUninstall() throws {
        try install(try folder(manifest: manifest()))
        let file = try XCTUnwrap(store.makeDataDirectory("dev.znotes.x")).appendingPathComponent("f")
        try "kept".write(to: file, atomically: true, encoding: .utf8)
        makeRuntime() // the next launch cleans plugins/
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "kept")
        try install(try folder(manifest: manifest(version: "1.1.0")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        store.uninstall("dev.znotes.x")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.dataDirectory("dev.znotes.x").path))
    }

    func testHostSettingKeysAreReserved() throws {
        let m = manifest().replacingOccurrences(of: "\"library\"", with: "\"settings\": [{\"key\": \"host.x\", \"type\": \"bool\", \"default\": true}], \"library\"")
        XCTAssertThrowsError(try store.inspect(try folder(manifest: m))) { XCTAssertEqual($0 as? PluginError, .reservedSettingKey("host.x")) }
    }

    func testInstallGoesToAFreshDirectoryEachTime() throws {
        let f = try folder(manifest: manifest())
        let a = try install(f)
        let b = try install(f)
        XCTAssertEqual(a.directory, "dev.znotes.x/1.0.0-1")
        XCTAssertEqual(b.directory, "dev.znotes.x/1.0.0-2")
        XCTAssertEqual(store.record("dev.znotes.x")?.source, f.standardizedFileURL.path)
        store.uninstall("dev.znotes.x")
        XCTAssertNil(store.record("dev.znotes.x"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.appendingPathComponent("dev.znotes.x").path))
    }

    // MARK: Criterion 9: quarantine

    func testQuarantineIsDetectedAndRemovedOnlyFromTheInstalledCopy() throws {
        let f = try folder(manifest: manifest())
        let lib = f.appendingPathComponent("libx.dylib").path
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-w", PluginStore.quarantineAttribute, "0081;00000000;Safari;", lib]
        try xattr.run()
        xattr.waitUntilExit()
        XCTAssertTrue(PluginStore.hasQuarantine(lib))
        let candidate = try store.inspect(f)
        XCTAssertTrue(candidate.quarantined)
        // Cancel = no install call: nothing is created.
        XCTAssertNil(store.record("dev.znotes.x"))
        let r = try store.install(candidate, stripQuarantine: true)
        let installed = store.directory(of: r).appendingPathComponent("libx.dylib").path
        XCTAssertFalse(PluginStore.hasQuarantine(installed), "the installed copy is clean")
        XCTAssertTrue(PluginStore.hasQuarantine(lib), "the source folder is untouched")
        // Without stripping (not used by the app, shows that copying keeps the attribute).
        let kept = try store.install(candidate, stripQuarantine: false)
        XCTAssertTrue(PluginStore.hasQuarantine(store.directory(of: kept).appendingPathComponent("libx.dylib").path))
    }

    // MARK: Criterion 11: settings.json and session

    func testPluginSettingsWriteKeepsEverythingElse() throws {
        let url = root.appendingPathComponent("settings.json")
        let original = """
        {"fontSize": 15, "terminal": {"shell": "/bin/zsh"}, "handEdited": [1, 2, {"x": null}],
         "plugins": {"dev.other": {"a": 1}, "dev.znotes.x": {"old": true}}}
        """
        try original.write(to: url, atomically: true, encoding: .utf8)
        try SettingsStore(url: url).change([(["plugins", "dev.znotes.x"], .object(["skipCode": .bool(true)]))])
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
        XCTAssertEqual(v["fontSize"], .number(15))
        XCTAssertEqual(v["terminal"]?["shell"], .string("/bin/zsh"))
        XCTAssertEqual(v["handEdited"], .array([.number(1), .number(2), .object(["x": .null])]))
        XCTAssertEqual(v["plugins"]?["dev.other"], .object(["a": .number(1)]))
        XCTAssertEqual(v["plugins"]?["dev.znotes.x"], .object(["skipCode": .bool(true)]))
        // AppSettings round-trips the plugins section.
        let s = AppSettings.load(from: url)
        XCTAssertEqual(s.fontSize, 15)
        XCTAssertEqual(s.plugins?["dev.other"], .object(["a": .number(1)]))
        // Removal (uninstall).
        try SettingsStore(url: url).change([(["plugins", "dev.znotes.x"], nil)])
        let w = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
        XCTAssertNil(w["plugins"]?["dev.znotes.x"])
        XCTAssertNotNil(w["plugins"]?["dev.other"])
    }

    func testBrokenSettingsFileIsNeverOverwritten() throws {
        let url = root.appendingPathComponent("settings.json")
        let broken = "{\"fontSize\": 15, oops"
        try broken.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try SettingsStore(url: url).change([(["plugins", "x"], .bool(true))]))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), broken)
    }

    func testOldSessionAndSettingsWithoutPluginFieldsStillLoad() throws {
        let tab = """
        {"id": "\(UUID().uuidString)", "isDirty": false, "hasContent": true, "encoding": "utf8", "hasBOM": false,
         "lineEnding": "lf", "selection": [0, 0], "scrollY": 0}
        """
        let t = try JSONDecoder().decode(TabState.self, from: Data(tab.utf8))
        XCTAssertNil(t.plugins)
        var withPlugins = t
        withPlugins.plugins = ["dev.znotes.x": TabPluginState(attached: true, docState: "AAE=")]
        let again = try JSONDecoder().decode(TabState.self, from: JSONEncoder().encode(withPlugins))
        XCTAssertEqual(again, withPlugins)
        let s = try JSONDecoder().decode(AppSettings.self, from: Data("{\"fontSize\": 12}".utf8))
        XCTAssertNil(s.plugins)
        XCTAssertEqual(s.fontSize, 12)
    }

    // MARK: The Swift kit

    func testSwiftKitCallsOfRevision2() throws {
        let folder = root.appendingPathComponent("swift-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = try SwiftKitTests().swiftFixtureLibrary()
        try FileManager.default.copyItem(at: library, to: folder.appendingPathComponent(library.lastPathComponent))
        try """
        {"id": "dev.znotes.swift-fixture", "name": "Swift fixture", "version": "1.0.0", "api_version": 1,
         "library": "\(library.lastPathComponent)", "activation": "global"}
        """.write(to: folder.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try install(folder)
        let d = doc("abc")
        let inst = try runtime.enable("dev.znotes.swift-fixture")
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "revision2", doc: d), ZnStatus(ZN_OK))
        XCTAssertEqual(runtime.toolbarItems(for: d).map(\.state), [3 << UInt32(ZN_TB_STATE_SELECTED_SHIFT)])
        let layer = try XCTUnwrap(d.layers[.init(plugin: inst.id, layer: 0)])
        XCTAssertEqual(layer.map(\.reveal), [.inside(NSRange(location: 0, length: 1))])
        XCTAssertEqual(layer.map(\.widgetHeight), [20])
        XCTAssertEqual(layer.map(\.isChecked), [true])
        XCTAssertEqual(d.listCommands.map(\.command), [.toggleDone])
        XCTAssertEqual(d.saves?.count, 1)
    }

    // MARK: Criterion 8: struct layout seen from Swift equals the C compiler's

    func testSwiftLayoutMatchesC() {
        var c: [String: Int] = [:]
        for i in 0..<zn_abi_layout_count() { c[String(cString: zn_abi_layout_name(i))] = zn_abi_layout_value(i) }
        func size<T>(_ t: T.Type) -> Int { MemoryLayout<T>.size }
        let swift: [String: Int] = [
            "ZnStr": size(ZnStr.self), "ZnBuf": size(ZnBuf.self), "ZnArray": size(ZnArray.self), "ZnRange": size(ZnRange.self),
            "ZnDocInfo": size(ZnDocInfo.self), "ZnDocInfo.rev": MemoryLayout<ZnDocInfo>.offset(of: \.rev)!,
            "ZnDocInfo.path": MemoryLayout<ZnDocInfo>.offset(of: \.path)!,
            "ZnEdit": size(ZnEdit.self), "ZnEdit.text": MemoryLayout<ZnEdit>.offset(of: \.text)!,
            "ZnSelection": size(ZnSelection.self), "ZnSelection.ranges": MemoryLayout<ZnSelection>.offset(of: \.ranges)!,
            "ZnSelection.block": MemoryLayout<ZnSelection>.offset(of: \.block)!,
            "ZnCommandDesc": size(ZnCommandDesc.self), "ZnCommandDesc.id": MemoryLayout<ZnCommandDesc>.offset(of: \.id)!,
            "ZnCommandDesc.shortcut": MemoryLayout<ZnCommandDesc>.offset(of: \.shortcut)!,
            "ZnToolbarItem": size(ZnToolbarItem.self), "ZnToolbarItem.command_id": MemoryLayout<ZnToolbarItem>.offset(of: \.command_id)!,
            "ZnToolbarItem.options": MemoryLayout<ZnToolbarItem>.offset(of: \.options)!,
            "ZnPanelDesc": size(ZnPanelDesc.self), "ZnPanelDesc.size": MemoryLayout<ZnPanelDesc>.offset(of: \.size)!,
            "ZnPanelDesc.title": MemoryLayout<ZnPanelDesc>.offset(of: \.title)!,
            "ZnDecoration": size(ZnDecoration.self), "ZnDecoration.range": MemoryLayout<ZnDecoration>.offset(of: \.range)!,
            "ZnDecoration.kind": MemoryLayout<ZnDecoration>.offset(of: \.kind)!,
            "ZnDecoration.font_scale": MemoryLayout<ZnDecoration>.offset(of: \.font_scale)!,
            "ZnDecoration.bar_token": MemoryLayout<ZnDecoration>.offset(of: \.bar_token)!,
            "ZnDecoration.widget_width": MemoryLayout<ZnDecoration>.offset(of: \.widget_width)!,
            "ZnDecoration.widget_data": MemoryLayout<ZnDecoration>.offset(of: \.widget_data)!,
            "ZnDecoration.reveal_range": MemoryLayout<ZnDecoration>.offset(of: \.reveal_range)!,
            "ZnDecoration.widget_height": MemoryLayout<ZnDecoration>.offset(of: \.widget_height)!,
            "ZnDecoration.reserved": MemoryLayout<ZnDecoration>.offset(of: \.reserved)!,
            "ZnTableCell": size(ZnTableCell.self), "ZnTableCell.range": MemoryLayout<ZnTableCell>.offset(of: \.range)!,
            "ZnTableCell.before": MemoryLayout<ZnTableCell>.offset(of: \.before)!, "ZnTableCell.after": MemoryLayout<ZnTableCell>.offset(of: \.after)!,
            "ZnTable": size(ZnTable.self), "ZnTable.aligns": MemoryLayout<ZnTable>.offset(of: \.aligns)!,
            "ZnTable.cells": MemoryLayout<ZnTable>.offset(of: \.cells)!,
            "ZnTableCursor": size(ZnTableCursor.self), "ZnTableCursor.row": MemoryLayout<ZnTableCursor>.offset(of: \.row)!,
            "ZnTableCursor.columns": MemoryLayout<ZnTableCursor>.offset(of: \.columns)!,
            "ZnTableCursor.deco_id": MemoryLayout<ZnTableCursor>.offset(of: \.deco_id)!,
            "ZnWidgetText": size(ZnWidgetText.self), "ZnWidgetText.text": MemoryLayout<ZnWidgetText>.offset(of: \.text)!,
            "ZnLayout": size(ZnLayout.self), "ZnLayout.rule_token": MemoryLayout<ZnLayout>.offset(of: \.rule_token)!,
            "ZnLayout.line_height": MemoryLayout<ZnLayout>.offset(of: \.line_height)!, "ZnLayout.rule_width": MemoryLayout<ZnLayout>.offset(of: \.rule_width)!,
            "ZnLayout.indent": MemoryLayout<ZnLayout>.offset(of: \.indent)!, "ZnLayout.hang": MemoryLayout<ZnLayout>.offset(of: \.hang)!,
            "ZN_WIDGET_TEXT_MIN_SIZE": PluginRuntime.minWidgetTextSize, "ZN_LAYOUT_MIN_SIZE": PluginRuntime.minLayoutSize,
            "ZnSyntax": size(ZnSyntax.self), "ZnSyntax.code": MemoryLayout<ZnSyntax>.offset(of: \.code)!, "ZnSyntax.language": MemoryLayout<ZnSyntax>.offset(of: \.language)!,
            "ZN_SYNTAX_MIN_SIZE": PluginRuntime.minSyntaxSize,
            "ZN_EDIT_MIN_SIZE": PluginRuntime.minEditSize, "ZN_TABLE_MIN_SIZE": PluginRuntime.minTableSize,
            "ZN_TABLE_CELL_MIN_SIZE": MemoryLayout<ZnTableCell>.offset(of: \.after)! + size(ZnStr.self),
            "ZnEvent": size(ZnEvent.self), "ZnEvent.doc": MemoryLayout<ZnEvent>.offset(of: \.doc)!,
            "ZnEvent.range": MemoryLayout<ZnEvent>.offset(of: \.range)!, "ZnEvent.text": MemoryLayout<ZnEvent>.offset(of: \.text)!,
            "ZnEvent.deco_id": MemoryLayout<ZnEvent>.offset(of: \.deco_id)!, "ZnEvent.key": MemoryLayout<ZnEvent>.offset(of: \.key)!,
            "ZnHostApiV1": size(ZnHostApiV1.self), "ZnHostApiV1.log": MemoryLayout<ZnHostApiV1>.offset(of: \.log)!,
            "ZnHostApiV1.apply_edits": MemoryLayout<ZnHostApiV1>.offset(of: \.apply_edits)!,
            "ZnHostApiV1.register_command": MemoryLayout<ZnHostApiV1>.offset(of: \.register_command)!,
            "ZnHostApiV1.panel_create": MemoryLayout<ZnHostApiV1>.offset(of: \.panel_create)!,
            "ZnHostApiV1.set_decorations": MemoryLayout<ZnHostApiV1>.offset(of: \.set_decorations)!,
            "ZnHostApiV1.setting_string": MemoryLayout<ZnHostApiV1>.offset(of: \.setting_string)!,
            "ZnHostApiV1.translate": MemoryLayout<ZnHostApiV1>.offset(of: \.translate)!,
            "ZnHostApiV1.run_host_command": MemoryLayout<ZnHostApiV1>.offset(of: \.run_host_command)!,
            "ZnHostApiV1.table_cursor_get": MemoryLayout<ZnHostApiV1>.offset(of: \.table_cursor_get)!,
            "ZnHostApiV1.table_cursor_set": MemoryLayout<ZnHostApiV1>.offset(of: \.table_cursor_set)!,
            "ZnHostApiV1.set_text_column": MemoryLayout<ZnHostApiV1>.offset(of: \.set_text_column)!,
            "ZnHostApiV1.set_status": MemoryLayout<ZnHostApiV1>.offset(of: \.set_status)!,
            "ZnPluginApiV1": size(ZnPluginApiV1.self), "ZnPluginApiV1.ctx": MemoryLayout<ZnPluginApiV1>.offset(of: \.ctx)!,
            "ZnPluginApiV1.on_command": MemoryLayout<ZnPluginApiV1>.offset(of: \.on_command)!,
            "ZnPluginApiV1.will_release_widget_view": MemoryLayout<ZnPluginApiV1>.offset(of: \.will_release_widget_view)!,
            "ZN_PLUGIN_API_V1_MIN_SIZE": PluginRuntime.minPluginTableSize,
            "ZN_TOOLBAR_ITEM_MIN_SIZE": MemoryLayout<ZnToolbarItem>.offset(of: \.command_id)! + size(ZnStr.self),
            "ZN_DECORATION_MIN_SIZE": MemoryLayout<ZnDecoration>.offset(of: \.bar_token)! + 4,
        ]
        XCTAssertEqual(Set(swift.keys), Set(c.keys), "every C row has a Swift counterpart")
        for (k, v) in c { XCTAssertEqual(swift[k], v, k) }
    }
}
