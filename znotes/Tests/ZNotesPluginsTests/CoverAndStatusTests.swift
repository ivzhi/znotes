import Foundation
import XCTest
import ZNotesCore
import ZNotesPluginABI
@testable import ZNotesPlugins

/// A panel in place of the text (`ZN_PANEL_COVER`), texts in the status bar (`set_status`), commands for any tab
/// (`ZN_CMD_ANY_TAB`), and long texts on their way to a plugin and back.
final class CoverAndStatusTests: PluginTestCase {
    private let id = "dev.znotes.fixture"
    private let ok = ZnStatus(ZN_OK), stale = ZnStatus(ZN_ERR_STALE)
    private let csv = "{\"extensions\": [\"csv\"]}"
    private var folders: [String: URL] = [:]

    @discardableResult
    private func enable(_ id: String = "dev.znotes.fixture", activation: String = "\"global\"") throws -> PluginInstance {
        let (inst, folder) = try enableFixture(id: id, defines: ["FIX_COVER"], activation: activation)
        folders[id] = folder
        return inst
    }

    /// What the fixture got since the last call: "ev<type>" and "command".
    private func log(_ id: String = "dev.znotes.fixture") -> [String] {
        let log = String(cString: Fixture.symbol("fixture_log", in: folders[id]!, as: LogFn.self)!())
        Fixture.symbol("fixture_clear_log", in: folders[id]!, as: (@convention(c) () -> Void).self)?()
        return log.split(separator: " ").map(String.init)
    }

    private func event(_ type: ZnEventType) -> String { "ev\(type.rawValue)" }

    private func run(_ command: String, _ d: FakeDoc, plugin: String = "dev.znotes.fixture") {
        XCTAssertEqual(runtime.runCommand(pluginID: plugin, commandID: command, doc: d), ok, command)
    }

    private func panel(_ inst: PluginInstance, _ d: FakeDoc, _ id: String, _ kind: ZnPanelKind) -> ZnPanel {
        var out: ZnPanel = 0
        XCTAssertEqual(znstr(id) { i in
            var desc = ZnPanelDesc(struct_size: UInt32(MemoryLayout<ZnPanelDesc>.size), kind: kind.rawValue, edge: 0, reserved: 0, size: 0, id: i, title: i)
            return host.panel_create!(inst.handle, runtime.handle(for: d), &desc, &out)
        }, ok)
        return out
    }

    private func setStatus(_ inst: PluginInstance, _ d: FakeDoc, _ text: String) -> ZnStatus {
        znstr(text) { host.set_status!(inst.handle, runtime.handle(for: d), $0) }
    }

    func testCapabilities() {
        for name in ["panels.cover", "status", "commands.any_tab"] { XCTAssertTrue(znstr(name) { host.has_capability!($0) }, name) }
    }

    // MARK: Cover

    func testACoverAndASidePanelAreTwoPlaces() throws {
        let a = try enable(), b = try enable("dev.znotes.other"), d = doc("a,b")
        let side = panel(b, d, "side", ZN_PANEL_SIDE)
        XCTAssertEqual(host.panel_set_visible!(b.handle, side, true), ok)
        run("cover", d)
        XCTAssertEqual(runtime.visiblePanel(for: d)?.id, "side")
        XCTAssertEqual(runtime.visiblePanel(for: d, cover: true)?.pluginID, a.id)
        // Another panel at the side leaves the cover alone.
        let split = panel(b, d, "split", ZN_PANEL_SPLIT)
        XCTAssertEqual(host.panel_set_visible!(b.handle, split, true), ok)
        XCTAssertEqual(runtime.visiblePanel(for: d)?.id, "split")
        XCTAssertEqual(runtime.visiblePanel(for: d, cover: true)?.pluginID, a.id)

        // The second cover hides the first, which hears of it.
        _ = log()
        run("cover", d, plugin: b.id)
        XCTAssertEqual(runtime.visiblePanel(for: d, cover: true)?.pluginID, b.id)
        XCTAssertEqual(log(), [event(ZN_EV_PANEL_VISIBILITY)])
        XCTAssertEqual(runtime.visiblePanel(for: d)?.id, "split")
        let records = try XCTUnwrap(runtime.tabStateForSession(d.pluginDocumentID))
        XCTAssertEqual(records[a.id]?.panels?.map { "\($0.kind) \($0.visible)" }, ["cover false"])
        XCTAssertEqual(records[b.id]?.panels?.filter(\.visible).map(\.kind).sorted(), ["cover", "split"])

        // A command of znotes needs the text.
        _ = log(b.id)
        runtime.uncoverText(of: d)
        XCTAssertNil(runtime.visiblePanel(for: d, cover: true))
        XCTAssertEqual(log(b.id), [event(ZN_EV_PANEL_VISIBILITY)])
        XCTAssertEqual(runtime.visiblePanel(for: d)?.id, "split")
        runtime.uncoverText(of: d)
        XCTAssertEqual(log(b.id), [], "nothing to hide")
    }

    func testACoverComesBackFromTheSessionAndGoesWithThePlugin() throws {
        try enable()
        let d = doc("a,b")
        run("cover", d)
        let saved = try JSONEncoder().encode(XCTUnwrap(runtime.tabStateForSession(d.pluginDocumentID)))
        runtime.disable(id)
        XCTAssertNil(runtime.visiblePanel(for: d, cover: true), "the text is visible again")
        XCTAssertEqual(d.text, "a,b")
        XCTAssertEqual(d.applyCount, 0)
        try runtime.enable(id)
        XCTAssertNotNil(runtime.visiblePanel(for: d, cover: true))

        makeRuntime()
        let restored = FakeDoc("a,b")
        runtime.restoreTabState(restored.pluginDocumentID, try JSONDecoder().decode([String: TabPluginState].self, from: saved))
        ui.docs.append(restored)
        try runtime.enable(id)
        XCTAssertEqual(runtime.visiblePanel(for: restored, cover: true)?.id, "cover")
        XCTAssertNil(runtime.visiblePanel(for: restored))
    }

    // MARK: Status

    func testStatusBelongsToItsTab() throws {
        let inst = try enable(), a = doc("a"), b = doc("b")
        XCTAssertNil(runtime.status(for: a))
        XCTAssertEqual(setStatus(inst, a, "2, name"), ok)
        XCTAssertEqual(runtime.status(for: a), "2, name")
        XCTAssertNil(runtime.status(for: b))
        XCTAssertEqual(ui.statusChanges, 1)
        XCTAssertEqual(setStatus(inst, a, "2, name"), ok)
        XCTAssertEqual(ui.statusChanges, 1, "the same text")
        XCTAssertEqual(setStatus(inst, a, "one\n two\u{202E}\tthree"), ok)
        XCTAssertEqual(runtime.status(for: a), "one two three", "one line")
        let other = try enable("dev.znotes.other")
        XCTAssertEqual(setStatus(other, a, "other"), ok)
        XCTAssertEqual(runtime.status(for: a), "one two three  · other", "in the order of the ids")
        XCTAssertEqual(setStatus(inst, a, ""), ok)
        XCTAssertEqual(runtime.status(for: a), "other")
    }

    func testStatusErrorsAndTheEndOfAStatus() throws {
        let inst = try enable(activation: csv), d = doc("a", path: "/tmp/a.csv"), txt = doc("b", path: "/tmp/b.txt")
        let long = String(repeating: "я", count: Int(ZN_STATUS_MAX) / 2)
        XCTAssertEqual(setStatus(inst, d, long), ok)
        XCTAssertEqual(runtime.status(for: d), long, "whole: the tooltip shows it")
        XCTAssertEqual(setStatus(inst, d, long + "!"), ZnStatus(ZN_ERR_TOO_LARGE))
        XCTAssertEqual(setStatus(inst, txt, "x"), stale, "not attached")
        XCTAssertEqual(host.set_status!(inst.handle, 12345, ZnStr()), stale)
        let bad: [CChar] = [CChar(bitPattern: 0xC3), 0x28]
        XCTAssertEqual(bad.withUnsafeBufferPointer { host.set_status!(inst.handle, runtime.handle(for: d), ZnStr(ptr: $0.baseAddress, len: 2)) },
                       ZnStatus(ZN_ERR_INVALID_UTF8))
        XCTAssertEqual(runtime.status(for: d), long, "an error changes nothing")

        // Detached by the new name of the file.
        var changes = ui.statusChanges
        d.pluginFilePath = "/tmp/a.txt"
        runtime.documentPathChanged(d)
        XCTAssertNil(runtime.status(for: d))
        XCTAssertEqual(ui.statusChanges, changes + 1)
        d.pluginFilePath = "/tmp/a.csv"
        runtime.documentPathChanged(d)
        XCTAssertNil(runtime.status(for: d), "not the old one")
        // Disabled.
        XCTAssertEqual(setStatus(inst, d, "x"), ok)
        changes = ui.statusChanges
        runtime.disable(id)
        XCTAssertNil(runtime.status(for: d))
        XCTAssertEqual(ui.statusChanges, changes + 1)
    }

    // MARK: Commands for any tab

    func testACommandForAnyTabAttachesThePluginUntilTheTabCloses() throws {
        let inst = try enable(activation: csv)
        let d = doc("a,b", path: "/tmp/a.txt"), other = doc("c", path: "/tmp/c.txt")
        XCTAssertEqual(runtime.commands.commands(of: id).filter(\.anyTab).map(\.id), ["cover", "status"])
        runtime.textChanged(d, range: NSRange(location: 0, length: 0), replacement: "")
        runtime.didSave(d)
        XCTAssertEqual(log(), [], "nothing before the command")

        let uiChanges = ui.uiChanges
        run("status", d)
        XCTAssertEqual(log(), [event(ZN_EV_DOC_ATTACHED), "command"], "attached first")
        run("status:checked", d)
        XCTAssertEqual(runtime.status(for: d), "checked")
        XCTAssertGreaterThan(ui.uiChanges, uiChanges, "the other commands of the plugin work here now")
        XCTAssertEqual([d.loads, other.loads], [0, 0], "no file was read")
        XCTAssertEqual(log(), ["command"], "attached once")
        runtime.documentPathChanged(d)
        runtime.didSave(d)
        XCTAssertEqual(log(), [event(ZN_EV_DID_SAVE)], "still attached under a new name")
        runtime.didSave(other)
        XCTAssertEqual(log(), [], "only this tab")
        XCTAssertNil(runtime.tabStateForSession(d.pluginDocumentID)?[id]?.attached, "not by hand")
        XCTAssertEqual(runtime.tabStateForSession(d.pluginDocumentID)?[id]?.attachedByCommand, true)

        // Closed and opened again: as before the command.
        ui.docs.removeAll { $0 === d }
        runtime.documentClosed(d)
        runtime.tabGivenUp(d)
        XCTAssertEqual(log(), [event(ZN_EV_PANEL_DESTROYED), event(ZN_EV_DOC_DETACHED)])
        ui.docs.append(d)
        runtime.documentOpened(d)
        XCTAssertFalse(runtime.isTold(inst, d))
        XCTAssertEqual(log(), [])
        XCTAssertNil(runtime.tabStateForSession(d.pluginDocumentID))
    }

    /// The attachment and the panel are kept together or not at all: a command never brings a panel nobody asked for.
    func testTheAttachmentAndThePanelsAreKeptTogether() throws {
        var inst = try enable(activation: csv)
        let d = doc("a,b", path: "/tmp/a.txt")
        func covered(_ d: FakeDoc) -> Bool { runtime.visiblePanel(for: d, cover: true) != nil }
        run("cover", d)
        let saved = try JSONEncoder().encode(XCTUnwrap(runtime.tabStateForSession(d.pluginDocumentID)))

        // The next launch: the tabs are restored, then the plugins are loaded.
        runtime.disable(id)
        let restored = FakeDoc("a,b")
        restored.pluginFilePath = "/tmp/a.txt"
        runtime.restoreTabState(restored.pluginDocumentID, try JSONDecoder().decode([String: TabPluginState].self, from: saved))
        ui.docs.append(restored)
        inst = try runtime.enable(id)
        XCTAssertTrue(runtime.isTold(inst, restored))
        XCTAssertTrue(covered(restored))
        XCTAssertTrue(covered(d), "enabled again")
        run("cover-hide", restored)
        run("status", restored)
        XCTAssertFalse(covered(restored))

        // The window was closed: the tabs come back as they were.
        runtime.documentClosed(d)
        runtime.documentOpened(d)
        XCTAssertTrue(covered(d))
        // The tab was.
        runtime.documentClosed(d)
        runtime.tabGivenUp(d)
        runtime.documentOpened(d)
        XCTAssertFalse(runtime.isTold(inst, d))
        run("status", d)
        XCTAssertFalse(covered(d), "another command")

        // Detached in the menu.
        run("cover", d)
        runtime.setManuallyAttached(id, d, false)
        XCTAssertFalse(covered(d))
        run("status", d)
        XCTAssertFalse(covered(d))
        runtime.setManuallyAttached(id, d, false)

        // Detached by another name of the file, which keeps the panel for the old one.
        d.pluginFilePath = "/tmp/a.csv"
        runtime.documentPathChanged(d)
        run("cover", d)
        d.pluginFilePath = "/tmp/a.txt"
        runtime.documentPathChanged(d)
        XCTAssertFalse(runtime.isTold(inst, d))
        run("status", d)
        XCTAssertFalse(covered(d))
    }

    /// The plugin is attached by the name of the file, too: closing the tab leaves its panel alone.
    func testAPanelOfAnOwnFileSurvivesTheTab() throws {
        _ = try enable(activation: csv)
        let d = doc("a,b", path: "/tmp/a.txt")
        run("cover", d)
        d.pluginFilePath = "/tmp/a.csv"
        runtime.documentPathChanged(d)
        runtime.documentClosed(d)
        runtime.tabGivenUp(d)
        runtime.documentOpened(d)
        XCTAssertNotNil(runtime.visiblePanel(for: d, cover: true))
    }

    func testAnOrdinaryCommandDoesNotAttach() throws {
        let inst = try enable(activation: csv), d = doc("a", path: "/tmp/a.txt")
        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "cover-hide", doc: d), stale)
        XCTAssertFalse(runtime.isTold(inst, d))
        XCTAssertEqual(log(), ["command"])
    }

    func testTheUserDetachesWhatACommandAttached() throws {
        let inst = try enable(activation: csv), d = doc("a", path: "/tmp/a.txt")
        run("status", d)
        run("status:x", d)
        XCTAssertTrue(runtime.isAttachedByCommand(id, d))
        runtime.setManuallyAttached(id, d, false)
        XCTAssertFalse(runtime.isTold(inst, d))
        XCTAssertNil(runtime.status(for: d))
        XCTAssertFalse(runtime.isAttachedByCommand(id, d))
    }

    // MARK: Long texts

    /// The bytes the plugin gives are the text or nothing: a BOM, NUL and unusual characters stay, and no byte is replaced.
    func testStringsOfThePlugin() {
        func decode(_ bytes: [UInt8]) -> String? {
            bytes.withUnsafeBufferPointer { b in
                string(ZnStr(ptr: UnsafeRawPointer(b.baseAddress)?.assumingMemoryBound(to: CChar.self), len: b.count))
            }
        }
        for text in ["", "abc", "\u{FEFF}a,b", "\u{FEFF}", "a\0b", "\r\n\r", "е\u{308}😀\u{FFFD}\u{10FFFF}", String(repeating: "строка,😀\r\n", count: 1000)] {
            XCTAssertEqual(decode(Array(text.utf8)).map { Array($0.utf16) }, Array(text.utf16))
        }
        let invalid: [[UInt8]] = [[0xFF], [0xC3, 0x28], [0x80], [0xE2, 0x82], [0xF0, 0x9F, 0x98], [0xED, 0xA0, 0x80], [0xC0, 0x80],
                                  [0xF4, 0x90, 0x80, 0x80], [0xEF, 0xBB]]
        for bytes in invalid {
            for text in [bytes, Array("a".utf8) + bytes, bytes + Array("b".utf8), Array(repeating: 0x61, count: 100_000) + bytes] {
                XCTAssertNil(decode(text), "\(bytes)")
            }
        }
        XCTAssertNil(string(ZnStr(ptr: nil, len: 1)))
    }

    /// The same bytes from a Swift string and from an NSString, which the text of the editor is.
    func testStringsForThePlugin() {
        func bytes(_ s: String) -> [UInt8] { withZnStr(s) { Array(UnsafeRawBufferPointer(start: $0.ptr, count: $0.len)) } }
        for text in ["", "abc", "\u{FEFF}a,b", "a\0b", "строка\r\n😀", String(repeating: "я,😀\n", count: 1000)] {
            XCTAssertEqual(bytes(text), Array(text.utf8))
            XCTAssertEqual(bytes(NSMutableString(string: text) as String), Array(text.utf8))
            XCTAssertEqual(bytes(NSMutableString(string: text).substring(from: 0)), Array(text.utf8))
        }
        let half = NSString(characters: [0x61, 0xD83D, 0x62], length: 3)
        XCTAssertEqual(bytes(half as String), Array("a\u{FFFD}b".utf8), "half of a pair, as before")
    }

    func testABOMSurvivesAnEditAndBadBytesDoNotGetIn() throws {
        let inst = try enable(), d = doc("a,b")
        let h = runtime.handle(for: d)
        XCTAssertEqual(applyEdits(host, inst.handle, h, rev: d.pluginRevision, [(0, 3, "\u{FEFF}x;y")]), ok)
        XCTAssertEqual(Array(d.text.utf16), Array("\u{FEFF}x;y".utf16))
        let bad: [CChar] = [0x61, CChar(bitPattern: 0xE2), CChar(bitPattern: 0x82)]
        let rc = bad.withUnsafeBufferPointer { b in
            var e = ZnEdit(range: ZnRange(start: 0, len: 1), text: ZnStr(ptr: b.baseAddress, len: 3))
            return znstr("x") { host.apply_edits!(inst.handle, h, d.pluginRevision, ZnArray(ptr: &e, n: 1, elem_size: MemoryLayout<ZnEdit>.stride), $0) }
        }
        XCTAssertEqual(rc, ZnStatus(ZN_ERR_INVALID_UTF8))
        XCTAssertEqual(d.applyCount, 1)
        // And back: `doc_text` gives the BOM, too.
        d.storage.setString("\u{FEFF}a,b,c")
        run("swap", d)
        XCTAssertEqual(Array(d.text.utf16), Array("\u{FEFF}a;b;c".utf16))
    }
}
