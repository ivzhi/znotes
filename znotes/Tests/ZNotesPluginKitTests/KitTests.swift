import XCTest
@testable import ZNotesPluginKit

/// The fields the kit fills and reads.
final class KitTests: XCTestCase {
    private struct Run: Equatable {
        var plugin: ZnPlugin, doc: ZnDoc, revision: UInt64, command: String, target: ZNotesRange?
    }

    // C functions cannot capture: what they were called with is kept here.
    nonisolated(unsafe) private static var runs: [Run] = []
    nonisolated(unsafe) private static var answer = ZnStatus(ZN_OK)

    private var table: UnsafeMutablePointer<ZnHostApiV1>!
    private var doc: ZNotesDoc { ZNotesDoc(host: ZNotesHost(api: table, me: 1), handle: 2) }

    override func setUp() {
        Self.runs = []
        Self.answer = ZnStatus(ZN_OK)
        table = .allocate(capacity: 1)
        table.initialize(to: ZnHostApiV1())
        table.pointee.struct_size = UInt32(MemoryLayout<ZnHostApiV1>.size)
        table.pointee.run_host_command = { me, doc, revision, id, target in
            KitTests.runs.append(Run(plugin: me, doc: doc, revision: revision, command: string(id),
                                     target: target.map { ZNotesRange(start: $0.pointee.start, length: $0.pointee.len) }))
            return KitTests.answer
        }
    }

    override func tearDown() { table.deallocate() }

    // MARK: Decorations

    private let range = ZNotesRange(start: 2, length: 3)

    private func raw(_ kind: ZNotesDecoration.Kind) -> ZnDecoration { ZNotesDecoration(id: 7, range: range, kind: kind).raw }

    func testWidgetFields() {
        let d = raw(.widget(.checkbox(checked: true), reveal: .inside(ZNotesRange(start: 1, length: 9)), width: 10, height: 80))
        XCTAssertEqual(d.deco_id, 7)
        XCTAssertEqual([d.range.start, d.range.len], [2, 3])
        XCTAssertEqual(d.kind, ZN_DECO_WIDGET.rawValue)
        XCTAssertEqual(d.widget_kind, ZN_WIDGET_CHECKBOX.rawValue)
        XCTAssertEqual(d.widget_flags, UInt32(ZN_WIDGET_CHECKED))
        XCTAssertEqual(d.widget_width, 10)
        XCTAssertEqual(d.widget_height, 80)
        XCTAssertEqual(d.flags, UInt32(ZN_DECO_REVEAL_ON_CARET_LINE))
        XCTAssertEqual([d.reveal_range.start, d.reveal_range.len], [1, 9])

        XCTAssertEqual(raw(.widget(.checkbox(checked: false))).widget_flags, 0)
        XCTAssertEqual(raw(.widget(.rule)).widget_kind, ZN_WIDGET_HRULE.rawValue)
        XCTAssertEqual(raw(.widget(.custom)).widget_kind, ZN_WIDGET_CUSTOM.rawValue)
        XCTAssertEqual(raw(.widget(.custom)).widget_flags, 0)
        XCTAssertEqual(raw(.widget(.customBelow)).widget_kind, ZN_WIDGET_CUSTOM.rawValue)
        XCTAssertEqual(raw(.widget(.customBelow)).widget_flags, UInt32(ZN_WIDGET_BELOW))
    }

    func testTableFields() {
        let cells = [ZNotesTable.Cell(place: ZNotesRange(start: 1, length: 3), range: ZNotesRange(start: 2, length: 1)),
                     ZNotesTable.Cell(place: ZNotesRange(start: 4, length: 0), range: ZNotesRange(start: 4, length: 0), missing: .init(before: " | ", after: "ё"))]
        let table = ZNotesTable(aligns: [ZN_TABLE_ALIGN_NONE, ZN_TABLE_ALIGN_RIGHT], cells: cells)
        XCTAssertEqual(raw(.widget(.table(table))).widget_kind, ZN_WIDGET_TABLE.rawValue)
        let kept = RawTable(table), t = kept.table.pointee
        XCTAssertEqual(Int(t.struct_size), MemoryLayout<ZnTable>.size)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: t.aligns.ptr.assumingMemoryBound(to: UInt32.self), count: t.aligns.n)), [0, 3])
        let c = Array(UnsafeBufferPointer(start: t.cells.ptr.assumingMemoryBound(to: ZnTableCell.self), count: t.cells.n))
        XCTAssertEqual(c.map(\.flags), [0, UInt32(ZN_TABLE_CELL_MISSING)])
        XCTAssertEqual([c[0].place.start, c[0].place.len, c[0].range.start, c[0].range.len], [1, 3, 2, 1])
        XCTAssertEqual([c[1].before.len, c[1].after.len], [3, 2])
        withExtendedLifetime(kept) {}
    }

    func testTextFields() {
        let d = raw(.widget(.text("Совет", flags: UInt32(ZN_STYLE_BOLD), foreground: ZN_COLOR_SUCCESS)))
        XCTAssertEqual(d.widget_kind, ZN_WIDGET_TEXT.rawValue)
        XCTAssertEqual([d.style_flags, d.fg_token], [UInt32(ZN_STYLE_BOLD), 10])
        let kept = RawWidgetText("Совет"), t = kept.data.pointee
        XCTAssertEqual(Int(t.struct_size), MemoryLayout<ZnWidgetText>.size)
        XCTAssertEqual(String(decoding: UnsafeRawBufferPointer(start: t.text.ptr, count: t.text.len), as: UTF8.self), "Совет")
        withExtendedLifetime(kept) {}
    }

    /// Everything a text points to lives while the host reads it.
    func testTextsReachTheHost() throws {
        table.pointee.set_decorations = { _, _, _, _, list in
            let d = UnsafeBufferPointer(start: list.ptr.assumingMemoryBound(to: ZnDecoration.self), count: list.n)
            let texts = d.map { x -> String in
                let t = x.widget_data.assumingMemoryBound(to: ZnWidgetText.self).pointee.text
                return String(decoding: UnsafeRawBufferPointer(start: t.ptr, count: t.len), as: UTF8.self)
            }
            return ZnStatus(texts == ["Note", "Tip"] ? ZN_OK : ZN_ERR_INVALID_ARG)
        }
        try doc.setDecorations(["Note", "Tip"].map { ZNotesDecoration(id: 1, range: range, kind: .widget(.text($0))) }, layer: 0, revision: 1)
    }

    /// Only a block has a layout, and every one points to its own while the host reads it.
    func testLayoutsReachTheHost() throws {
        table.pointee.set_decorations = { _, _, _, _, list in
            let d = UnsafeBufferPointer(start: list.ptr.assumingMemoryBound(to: ZnDecoration.self), count: list.n)
            let heights = d.map { x -> Float in
                guard x.flags & UInt32(ZN_DECO_LAYOUT) != 0, let data = x.widget_data else { return -1 }
                let l = data.assumingMemoryBound(to: ZnLayout.self).pointee
                return l.struct_size == UInt32(MemoryLayout<ZnLayout>.size) && l.rule_token == ZN_COLOR_LINK.rawValue && l.rule_width == 2
                    && l.indent == 1.5 && l.hang == 3 ? l.line_height : -2
            }
            return ZnStatus(heights == [1, -1, 3, -1] ? ZN_OK : ZN_ERR_INVALID_ARG)
        }
        func block(_ height: Float?, _ kind: ZNotesDecoration.Kind = .block()) -> ZNotesDecoration {
            var d = ZNotesDecoration(id: 1, range: range, kind: kind)
            d.layout = height.map {
                var l = ZNotesLayout()
                (l.lineHeight, l.rule, l.ruleWidth, l.indent, l.hang) = ($0, ZN_COLOR_LINK, 2, 1.5, 3)
                return l
            }
            return d
        }
        try doc.setDecorations([block(1), block(nil), block(3), block(4, .style(flags: 0))], layer: 0, revision: 1)
    }

    /// Only a style has code, and every one points to its own while the host reads it.
    func testCodeReachesTheHost() throws {
        table.pointee.set_decorations = { _, _, _, _, list in
            let d = UnsafeBufferPointer(start: list.ptr.assumingMemoryBound(to: ZnDecoration.self), count: list.n)
            let names = d.map { x -> String in
                guard x.flags & UInt32(ZN_DECO_SYNTAX) != 0, let data = x.widget_data else { return "-" }
                let s = data.assumingMemoryBound(to: ZnSyntax.self).pointee
                guard s.struct_size == UInt32(MemoryLayout<ZnSyntax>.size), s.code.start == 3, s.code.len == 1 else { return "?" }
                return String(decoding: UnsafeRawBufferPointer(start: s.language.ptr, count: s.language.len), as: UTF8.self)
            }
            return ZnStatus(names == ["js", "-", "", "-"] ? ZN_OK : ZN_ERR_INVALID_ARG)
        }
        func style(_ language: String?, _ kind: ZNotesDecoration.Kind = .style(flags: 0)) -> ZNotesDecoration {
            var d = ZNotesDecoration(id: 1, range: range, kind: kind)
            d.syntax = language.map { ZNotesSyntax(code: ZNotesRange(start: 3, length: 1), language: $0) }
            return d
        }
        try doc.setDecorations([style("js"), style(nil), style(""), style("js", .hide(.never))], layer: 0, revision: 1)
    }

    func testStyleFields() {
        let d = raw(.style(flags: UInt32(ZN_STYLE_ITALIC), fontScale: 1.5, foreground: ZN_COLOR_LINK, background: ZN_COLOR_CODE_BG))
        XCTAssertEqual(d.kind, ZN_DECO_STYLE.rawValue)
        XCTAssertEqual(d.style_flags, UInt32(ZN_STYLE_ITALIC))
        XCTAssertEqual(d.font_scale, 1.5)
        XCTAssertEqual([d.fg_token, d.bg_token, d.bar_token], [ZN_COLOR_LINK.rawValue, ZN_COLOR_CODE_BG.rawValue, 0])
        XCTAssertEqual(d.flags, 0)
    }

    func testBlockFields() {
        let d = raw(.block(background: ZN_COLOR_HIGHLIGHT, bar: ZN_COLOR_QUOTE_BAR))
        XCTAssertEqual(d.kind, ZN_DECO_BLOCK.rawValue)
        XCTAssertEqual([d.fg_token, d.bg_token, d.bar_token], [0, ZN_COLOR_HIGHLIGHT.rawValue, ZN_COLOR_QUOTE_BAR.rawValue])
    }

    func testWideBlock() {
        var d = ZNotesDecoration(id: 7, range: range, kind: .widget(.custom, reveal: .onCaretLine))
        XCTAssertEqual(d.raw.flags & UInt32(ZN_DECO_WIDE), 0)
        d.isWide = true
        XCTAssertEqual(d.raw.flags, UInt32(ZN_DECO_WIDE) | UInt32(ZN_DECO_REVEAL_ON_CARET_LINE))
    }

    func testTextColumn() throws {
        XCTAssertThrowsError(try doc.setTextColumn(true)) { XCTAssertEqual($0 as? ZNotesError, .unsupported) } // an older znotes
        table.pointee.set_text_column = { _, _, on in ZnStatus(on ? ZN_OK : ZN_ERR_STALE) }
        XCTAssertNoThrow(try doc.setTextColumn(true))
        XCTAssertThrowsError(try doc.setTextColumn(false)) { XCTAssertEqual($0 as? ZNotesError, .stale) }
    }

    /// What came after the final revision: an older znotes has a shorter table and none of the capabilities.
    func testCoverStatusAndCommandsOfAnyTab() throws {
        func add() throws {
            _ = try doc.createPanel(id: "table", title: "Table", kind: ZN_PANEL_COVER)
        }
        func register() throws { try doc.host.registerCommand(id: "check", title: "Check", anyTab: true) }
        table.pointee.has_capability = { _ in false }
        table.pointee.panel_create = { _, _, d, out in
            out?.pointee = 5
            return ZnStatus(d?.pointee.kind == ZN_PANEL_COVER.rawValue ? ZN_OK : ZN_ERR_INVALID_ARG)
        }
        table.pointee.register_command = { _, d in ZnStatus(d?.pointee.flags == UInt32(ZN_CMD_ANY_TAB) ? ZN_OK : ZN_ERR_CONFLICT) }
        for call in [add, register, { try self.doc.setStatus("x") }] {
            XCTAssertThrowsError(try call()) { XCTAssertEqual($0 as? ZNotesError, .unsupported) }
        }
        table.pointee.has_capability = { ["panels.cover", "commands.any_tab"].contains(string($0)) }
        table.pointee.set_status = { _, _, text in ZnStatus(string(text) == "2, имя" ? ZN_OK : ZN_ERR_STALE) }
        XCTAssertTrue(doc.host.hasCapability("panels.cover"))
        XCTAssertFalse(doc.host.hasCapability("status"))
        XCTAssertNoThrow(try add())
        XCTAssertNoThrow(try register())
        XCTAssertNoThrow(try doc.setStatus("2, имя"))
        XCTAssertThrowsError(try doc.host.registerCommand(id: "own", title: "Own")) { XCTAssertEqual($0 as? ZNotesError, .conflict, "no flag") }
    }

    func testRevealOfHidden() {
        for (reveal, flags) in [(ZNotesDecoration.Reveal.never, 0), (.onCaretLine, UInt32(ZN_DECO_REVEAL_ON_CARET_LINE))] {
            let d = raw(.hide(reveal))
            XCTAssertEqual(d.kind, ZN_DECO_HIDE.rawValue)
            XCTAssertEqual(d.flags, flags)
            XCTAssertEqual(d.reveal_range.len, 0)
        }
    }

    // MARK: Commands of znotes

    func testHostCommandsReachTheHost() throws {
        try doc.runHostCommand(.toggleDone, baseRevision: 5, target: ZNotesRange(start: 1, length: 3))
        try doc.runHostCommand(.saveFile, baseRevision: 0)
        XCTAssertEqual(Self.runs, [
            Run(plugin: 1, doc: 2, revision: 5, command: "list.toggle_done", target: ZNotesRange(start: 1, length: 3)),
            Run(plugin: 1, doc: 2, revision: 0, command: "file.save", target: nil),
        ])
    }

    func testRefusedHostCommandThrows() {
        for target in [nil, range] {
            Self.answer = ZnStatus(ZN_ERR_STALE_REV)
            XCTAssertThrowsError(try doc.runHostCommand(.checklist, baseRevision: 1, target: target)) {
                XCTAssertEqual($0 as? ZNotesError, .staleRevision)
            }
        }
        // The table of an older znotes ends before the function.
        table.pointee.struct_size = UInt32(MemoryLayout<ZnHostApiV1>.offset(of: \.run_host_command)!)
        XCTAssertThrowsError(try doc.runHostCommand(.saveFile, baseRevision: 1)) { XCTAssertEqual($0 as? ZNotesError, .unsupported) }
        XCTAssertEqual(Self.runs.count, 2)
    }

    func testTableCursor() throws {
        table.pointee.table_cursor_get = { me, doc, out in
            guard KitTests.answer == ZnStatus(ZN_OK), let out, out.pointee.struct_size == 32 else { return KitTests.answer }
            out.pointee = ZnTableCursor(struct_size: 32, row: 1, column: 2, rows: 3, columns: 4, reserved: 0, deco_id: me + doc)
            return KitTests.answer
        }
        table.pointee.table_cursor_set = { _, _, row, column in row == 1 && column == 2 ? KitTests.answer : ZnStatus(ZN_ERR_PLUGIN) }
        XCTAssertEqual(try doc.tableCursor(), ZNotesTableCursor(row: 1, column: 2, rows: 3, columns: 4, id: 3))
        try doc.setTableCursor(row: 1, column: 2)
        XCTAssertThrowsError(try doc.setTableCursor(row: -1, column: 2)) { XCTAssertEqual($0 as? ZNotesError, .invalidArgument) }
        Self.answer = ZnStatus(ZN_ERR_NOT_FOUND)
        XCTAssertNil(try doc.tableCursor())
        XCTAssertThrowsError(try doc.setTableCursor(row: 1, column: 2)) { XCTAssertEqual($0 as? ZNotesError, .notFound) }
        Self.answer = ZnStatus(ZN_ERR_STALE)
        XCTAssertThrowsError(try doc.tableCursor()) { XCTAssertEqual($0 as? ZNotesError, .stale) }
        // The table of an older znotes ends before the functions.
        Self.answer = ZnStatus(ZN_OK)
        table.pointee.struct_size = UInt32(MemoryLayout<ZnHostApiV1>.offset(of: \.table_cursor_get)!)
        XCTAssertThrowsError(try doc.tableCursor()) { XCTAssertEqual($0 as? ZNotesError, .unsupported) }
        XCTAssertThrowsError(try doc.setTableCursor(row: 1, column: 2)) { XCTAssertEqual($0 as? ZNotesError, .unsupported) }
    }

    /// The table of an older znotes is shorter: nothing is read past its `struct_size`, what it does not have is absent.
    func testShortHostTable() throws {
        table.pointee.buf_free = { free($0) }
        table.pointee.translate = { _, en, out in
            guard string(en) == "Split", let out else { return ZnStatus(ZN_ERR_NOT_FOUND) }
            let p = malloc(2)!.assumingMemoryBound(to: UInt8.self)
            (p[0], p[1]) = (0x4F, 0x4B)
            out.pointee = ZnBuf(ptr: p, len: 2)
            return ZnStatus(ZN_OK)
        }
        // The table ends where readable memory ends: one byte further is a crash.
        let page = Int(getpagesize())
        let base = mmap(nil, 2 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)!
        XCTAssertEqual(mprotect(base + page, page, PROT_NONE), 0)
        defer { munmap(base, 2 * page) }
        func host(size: Int) -> ZNotesHost {
            table.pointee.struct_size = UInt32(size)
            let p = base + page - size
            p.copyMemory(from: table, byteCount: size)
            return ZNotesHost(api: UnsafePointer(p.assumingMemoryBound(to: ZnHostApiV1.self)), me: 1)
        }
        let command = MemoryLayout<ZnHostApiV1>.offset(of: \.run_host_command)!
        let translate = MemoryLayout<ZnHostApiV1>.offset(of: \.translate)!

        var h = host(size: command + MemoryLayout<UnsafeRawPointer>.size)
        XCTAssertEqual(h.translate("Split"), "OK")
        try ZNotesDoc(host: h, handle: 2).runHostCommand(.saveFile, baseRevision: 1)
        XCTAssertEqual(Self.runs.count, 1)

        h = host(size: command)
        XCTAssertEqual(h.translate("Split"), "OK")
        XCTAssertThrowsError(try ZNotesDoc(host: h, handle: 2).runHostCommand(.saveFile, baseRevision: 1)) { XCTAssertEqual($0 as? ZNotesError, .unsupported) }

        h = host(size: translate)
        XCTAssertNil(h.table.translate)
        XCTAssertNil(h.translate("Split"))
        XCTAssertEqual(Self.runs.count, 1)
    }

    // MARK: Views of widgets

    private final class Views: ZNotesPlugin {
        nonisolated(unsafe) static var last: Views?
        var released: [NSView] = []
        let view = NSView()
        init(host: ZNotesHost) throws { Self.last = self }
        func onCommand(_ id: String, doc: ZNotesDoc?) throws {}
        func makeWidgetView(id: UInt64, doc: ZNotesDoc) -> NSView? { id == 7 && doc.handle == 2 ? view : nil }
        func willReleaseWidgetView(_ view: NSView) { released.append(view) }
    }

    func testWidgetViewsGoThroughThePluginTable() throws {
        table.pointee.api_version = ZNotesPluginKit.abiVersion
        table.pointee.draft_revision = ZNotesPluginKit.abiDraftRevision
        var api = ZnPluginApiV1()
        api.struct_size = UInt32(MemoryLayout<ZnPluginApiV1>.size)
        XCTAssertEqual(ZNotesPluginKit.entry(Views.self, table, &api), ZnStatus(ZN_OK))
        XCTAssertEqual(api.`init`(api.ctx, 1), ZnStatus(ZN_OK))
        let plugin = try XCTUnwrap(Views.last)
        defer { Views.last = nil }
        XCTAssertNil(api.create_widget_view(api.ctx, 2, 8))
        let made = try XCTUnwrap(api.create_widget_view(api.ctx, 2, 7))
        api.will_release_widget_view(api.ctx, made)
        XCTAssertEqual(plugin.released, [plugin.view])
        XCTAssertTrue(Unmanaged<NSView>.fromOpaque(made).takeRetainedValue() === plugin.view, "the host takes the +1 over")
        api.`deinit`(api.ctx)
    }

    // MARK: Events

    func testWidgetEvent() {
        var e = ZnEvent()
        e.type = ZN_EV_WIDGET.rawValue
        e.doc = 2
        e.deco_id = 7
        e.value = 1.5
        withZnStr("payload") { text in
            withZnStr("key") { key in
                e.text = text
                e.key = key
                guard case let .widget(d, id, action, payload) = ZNotesEvent(e, host: doc.host) else { return XCTFail("another event") }
                XCTAssertEqual(d, doc)
                XCTAssertEqual(id, 7)
                XCTAssertEqual(action, 1.5)
                XCTAssertEqual(payload, "payload")
            }
        }
    }

    func testHostCommandDoneEvent() {
        for (value, expected) in [(1.0, true), (0.0, false)] {
            var e = ZnEvent()
            e.type = ZN_EV_HOST_COMMAND_DONE.rawValue
            e.doc = 2
            e.value = value
            withZnStr("text") { text in
                withZnStr("file.save") { key in
                    e.text = text
                    e.key = key
                    guard case let .hostCommandDone(d, command, done) = ZNotesEvent(e, host: doc.host) else { return XCTFail("another event") }
                    XCTAssertEqual(d, doc)
                    XCTAssertEqual(command, "file.save")
                    XCTAssertEqual(done, expected)
                }
            }
        }
    }
}
