import Darwin
import Foundation
import XCTest
import ZNotesCore
import ZNotesPluginABI
@testable import ZNotesPlugins

typealias CountFn = @convention(c) () -> Int32
typealias LogFn = @convention(c) () -> UnsafePointer<CChar>

/// Criteria 4, 5, 6, 21, 22, 23 of the stage plan: loading, version checks, enable/disable, errors, ABI contracts.
final class PluginHostTests: PluginTestCase {

    // MARK: Loading and versions (criterion 6)

    func testIncompatibleManifestAPINeverOpensTheLibrary() throws {
        let folder = try Fixture.build(apiVersion: 2, in: root)
        try install(folder)
        let before = PluginLoader.dlopenCount
        XCTAssertThrowsError(try runtime.enable("dev.znotes.fixture")) { e in
            XCTAssertEqual(e as? PluginError, .incompatibleAPI(plugin: 2, host: 1))
            XCTAssertTrue((e as! PluginError).message.text(in: .russian).contains("требует API v2"))
        }
        XCTAssertEqual(PluginLoader.dlopenCount, before, "dlopen must not be called")
        XCTAssertNotNil(runtime.loadErrors["dev.znotes.fixture"])
        XCTAssertEqual(store.record("dev.znotes.fixture")?.enabled, false)
    }

    func testSymbolVersionMismatchDraftRevisionAndMissingEntry() throws {
        let cases: [([String], PluginError)] = [
            (["FIX_ABI_VERSION=2"], .abiVersionMismatch(symbol: 2, manifest: 1)),
            (["FIX_DRAFT=999"], .draftRevisionMismatch(plugin: 999, host: UInt32(ZN_ABI_DRAFT_REVISION))),
            (["FIX_NO_ENTRY"], .missingSymbol("znotes_plugin_entry_v1")),
            (["FIX_TABLE_TINY"], .pluginTableTooSmall(UInt32(MemoryLayout<ZnPluginApiV1>.offset(of: \ZnPluginApiV1.on_event)!))),
        ]
        for (i, (defines, expected)) in cases.enumerated() {
            let id = "dev.znotes.v\(i)"
            try install(try Fixture.build(id: id, defines: defines, in: root))
            XCTAssertThrowsError(try runtime.enable(id), "\(defines)") { XCTAssertEqual($0 as? PluginError, expected) }
            XCTAssertNil(runtime.instances[id].flatMap { $0.alive ? $0 : nil })
        }
        XCTAssertTrue(PluginError.draftRevisionMismatch(plugin: 999, host: 1).message.text(in: .russian).contains("пересоберите"))
    }

    func testShorterAndLongerPluginTablesLoad() throws {
        let (short, _) = try enableFixture(id: "dev.znotes.short", defines: ["FIX_TABLE_short"])
        XCTAssertEqual(short.apiSize, PluginRuntime.minPluginTableSize)
        XCTAssertNil(short.api.create_widget_view, "fields past struct_size are absent")
        let (long, _) = try enableFixture(id: "dev.znotes.long", defines: ["FIX_TABLE_long"])
        XCTAssertGreaterThan(long.apiSize, MemoryLayout<ZnPluginApiV1>.size)
        XCTAssertNotNil(long.api.on_command)
        let d = doc("abc")
        d.selection = PluginSelection(kind: .linear, ranges: [NSRange(location: 0, length: 3)])
        XCTAssertEqual(runtime.runCommand(pluginID: "dev.znotes.long", commandID: "upper"), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "ABC")
    }

    // MARK: Command, enable/disable (criteria 3, 4)

    func testUppercaseCommandChangesEveryRangeInOneUndoStep() throws {
        try enableFixture()
        let d = doc("one two three")
        d.selection = PluginSelection(kind: .multi, ranges: [NSRange(location: 0, length: 3), NSRange(location: 8, length: 5)])
        XCTAssertEqual(runtime.runCommand(pluginID: "dev.znotes.fixture", commandID: "upper"), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "ONE two THREE")
        XCTAssertEqual(d.applyCount, 1)
        XCTAssertEqual(d.undoNames, ["Uppercase"])
        // Block selection: real pieces of each line.
        let b = doc("ab\ncd\nef")
        ui.docs = [b]
        b.selection = PluginSelection(kind: .block, ranges: [NSRange(location: 1, length: 1), NSRange(location: 4, length: 1)],
                                      block: (0, 1, 1, 2))
        runtime.runCommand(pluginID: "dev.znotes.fixture", commandID: "upper")
        XCTAssertEqual(b.text, "aB\ncD\nef")
    }

    func testDisableRemovesEverythingAndEnableBringsItBack() throws {
        let (inst, dir) = try enableFixture()
        let d = doc("text")
        XCTAssertEqual(runtime.commands.commands(of: inst.id).map(\.id).first, "upper")
        XCTAssertEqual(runtime.commands.commands(of: inst.id).first?.shortcut, Shortcut(parsing: "ctrl+cmd+u"))
        XCTAssertEqual(runtime.toolbarItems(for: d).map(\.id), ["upper-button"])
        // A queued main-thread callback.
        runtime.runCommand(pluginID: inst.id, commandID: "post")
        let oldHandle = inst.handle
        let docHandle = runtime.handle(for: d)
        runtime.disable(inst.id)
        XCTAssertTrue(runtime.commands.commands(of: inst.id).isEmpty)
        XCTAssertNil(runtime.commands.command(for: Shortcut(parsing: "ctrl+cmd+u")!))
        XCTAssertTrue(runtime.toolbarItems(for: d).isEmpty)
        XCTAssertEqual(store.record(inst.id)?.enabled, false)
        XCTAssertNil(store.record(inst.id)?.disabledReason, "turned off by the user")
        // Old handles are stale.
        var info = ZnDocInfo()
        info.struct_size = UInt32(MemoryLayout<ZnDocInfo>.size)
        XCTAssertEqual(host.doc_info!(oldHandle, docHandle, &info), ZnStatus(ZN_ERR_STALE))
        // The posted callback never runs; its drop_fn did.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(Fixture.symbol("fixture_posts_run", in: dir, as: CountFn.self)?(), 0)
        XCTAssertEqual(Fixture.symbol("fixture_posts_dropped", in: dir, as: CountFn.self)?(), 1)
        XCTAssertEqual(Fixture.symbol("fixture_deinits", in: dir, as: CountFn.self)?(), 1)
        // Back again (same image, new instance and handle).
        let again = try runtime.enable(inst.id)
        XCTAssertNotEqual(again.handle, oldHandle)
        XCTAssertEqual(runtime.commands.commands(of: inst.id).count, 28)
        XCTAssertEqual(runtime.toolbarItems(for: d).map(\.id), ["upper-button"])
        XCTAssertEqual(store.record(inst.id)?.enabled, true)
        // Enabled state survives a restart.
        makeRuntime()
        XCTAssertEqual(store.record("dev.znotes.fixture")?.enabled, true)
    }

    func testPostToMainRunsWhileEnabled() throws {
        let (inst, dir) = try enableFixture()
        runtime.runCommand(pluginID: inst.id, commandID: "post")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(Fixture.symbol("fixture_posts_run", in: dir, as: CountFn.self)?(), 1)
    }

    // MARK: Errors (criterion 5)

    func testPanicDisablesWithMessageAndNoDeinit() throws {
        let (inst, dir) = try enableFixture()
        let d = doc("keep me")
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "panic"), ZnStatus(ZN_ERR_PANIC))
        XCTAssertFalse(inst.alive)
        XCTAssertEqual(ui.disabled.first?.id, inst.id)
        XCTAssertEqual(ui.disabled.first?.reason, "boom from fixture")
        XCTAssertEqual(store.record(inst.id)?.enabled, false)
        XCTAssertEqual(store.record(inst.id)?.disabledReason, "boom from fixture")
        XCTAssertEqual(Fixture.symbol("fixture_deinits", in: dir, as: CountFn.self)?(), 0, "no deinit after a panic")
        XCTAssertEqual(d.text, "keep me")
        XCTAssertTrue(runtime.commands.commands(of: inst.id).isEmpty)
    }

    func testWhichReturnCodesDisable() throws {
        let (inst, dir) = try enableFixture()
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "fail"), ZnStatus(ZN_ERR_PLUGIN))
        XCTAssertTrue(inst.alive, "ZN_ERR_PLUGIN is a handled failure")
        _ = doc("")
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "upper"), ZnStatus(ZN_ERR_PLUGIN), "empty selection")
        XCTAssertTrue(inst.alive)
        runtime.runCommand(pluginID: inst.id, commandID: "weird")
        XCTAssertFalse(inst.alive, "an unknown code disables")
        XCTAssertEqual(Fixture.symbol("fixture_deinits", in: dir, as: CountFn.self)?(), 1, "deinit after an unexpected code")
        XCTAssertTrue(store.record(inst.id)?.disabledReason?.contains("12345") == true)
    }

    func testReportErrorDisablesAfterTheCallReturns() throws {
        let (inst, dir) = try enableFixture()
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "report"), ZnStatus(ZN_OK))
        XCTAssertFalse(inst.alive)
        XCTAssertEqual(ui.disabled.first?.reason, "reported by fixture")
        XCTAssertEqual(Fixture.symbol("fixture_deinits", in: dir, as: CountFn.self)?(), 1)
    }

    // MARK: ABI contracts (criterion 21)

    func testArraysAreWalkedWithElemSize() throws {
        let (inst, _) = try enableFixture()
        let d = doc("hello world")
        let h = runtime.handle(for: d)
        XCTAssertEqual(applyEdits(host, inst.handle, h, rev: d.pluginRevision, [(0, 5, "HELLO"), (6, 5, "WORLD")], stride: 64), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "HELLO WORLD")
        XCTAssertEqual(applyEdits(host, inst.handle, h, rev: d.pluginRevision, [(0, 1, "x")], stride: 8), ZnStatus(ZN_ERR_INVALID_ARG),
                       "elem_size below the v1 minimum")
    }

    func testApplyEditsRejectsBadInputAtomically() throws {
        let (inst, _) = try enableFixture()
        let d = doc("ab😀cd")   // 😀 is a surrogate pair at 2..<4
        let h = runtime.handle(for: d)
        let rev = d.pluginRevision
        let cases: [([(Int, Int, String)], UInt64, Int)] = [
            ([(0, 1, "x")], rev + 1, Int(ZN_ERR_STALE_REV)),
            ([(0, 2, "x"), (1, 1, "y")], rev, Int(ZN_ERR_OVERLAP)),
            ([(0, 1, "x"), (5, 9, "y")], rev, Int(ZN_ERR_OUT_OF_RANGE)),
            ([(0, 1, "x"), (3, 1, "y")], rev, Int(ZN_ERR_OUT_OF_RANGE)),   // splits the pair
            ([(0, 1, "x"), (7, 0, "z")], rev, Int(ZN_ERR_OUT_OF_RANGE)),
        ]
        for (edits, r, code) in cases {
            XCTAssertEqual(Int(applyEdits(host, inst.handle, h, rev: r, edits)), code, "\(edits)")
            XCTAssertEqual(d.text, "ab😀cd", "document unchanged")
            XCTAssertEqual(d.applyCount, 0)
        }
        // Invalid UTF-8 in the replacement.
        let bad: [UInt8] = [0xC3, 0x28]
        let rc = bad.withUnsafeBufferPointer { b -> ZnStatus in
            var e = ZnEdit(range: ZnRange(start: 0, len: 1), text: ZnStr(ptr: UnsafeRawPointer(b.baseAddress!).assumingMemoryBound(to: CChar.self), len: 2))
            return znstr("x") { name in host.apply_edits!(inst.handle, h, rev, ZnArray(ptr: &e, n: 1, elem_size: MemoryLayout<ZnEdit>.stride), name) }
        }
        XCTAssertEqual(rc, ZnStatus(ZN_ERR_INVALID_UTF8))
        XCTAssertEqual(d.text, "ab😀cd")
    }

    func testApplyEditsBoundaryCases() throws {
        let (inst, _) = try enableFixture()
        let d = doc("0123456789")
        let h = runtime.handle(for: d)
        // Adjacent replacements [2,5) and [5,8) do not overlap.
        XCTAssertEqual(applyEdits(host, inst.handle, h, rev: d.pluginRevision, [(5, 3, "B"), (2, 3, "A")]), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "01AB89")
        // An insertion at the start of a replacement goes before it; several insertions keep the array order.
        XCTAssertEqual(applyEdits(host, inst.handle, h, rev: d.pluginRevision, [(2, 0, "x"), (2, 0, "y"), (2, 2, "Z")]), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "01xyZ89")
        // An insertion strictly inside a replaced range overlaps it.
        XCTAssertEqual(applyEdits(host, inst.handle, h, rev: d.pluginRevision, [(1, 3, "q"), (2, 0, "i")]), ZnStatus(ZN_ERR_OVERLAP))
        // An insertion at the end of a replacement does not.
        XCTAssertEqual(applyEdits(host, inst.handle, h, rev: d.pluginRevision, [(0, 2, "AB"), (2, 0, "-")]), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "AB-xyZ89")
        // The array order does not matter: a replacement listed before insertions at its start is still applied after them.
        XCTAssertEqual(applyEdits(host, inst.handle, h, rev: d.pluginRevision, [(3, 2, "R"), (3, 0, "1"), (3, 0, "2")]), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "AB-12RZ89")
        XCTAssertEqual(d.applyCount, 4, "one undo step per call")
    }

    func testWrongThreadStaleDocAndDocStateLimit() throws {
        let (inst, _) = try enableFixture()
        let d = doc("abc")
        let h = runtime.handle(for: d)
        let host = self.host
        let handle = inst.handle
        var fromThread: ZnStatus = 0
        let t = Thread {
            var info = ZnDocInfo()
            info.struct_size = UInt32(MemoryLayout<ZnDocInfo>.size)
            fromThread = host.doc_info!(handle, h, &info)
        }
        let done = expectation(description: "thread")
        DispatchQueue.global().async { t.start(); while !t.isFinished { usleep(1000) }; done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(fromThread, ZnStatus(ZN_ERR_WRONG_THREAD))
        // doc_state: 4 KB is fine, more is TOO_LARGE.
        let ok = String(repeating: "a", count: 4096), big = String(repeating: "a", count: 4097)
        XCTAssertEqual(znstr(ok) { host.doc_state_set!(handle, h, $0) }, ZnStatus(ZN_OK))
        XCTAssertEqual(znstr(big) { host.doc_state_set!(handle, h, $0) }, ZnStatus(ZN_ERR_TOO_LARGE))
        XCTAssertEqual(runtime.tabStateForSession(d.pluginDocumentID)?[inst.id]?.docState.flatMap { Data(base64Encoded: $0) }?.count, 4096)
        // Closed tab: stale.
        runtime.documentClosed(d)
        XCTAssertEqual(znstr("x") { host.doc_state_set!(handle, h, $0) }, ZnStatus(ZN_ERR_STALE))
    }

    func testEventsAfterApplyEditsAreNotNested() throws {
        let (inst, dir) = try enableFixture()
        let d = doc("abc")
        Fixture.symbol("fixture_clear_log", in: dir, as: (@convention(c) () -> Void).self)?()
        runtime.runCommand(pluginID: inst.id, commandID: "nested", doc: d)
        let log = String(cString: Fixture.symbol("fixture_log", in: dir, as: LogFn.self)!())
        XCTAssertEqual(log.trimmingCharacters(in: .whitespaces), "before after ev\(ZN_EV_TEXT_CHANGED.rawValue)")
        XCTAssertEqual(d.text, "xabc")
    }

    func testUnknownToolbarKindsAreIgnoredAndShortItemsRejected() throws {
        let (inst, _) = try enableFixture()
        let d = doc("x")
        let h = runtime.handle(for: d)
        var items = [ZnToolbarItem(), ZnToolbarItem()]
        let rc: ZnStatus = znstr("b") { id in
            znstr("t") { title in
                znstr("upper") { cmd in
                    items[0].kind = 99
                    items[0].id = id
                    items[1].kind = ZN_TB_BUTTON.rawValue
                    items[1].id = id; items[1].title = title; items[1].command_id = cmd
                    return items.withUnsafeBufferPointer { b in
                        host.set_toolbar!(inst.handle, h, ZnArray(ptr: b.baseAddress, n: 2, elem_size: MemoryLayout<ZnToolbarItem>.stride))
                    }
                }
            }
        }
        XCTAssertEqual(rc, ZnStatus(ZN_OK))
        XCTAssertEqual(runtime.toolbarItems(for: d).map(\.kind), [.button])
        let short = items.withUnsafeBufferPointer { host.set_toolbar!(inst.handle, h, ZnArray(ptr: $0.baseAddress, n: 1, elem_size: 16)) }
        XCTAssertEqual(short, ZnStatus(ZN_ERR_INVALID_ARG))
    }

    func testCapabilities() throws {
        _ = try enableFixture()
        for known in ["panels", "host.settings", "decorations", "decorations.widget.table", "decorations.widget.below", "decorations.style.script",
                      "decorations.widget.text", "decorations.color.alerts", "decorations.layout", "decorations.layout.hang", "decorations.syntax", "host.commands"] {
            XCTAssertTrue(znstr(known) { host.has_capability!($0) }, known)
        }
        XCTAssertFalse(znstr("decorations.widget.image") { host.has_capability!($0) })
    }

    // MARK: Reinstall without restart (criterion 22)

    func testReinstallOfTheSameVersionRunsTheNewBuild() throws {
        let (inst, _) = try enableFixture(defines: ["FIX_MARKER=\"build-1\""])
        let d = doc("x")
        runtime.runCommand(pluginID: inst.id, commandID: "marker", doc: d)
        XCTAssertEqual(markerOf(d, inst.id), "build-1")
        let firstDir = store.record(inst.id)!.directory
        // Rebuilt, same version.
        let v2 = try Fixture.build(defines: ["FIX_MARKER=\"build-2\""], in: root)
        runtime.disable(inst.id)
        try install(v2)
        XCTAssertNotEqual(store.record(inst.id)!.directory, firstDir)
        let again = try runtime.enable(inst.id)
        runtime.runCommand(pluginID: again.id, commandID: "marker", doc: d)
        XCTAssertEqual(markerOf(d, inst.id), "build-2")
        // The old directory goes away at the next launch.
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.root.appendingPathComponent(firstDir).path))
        makeRuntime()
        store.removeUnusedDirectories()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.root.appendingPathComponent(firstDir).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.directory(of: store.record(inst.id)!).path))
    }

    private func markerOf(_ d: FakeDoc, _ id: String) -> String? {
        runtime.tabStates[d.pluginDocumentID]?[id]?.docState.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: Shortcuts (criterion 23)

    func testShortcutConflictsBetweenPluginsAndWithTheHost() throws {
        runtime.commands.reserved = [Shortcut(parsing: "cmd+shift+u")!]
        try install(try Fixture.build(id: "dev.znotes.b", in: root))
        try install(try Fixture.build(id: "dev.znotes.a", in: root))
        try install(try Fixture.build(id: "dev.znotes.c", defines: ["FIX_SHORTCUT=\"cmd+shift+u\""], in: root))
        runtime.loadEnabledPlugins()
        let s = Shortcut(parsing: "ctrl+cmd+u")!
        XCTAssertEqual(runtime.commands.command(for: s)?.pluginID, "dev.znotes.a", "first in id order wins")
        XCTAssertNil(runtime.commands.commands(of: "dev.znotes.b").first { $0.id == "upper" }?.shortcut)
        XCTAssertEqual(runtime.commands.conflicts(of: "dev.znotes.b").first?.owner, "dev.znotes.a")
        XCTAssertEqual(runtime.commands.conflicts(of: "dev.znotes.c").first?.owner, CommandRegistry.hostOwner)
        XCTAssertNil(runtime.commands.command(for: Shortcut(parsing: "cmd+shift+u")!))
        XCTAssertEqual(runtime.commands.commands(of: "dev.znotes.b").count, 28, "the command itself is registered")

        // Return codes of register_command (called from outside a plugin callback, on the main thread).
        let b = try XCTUnwrap(runtime.instances["dev.znotes.b"])
        func register(_ id: String, _ shortcut: String) -> ZnStatus {
            znstr(id) { i in znstr("T") { t in znstr(shortcut) { sc in
                var d = ZnCommandDesc(struct_size: UInt32(MemoryLayout<ZnCommandDesc>.size), flags: 0, id: i, title_ru: t, title_en: t, shortcut: sc)
                return host.register_command!(b.handle, &d)
            } } }
        }
        XCTAssertEqual(register("taken", "ctrl+cmd+u"), ZnStatus(ZN_OK), "a taken shortcut is dropped, not an error")
        XCTAssertNil(runtime.commands.commands(of: b.id).first { $0.id == "taken" }?.shortcut)
        XCTAssertEqual(register("upper", ""), ZnStatus(ZN_ERR_CONFLICT), "duplicate id")
        XCTAssertEqual(register("bad", "ctrl+cmd+nonsense"), ZnStatus(ZN_ERR_INVALID_ARG))
    }

    // MARK: Settings

    func testSettingsComeFromUserValueOrManifestDefault() throws {
        let (inst, _) = try enableFixture(settings: """
        [{"key": "skipCode", "type": "bool", "default": false}, {"key": "width", "type": "int", "default": 3}]
        """)
        var b = true
        XCTAssertEqual(znstr("skipCode") { host.setting_bool!(inst.handle, $0, &b) }, ZnStatus(ZN_OK))
        XCTAssertFalse(b)
        ui.settings[inst.id] = ["skipCode": .bool(true)]
        XCTAssertEqual(znstr("skipCode") { host.setting_bool!(inst.handle, $0, &b) }, ZnStatus(ZN_OK))
        XCTAssertTrue(b)
        var n: Int64 = 0
        XCTAssertEqual(znstr("width") { host.setting_int!(inst.handle, $0, &n) }, ZnStatus(ZN_OK))
        XCTAssertEqual(n, 3)
        XCTAssertEqual(znstr("nope") { host.setting_bool!(inst.handle, $0, &b) }, ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertEqual(znstr("width") { host.setting_bool!(inst.handle, $0, &b) }, ZnStatus(ZN_ERR_INVALID_ARG))
        // A number outside int64_t (hand-edited settings.json) is INVALID_ARG, not a crash.
        for big in [1e300, -1e300, 9.3e18] {
            ui.settings[inst.id] = ["width": .number(big)]
            n = 7
            XCTAssertEqual(znstr("width") { host.setting_int!(inst.handle, $0, &n) }, ZnStatus(ZN_ERR_INVALID_ARG), "\(big)")
            XCTAssertEqual(n, 7, "out is untouched")
        }
        ui.settings[inst.id] = ["width": .number(-9.2e18)]
        XCTAssertEqual(znstr("width") { host.setting_int!(inst.handle, $0, &n) }, ZnStatus(ZN_OK))
        XCTAssertEqual(n, Int64(-9.2e18))
    }

    /// The capability "host.settings": what znotes knows, under keys a manifest cannot declare.
    func testHostSettings() throws {
        let (inst, _) = try enableFixture()
        XCTAssertTrue(znstr("host.settings") { host.has_capability!($0) })
        var size = 0.0
        ui.fontSize = 17.5
        XCTAssertEqual(znstr("host.editor_font_size") { host.setting_double!(inst.handle, $0, &size) }, ZnStatus(ZN_OK))
        XCTAssertEqual(size, 17.5)
        ui.textMargin = 60
        XCTAssertEqual(znstr("host.text_margin") { host.setting_double!(inst.handle, $0, &size) }, ZnStatus(ZN_OK))
        XCTAssertEqual(size, 60)
        func string(_ key: String) -> String? {
            var b = ZnBuf()
            guard znstr(key, { host.setting_string!(inst.handle, $0, &b) }) == ZnStatus(ZN_OK) else { return nil }
            defer { host.buf_free!(b.ptr) }
            return String(decoding: UnsafeBufferPointer(start: b.ptr, count: b.len), as: UTF8.self)
        }
        XCTAssertEqual(string("host.text_column_unit"), "none")
        XCTAssertEqual(znstr("host.text_column") { host.setting_double!(inst.handle, $0, &size) }, ZnStatus(ZN_OK))
        XCTAssertEqual(size, 0)
        ui.textColumn = ("percent", 60)
        XCTAssertEqual(string("host.text_column_unit"), "percent")
        XCTAssertEqual(znstr("host.text_column") { host.setting_double!(inst.handle, $0, &size) }, ZnStatus(ZN_OK))
        XCTAssertEqual(size, 60)
        XCTAssertTrue(["ru", "en"].contains(string("host.language")))
        let dir = root.appendingPathComponent("support/plugin-data/\(inst.id)").path
        XCTAssertEqual(string("host.data_dir"), dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir), "znotes makes the folder")
        // Another type, an unknown key.
        var flag = false
        XCTAssertEqual(znstr("host.editor_font_size") { host.setting_bool!(inst.handle, $0, &flag) }, ZnStatus(ZN_ERR_INVALID_ARG))
        XCTAssertEqual(znstr("host.nope") { host.setting_double!(inst.handle, $0, &size) }, ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertNil(string("host.nope"))
    }

    // MARK: Activation

    func testExtensionActivationAndManualAttach() throws {
        let (inst, _) = try enableFixture(activation: "{\"extensions\": [\"md\"]}")
        let md = doc("# x", path: "/tmp/a.md"), txt = doc("x", path: "/tmp/a.txt")
        XCTAssertEqual(runtime.attachedPlugins(md).map(\.id), [inst.id])
        XCTAssertTrue(runtime.attachedPlugins(txt).isEmpty)
        XCTAssertTrue(runtime.toolbarItems(for: txt).isEmpty)
        runtime.setManuallyAttached(inst.id, txt, true)
        XCTAssertEqual(runtime.attachedPlugins(txt).map(\.id), [inst.id])
        XCTAssertEqual(runtime.tabStateForSession(txt.pluginDocumentID)?[inst.id]?.attached, true)
    }
}
