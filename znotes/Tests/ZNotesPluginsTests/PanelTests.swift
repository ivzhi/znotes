import Foundation
import XCTest
import ZNotesCore
import ZNotesPluginABI
@testable import ZNotesPlugins

/// Plugin panels: attachments (DOC_ATTACHED / DOC_DETACHED exactly once), panels, SCROLL, explicit loading of files.
final class PanelTests: PluginTestCase {
    private let id = "dev.znotes.fixture"
    private let ok = ZnStatus(ZN_OK), stale = ZnStatus(ZN_ERR_STALE), invalid = ZnStatus(ZN_ERR_INVALID_ARG)
    private var dir: URL!

    @discardableResult
    private func enable(defines: [String] = [], activation: String = "\"global\"") throws -> PluginInstance {
        let (inst, d) = try enableFixture(defines: defines, activation: activation)
        dir = d
        return inst
    }

    /// Event types the fixture got since the last call.
    private func events() -> [Int] {
        let log = String(cString: Fixture.symbol("fixture_log", in: dir, as: LogFn.self)!())
        Fixture.symbol("fixture_clear_log", in: dir, as: (@convention(c) () -> Void).self)?()
        return log.split(separator: " ").compactMap { $0.hasPrefix("ev") ? Int($0.dropFirst(2)) : nil }
    }

    private func attachEvents() -> [Int] { events().filter { $0 == attached || $0 == detached } }

    private let attached = Int(ZN_EV_DOC_ATTACHED.rawValue), detached = Int(ZN_EV_DOC_DETACHED.rawValue)
    private let scrollEvent = Int(ZN_EV_SCROLL.rawValue), resized = Int(ZN_EV_PANEL_RESIZED.rawValue)
    private let visibility = Int(ZN_EV_PANEL_VISIBILITY.rawValue), destroyed = Int(ZN_EV_PANEL_DESTROYED.rawValue)

    private func spin(_ seconds: TimeInterval = 0.03) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// Waits until everything queued on the main queue so far has run. `spin` may return before that: on a busy
    /// machine its time can be over before the run loop gets to the queue.
    private func drainMainQueue() {
        let drained = expectation(description: "main queue")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 30)
    }

    private func create(_ inst: PluginInstance, _ d: FakeDoc, id: String = "p", kind: UInt32 = 0, edge: UInt32 = 0, size: Double = 0,
                        structSize: Int = MemoryLayout<ZnPanelDesc>.size) -> (ZnStatus, ZnPanel) {
        var out: ZnPanel = 0
        let rc = znstr(id) { i in znstr("Title") { t in
            var desc = ZnPanelDesc(struct_size: UInt32(structSize), kind: kind, edge: edge, reserved: 0, size: size, id: i, title: t)
            return host.panel_create!(inst.handle, runtime.handle(for: d), &desc, &out)
        } }
        return (rc, out)
    }

    private func record(_ d: FakeDoc, _ panel: String = "p") -> TabPanelState? {
        runtime.tabStateForSession(d.pluginDocumentID)?[id]?.panels?.first { $0.id == panel }
    }

    // MARK: Attachments (criterion 4)

    func testAttachAndDetachComeOnceForOpenReplaceReopenAndPathChange() throws {
        try enable(activation: "{\"extensions\": [\"md\"]}")
        _ = events()
        // Opened after the plugin was enabled.
        let md = doc("# x", path: "/tmp/a.md")
        XCTAssertEqual(attachEvents(), [attached])
        runtime.documentOpened(md)
        runtime.documentPathChanged(md)
        XCTAssertEqual(attachEvents(), [], "told once")
        // Untitled, then "Save As" .md, .markdown (not in the list) and back.
        let note = doc("x")
        XCTAssertEqual(attachEvents(), [])
        note.pluginFilePath = "/tmp/b.md"
        runtime.documentPathChanged(note)
        XCTAssertEqual(attachEvents(), [attached])
        note.pluginFilePath = "/tmp/c.MD"
        runtime.documentPathChanged(note)
        XCTAssertEqual(attachEvents(), [], "still a Markdown file")
        note.pluginFilePath = "/tmp/b.txt"
        runtime.documentPathChanged(note)
        XCTAssertEqual(attachEvents(), [detached])
        // By hand and by extension: one attachment.
        runtime.setManuallyAttached(id, md, true)
        XCTAssertEqual(attachEvents(), [])
        runtime.setManuallyAttached(id, note, true)
        runtime.setManuallyAttached(id, note, true)
        XCTAssertEqual(attachEvents(), [attached])
        // Closed: detached, the handle is stale; reopened: attached again with a new handle.
        let h = runtime.handle(for: md)
        ui.docs.removeAll { $0 === md }
        runtime.documentClosed(md)
        XCTAssertEqual(attachEvents(), [detached])
        runtime.documentPathChanged(md)
        runtime.documentClosed(md)
        XCTAssertEqual(attachEvents(), [], "a closed tab gets nothing")
        ui.docs.append(md)
        runtime.documentOpened(md)
        XCTAssertEqual(attachEvents(), [attached])
        XCTAssertNotEqual(runtime.handle(for: md), h)
    }

    func testEnablingAttachesOpenTabsOnceAndDetachedTabsGetNoEvents() throws {
        let a = doc("a", path: "/tmp/a.md"), b = doc("b", path: "/tmp/b.txt")
        try enable(activation: "{\"extensions\": [\"md\"]}")
        XCTAssertEqual(attachEvents(), [attached])
        runtime.textChanged(b, range: NSRange(location: 0, length: 0), replacement: "x")
        runtime.didSave(b)
        runtime.scrolled(b)
        spin()
        XCTAssertEqual(events(), [])
        runtime.textChanged(a, range: NSRange(location: 0, length: 0), replacement: "x")
        XCTAssertEqual(events(), [Int(ZN_EV_TEXT_CHANGED.rawValue)])
    }

    // MARK: Loading (step 2)

    func testHostFunctionsLoadTheFileExplicitly() throws {
        let inst = try enable()
        let d = doc("text")
        let h = runtime.handle(for: d)
        XCTAssertEqual(d.loads, 0, "attaching does not read the file")
        var buf = ZnBuf()
        XCTAssertEqual(host.doc_state_get!(inst.handle, h, &buf), ok)
        free(buf.ptr)
        _ = create(inst, d)
        XCTAssertEqual(d.loads, 0, "tab state and panels do not need the text")
        XCTAssertEqual(host.doc_text!(inst.handle, h, ZnRange(start: 0, len: 4), &buf), ok)
        free(buf.ptr)
        XCTAssertEqual(d.loads, 1)
    }

    // MARK: Panels (criteria 1, 3, 7)

    func testCapabilityAndArgumentErrors() throws {
        let inst = try enable()
        let d = doc("x")
        let h = runtime.handle(for: d), host = self.host, plugin = inst.handle
        XCTAssertTrue(znstr("panels") { host.has_capability!($0) })
        XCTAssertFalse(znstr("no.such.thing") { host.has_capability!($0) })
        XCTAssertEqual(create(inst, d, kind: 7).0, invalid)
        XCTAssertEqual(create(inst, d, edge: 7).0, invalid)
        XCTAssertEqual(create(inst, d, id: "").0, invalid)
        XCTAssertEqual(create(inst, d, size: -1).0, invalid)
        XCTAssertEqual(create(inst, d, size: .nan).0, invalid)
        XCTAssertEqual(create(inst, d, structSize: 24).0, invalid)
        XCTAssertEqual(create(inst, d, id: String(repeating: "a", count: 129)).0, ZnStatus(ZN_ERR_TOO_LARGE))
        var p: ZnPanel = 0
        XCTAssertEqual(host.panel_create!(plugin, h, nil, &p), invalid)
        XCTAssertEqual(znstr("p") { i in
            var desc = ZnPanelDesc(struct_size: UInt32(MemoryLayout<ZnPanelDesc>.size), kind: 0, edge: 0, reserved: 0, size: 0, id: i, title: i)
            return host.panel_create!(plugin, h, &desc, nil)
        }, invalid)
        let bad: [CChar] = [CChar(bitPattern: 0xC3), 0x28]
        XCTAssertEqual(bad.withUnsafeBufferPointer { b in
            var desc = ZnPanelDesc(struct_size: UInt32(MemoryLayout<ZnPanelDesc>.size), kind: 0, edge: 0, reserved: 0, size: 0,
                                   id: ZnStr(ptr: b.baseAddress, len: 2), title: ZnStr())
            return host.panel_create!(plugin, h, &desc, &p)
        }, ZnStatus(ZN_ERR_INVALID_UTF8))
        XCTAssertTrue(runtime.panels.isEmpty, "nothing was created")

        let (rc, panel) = create(inst, d)
        XCTAssertEqual(rc, ok)
        XCTAssertEqual(create(inst, d).0, ZnStatus(ZN_ERR_CONFLICT), "the id is taken in this tab")
        XCTAssertEqual(host.panel_set_visible!(plugin, 12345, true), stale)
        XCTAssertNil(host.panel_native_view!(plugin, 12345))
        XCTAssertEqual(host.panel_destroy!(plugin, 12345), stale)
        // Off the main thread.
        var codes: [ZnStatus] = []
        var view: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(bitPattern: 1)
        let done = expectation(description: "thread")
        Thread.detachNewThread {
            var desc = ZnPanelDesc(), q: ZnPanel = 0
            codes = [host.panel_create!(plugin, h, &desc, &q), host.panel_set_visible!(plugin, panel, true), host.panel_destroy!(plugin, panel)]
            view = host.panel_native_view!(plugin, panel)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(codes, [ZnStatus](repeating: ZnStatus(ZN_ERR_WRONG_THREAD), count: 3))
        XCTAssertNil(view)
    }

    func testAnotherPluginCannotUseThePanelAndNotAttachedTabHasNone() throws {
        let a = try enable()
        let (b, _) = try enableFixture(id: "dev.znotes.manual", activation: "\"manual\"")
        let d = doc("x")
        let (_, panel) = create(a, d)
        XCTAssertEqual(host.panel_set_visible!(b.handle, panel, true), stale)
        XCTAssertNil(host.panel_native_view!(b.handle, panel))
        XCTAssertEqual(create(b, d).0, stale, "not attached: no DOC_DETACHED would ever remove the panel")
    }

    func testOnePanelIsVisiblePerTab() throws {
        let inst = try enable()
        let d1 = doc("1"), d2 = doc("2")
        let (_, side) = create(inst, d1, id: "side"), (_, split) = create(inst, d1, id: "split", kind: 1, edge: 1)
        let (_, other) = create(inst, d2, id: "side")
        XCTAssertNil(runtime.visiblePanel(for: d1), "created hidden")
        XCTAssertNil(record(d1, "side"), "nothing to remember yet")
        _ = events()
        XCTAssertEqual(host.panel_set_visible!(inst.handle, side, true), ok)
        XCTAssertEqual(host.panel_set_visible!(inst.handle, side, true), ok)
        XCTAssertEqual(events(), [visibility], "no event without a change")
        XCTAssertEqual(host.panel_set_visible!(inst.handle, split, true), ok)
        XCTAssertEqual(events(), [visibility, visibility], "the first one was hidden")
        XCTAssertEqual(runtime.visiblePanel(for: d1)?.id, "split")
        XCTAssertEqual(record(d1, "side")?.visible, false)
        XCTAssertEqual(record(d1, "split"), TabPanelState(id: "split", kind: "split", edge: "left", visible: true, size: 0))
        XCTAssertNil(runtime.visiblePanel(for: d2), "tabs do not share panels")
        XCTAssertEqual(host.panel_set_visible!(inst.handle, other, true), ok)
        XCTAssertEqual(runtime.visiblePanel(for: d1)?.id, "split")
    }

    func testDisableUninstallPanicAndDetachRemovePanels() throws {
        let inst = try enable(defines: ["FIX_PANELS"])
        let d = doc("x")
        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "panel-split-left", doc: d), ok)
        let panel = try XCTUnwrap(runtime.visiblePanel(for: d))
        let native = try XCTUnwrap(host.panel_native_view!(inst.handle, panel.handle))
        let view = try XCTUnwrap(panel.view as? FakeUI.Container)
        XCTAssertEqual(native, Unmanaged.passUnretained(view).toOpaque(), "+0, the host owns it")
        XCTAssertEqual(native, host.panel_native_view!(inst.handle, panel.handle), "the same container")
        let changes = ui.panelChanges
        _ = events()
        // The fixture destroys its panels in deinit: that is cleaning up, the session still knows the panel.
        runtime.disable(id)
        XCTAssertEqual(events(), [], "no events after deinit")
        XCTAssertNil(runtime.visiblePanel(for: d))
        XCTAssertGreaterThan(ui.panelChanges, changes)
        XCTAssertTrue(view.cleared, "the host removes what the plugin left")
        XCTAssertTrue(runtime.panels.isEmpty)
        XCTAssertEqual(host.panel_set_visible!(inst.handle, panel.handle, true), stale)
        XCTAssertNil(host.panel_native_view!(inst.handle, panel.handle))
        // Enabled again: the fixture creates it at the right edge, the session puts it back to the left.
        let again = try runtime.enable(id)
        XCTAssertEqual(runtime.visiblePanel(for: d)?.edge, .left)
        XCTAssertEqual(host.panel_set_visible!(again.handle, panel.handle, true), stale, "the old handle stays stale")

        runtime.runCommand(pluginID: id, commandID: "panic", doc: d)
        XCTAssertNil(runtime.visiblePanel(for: d))
        XCTAssertTrue(runtime.panels.isEmpty)
        try runtime.enable(id)
        XCTAssertNotNil(runtime.visiblePanel(for: d))
        runtime.uninstall(id)
        XCTAssertTrue(runtime.panels.isEmpty)
        XCTAssertNil(runtime.tabStateForSession(d.pluginDocumentID), "an uninstalled plugin leaves the session")
    }

    func testClosingAndDetachingDestroyPanelsBeforeDetach() throws {
        let inst = try enable(activation: "{\"extensions\": [\"md\"]}")
        let d = doc("x", path: "/tmp/a.md")
        let (_, p) = create(inst, d, size: 300)
        XCTAssertEqual(host.panel_set_visible!(inst.handle, p, true), ok)
        _ = events()
        d.pluginFilePath = "/tmp/a.txt"
        runtime.documentPathChanged(d)
        XCTAssertEqual(events(), [destroyed, detached])
        XCTAssertEqual(host.panel_set_visible!(inst.handle, p, false), stale)
        XCTAssertEqual(create(inst, d).0, stale)
        d.pluginFilePath = "/tmp/a.md"
        runtime.documentPathChanged(d)
        _ = events()
        XCTAssertEqual(create(inst, d).0, ok)
        XCTAssertEqual(events(), [visibility], "restored as visible, the plugin is told")
        XCTAssertEqual(runtime.visiblePanel(for: d)?.size, 300)
        ui.docs = []
        runtime.documentClosed(d)
        XCTAssertEqual(events(), [destroyed, detached])
        // The closed tab comes back with its panel.
        ui.docs = [d]
        runtime.documentOpened(d)
        XCTAssertEqual(create(inst, d).0, ok)
        XCTAssertNotNil(runtime.visiblePanel(for: d))
    }

    /// The events wait until the plugin's call returns; the closed document must not get a new handle for them.
    func testEventsOfATabClosedDuringACallKeepItsHandle() throws {
        let inst = try enable()
        let d = doc("x")
        XCTAssertEqual(create(inst, d).0, ok)
        let h = runtime.handle(for: d)
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-events-\(UUID().uuidString)")
        defer { unsetenv("FIXTURE_EVENT_LOG"); try? FileManager.default.removeItem(at: log) }
        setenv("FIXTURE_EVENT_LOG", log.path, 1)
        ui.docs = []
        _ = runtime.callPlugin(inst) { self.runtime.documentClosed(d); return ZnStatus(ZN_OK) }
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, ["\(destroyed) doc=\(h) value=0", "\(detached) doc=\(h) value=0"])
    }

    // MARK: Session (criterion 2)

    func testRecordRestoresVisibilityEdgeAndSize() throws {
        let inst = try enable()
        let d = doc("x")
        let (_, p) = create(inst, d, edge: 1)
        _ = host.panel_set_visible!(inst.handle, p, true)
        runtime.setPanelSize(try XCTUnwrap(runtime.visiblePanel(for: d)), 333)
        let saved = try JSONEncoder().encode(try XCTUnwrap(runtime.tabStateForSession(d.pluginDocumentID)))

        // Next launch: another document object with the restored state.
        let next = doc("x")
        runtime.restoreTabState(next.pluginDocumentID, try JSONDecoder().decode([String: TabPluginState].self, from: saved))
        XCTAssertEqual(create(inst, next, edge: 0, size: 100).0, ok)
        let panel = try XCTUnwrap(runtime.visiblePanel(for: next))
        XCTAssertEqual(panel.edge, .left)
        XCTAssertEqual(panel.size, 333)

        // An explicit destroy forgets it; doc_state and attachment do not lose the record on the way.
        XCTAssertEqual(znstr("state") { host.doc_state_set!(inst.handle, runtime.handle(for: next), $0) }, ok)
        XCTAssertEqual(znstr("") { host.doc_state_set!(inst.handle, runtime.handle(for: next), $0) }, ok)
        XCTAssertNotNil(record(next), "clearing doc_state keeps the panels")
        runtime.setManuallyAttached(id, next, true)
        runtime.setManuallyAttached(id, next, false)
        XCTAssertNotNil(record(next), "so does turning manual attachment off")
        XCTAssertEqual(host.panel_destroy!(inst.handle, panel.handle), ok)
        XCTAssertNil(runtime.tabStateForSession(next.pluginDocumentID))
        XCTAssertEqual(create(inst, next, edge: 0, size: 100).0, ok)
        XCTAssertNil(runtime.visiblePanel(for: next))
    }

    func testRecordOfAnotherKindIsIgnoredAndADisabledPluginLosesThePlace() throws {
        let a = try enable()
        let (b, _) = try enableFixture(id: "dev.znotes.second")
        let d = doc("x")
        let (_, p) = create(a, d, id: "p")
        _ = host.panel_set_visible!(a.handle, p, true)
        runtime.disable(a.id)
        XCTAssertEqual(record(d)?.visible, true)
        let (_, q) = create(b, d, id: "q")
        _ = host.panel_set_visible!(b.handle, q, true)
        let again = try runtime.enable(a.id)
        XCTAssertEqual(create(again, d, id: "p").0, ok)
        XCTAssertEqual(runtime.visiblePanel(for: d)?.pluginID, b.id, "enabling a plugin does not take the place back")
        // The id now names a split.
        _ = host.panel_set_visible!(b.handle, q, false)
        let first = try XCTUnwrap(runtime.panels.values.first { $0.pluginID == a.id })
        _ = host.panel_set_visible!(again.handle, first.handle, true)
        runtime.setPanelSize(first, 90)
        runtime.disable(a.id)
        let third = try runtime.enable(a.id)
        XCTAssertEqual(create(third, d, id: "p", kind: 1).0, ok)
        XCTAssertNil(runtime.visiblePanel(for: d))
        XCTAssertEqual(runtime.panels.values.first { $0.pluginID == a.id }?.size, 0)
    }

    func testResizedIsCoalescedAndCollapseByTheUserHides() throws {
        let inst = try enable()
        let d = doc("x")
        let (_, p) = create(inst, d)
        _ = host.panel_set_visible!(inst.handle, p, true)
        let panel = try XCTUnwrap(runtime.visiblePanel(for: d))
        _ = events()
        for w in [200.0, 210, 220] { runtime.panelLaidOut(panel, width: w) }
        drainMainQueue() // PANEL_RESIZED is sent from the main queue
        XCTAssertEqual(events(), [resized])
        XCTAssertEqual(panel.reportedWidth, 220)
        runtime.panelLaidOut(panel, width: 220)
        drainMainQueue()
        XCTAssertEqual(events(), [])
        runtime.panelCollapsedByUser(panel)
        XCTAssertEqual(events(), [visibility])
        XCTAssertEqual(record(d)?.visible, false)
    }

    // MARK: Scroll (criterion 6)

    func testScrollComesAtMostOncePerFrameAndNeverLosesTheLastPosition() throws {
        try enable()
        let d = doc("x")
        spin()
        _ = events()
        let start = Date()
        var moves = 0
        while Date().timeIntervalSince(start) < 0.3 {
            for _ in 0..<5 { runtime.scrolled(d); moves += 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        let frames = Int((Date().timeIntervalSince(start) * 60).rounded(.up)) + 1
        let during = events().filter { $0 == scrollEvent }.count
        XCTAssertGreaterThan(moves, during)
        XCTAssertLessThanOrEqual(during, frames)
        XCTAssertGreaterThan(during, 1)
        spin(0.05) // whatever was pending after the last movement
        _ = events()
        runtime.scrolled(d)
        spin(0.05)
        XCTAssertEqual(events(), [scrollEvent], "the last movement is always reported")
        spin(0.05)
        XCTAssertEqual(events(), [])
    }

    /// The same limit for edits that change the visible range (all of the fake document's text).
    func testScrollAfterEditsComesAtMostOncePerFrame() throws {
        try enable()
        let d = doc("x")
        d.runtime = runtime
        runtime.textLaidOut(d)
        spin()
        _ = events()
        let start = Date()
        var edits = 0
        while Date().timeIntervalSince(start) < 0.3 {
            d.pluginApply([(NSRange(location: 0, length: 0), "y")], undoName: "")
            runtime.textLaidOut(d)
            edits += 1
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        spin(0.05)
        let frames = Int((Date().timeIntervalSince(start) * 60).rounded(.up)) + 1
        let scrolls = events().filter { $0 == scrollEvent }.count
        XCTAssertGreaterThan(edits, scrolls)
        XCTAssertLessThanOrEqual(scrolls, frames)
        XCTAssertGreaterThan(scrolls, 1)
        // The first edit of a tab whose visible range nobody has checked yet is reported too.
        let e = doc("x")
        e.runtime = runtime
        spin()
        _ = events()
        e.pluginApply([(NSRange(location: 0, length: 0), "y")], undoName: "")
        runtime.textLaidOut(e)
        spin(0.05)
        XCTAssertEqual(events(), [Int(ZN_EV_TEXT_CHANGED.rawValue), scrollEvent])
    }
}
