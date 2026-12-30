import Darwin
import Foundation
import XCTest
import ZNotesCore
import ZNotesPluginABI
@testable import ZNotesPlugins

/// `set_decorations`, `clear_decorations`, `run_host_command` and the views of widgets: what the runtime takes from a plugin
/// and what it tells it. How the editor draws it is tested in ZNotesAppTests.
final class DecorationHostTests: PluginTestCase {
    private var inst: PluginInstance!
    private var folder: URL!
    private var d: FakeDoc!
    private var h: UInt64 { runtime.handle(for: d) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        (inst, folder) = try enableFixture()
        d = doc("- [ ] one\ntwo")
        clearLog()
    }

    private func log() -> [String] {
        String(cString: Fixture.symbol("fixture_log", in: folder, as: LogFn.self)!()).split(separator: " ").map(String.init)
    }

    private func clearLog() { Fixture.symbol("fixture_clear_log", in: folder, as: (@convention(c) () -> Void).self)!() }

    private func raw(_ kind: ZnDecorationKind, _ start: Int, _ length: Int, id: UInt64 = 0) -> ZnDecoration {
        var x = ZnDecoration()
        x.deco_id = id
        x.kind = kind.rawValue
        x.range = ZnRange(start: UInt32(start), len: UInt32(length))
        return x
    }

    /// With the elements `stride` bytes apart, and `size` bytes of each filled.
    private func send(_ list: [ZnDecoration], layer: UInt32 = 0, revision: UInt64 = 1, stride: Int = MemoryLayout<ZnDecoration>.stride) -> ZnStatus {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: stride * list.count + 200, alignment: 16)
        defer { buffer.deallocate() }
        memset(buffer, 0xAB, stride * list.count + 200)
        for (i, var x) in list.enumerated() { (buffer + i * stride).copyMemory(from: &x, byteCount: min(stride, MemoryLayout<ZnDecoration>.size)) }
        return host.set_decorations!(inst.handle, h, revision, layer, ZnArray(ptr: buffer, n: list.count, elem_size: stride))
    }

    private func layer(_ n: UInt32 = 0) -> [Decoration]? { d.layers[.init(plugin: inst.id, layer: n)] }

    // MARK: Decorations

    func testArraysOfOtherVersionsOfTheABI() {
        let list = [raw(ZN_DECO_HIDE, 0, 2), raw(ZN_DECO_STYLE, 6, 3)]
        for stride in [MemoryLayout<ZnDecoration>.stride, MemoryLayout<ZnDecoration>.stride + 24] {
            XCTAssertEqual(send(list, stride: stride), ZnStatus(ZN_OK))
            XCTAssertEqual(layer()?.map(\.range), [NSRange(location: 0, length: 2), NSRange(location: 6, length: 3)], "\(stride)")
        }
        XCTAssertEqual(send(list, stride: 16), ZnStatus(ZN_ERR_INVALID_ARG))
    }

    /// Kinds of a newer version, also with fields that mean something else there: the rest is drawn.
    func testUnknownKindsAreLeftOut() {
        var kind = raw(ZN_DECO_HIDE, 900, 900), widget = raw(ZN_DECO_WIDGET, 900, 900, id: 1)
        kind.kind = 77
        widget.widget_kind = 77
        XCTAssertEqual(send([kind, raw(ZN_DECO_HIDE, 0, 2), widget]), ZnStatus(ZN_OK))
        XCTAssertEqual(layer()?.map(\.kind), [.hide])
    }

    func testFieldsReachTheEditor() throws {
        var x = raw(ZN_DECO_WIDGET, 2, 3, id: 9)
        x.widget_kind = ZN_WIDGET_CHECKBOX.rawValue
        x.widget_flags = UInt32(ZN_WIDGET_CHECKED)
        x.widget_height = .nan
        x.widget_width = 1e9
        x.flags = UInt32(ZN_DECO_REVEAL_ON_CARET_LINE)
        var y = raw(ZN_DECO_STYLE, 6, 3)
        y.style_flags = UInt32(ZN_STYLE_BOLD | ZN_STYLE_MONO)
        y.font_scale = 1000
        y.fg_token = ZN_COLOR_LINK.rawValue
        y.bg_token = ZN_COLOR_CODE_BG.rawValue
        var z = raw(ZN_DECO_HIDE, 0, 2)
        z.reveal_range = ZnRange(start: 0, len: 9)
        XCTAssertEqual(send([x, y, z]), ZnStatus(ZN_OK))
        let list = try XCTUnwrap(layer())
        XCTAssertEqual(list.map(\.reveal), [.onItsLines, .never, .inside(NSRange(location: 0, length: 9))])
        XCTAssertEqual([list[0].widgetHeight, list[0].widgetWidth, list[1].fontScale], [0, 10_000, 10])
        XCTAssertTrue(list[0].isChecked)
        XCTAssertEqual(list[0].id, 9)
        XCTAssertEqual(list[1].styles, [.bold, .mono])
        XCTAssertEqual([list[1].foreground, list[1].background], [Decoration.Color.link.rawValue, Decoration.Color.codeBackground.rawValue])
    }

    func testWideBlocks() throws {
        var wide = raw(ZN_DECO_BLOCK, 0, 9)
        wide.flags = UInt32(ZN_DECO_WIDE)
        var widget = raw(ZN_DECO_WIDGET, 10, 3, id: 1)
        widget.widget_kind = ZN_WIDGET_CUSTOM.rawValue
        widget.flags = UInt32(ZN_DECO_WIDE) | UInt32(ZN_DECO_REVEAL_ON_CARET_LINE)
        XCTAssertEqual(send([wide, raw(ZN_DECO_BLOCK, 0, 9), widget]), ZnStatus(ZN_OK))
        let list = try XCTUnwrap(layer())
        XCTAssertEqual(list.map(\.isWide), [true, false, true])
        XCTAssertEqual(list.map(\.reveal), [.never, .never, .onItsLines])
    }

    func testTextColumn() {
        XCTAssertTrue(znstr("editor.text_column") { host.has_capability!($0) })
        XCTAssertEqual(host.set_text_column!(inst.handle, h, true), ZnStatus(ZN_OK))
        XCTAssertEqual(d.columnPlugins, [inst.id])
        XCTAssertEqual(host.set_text_column!(inst.handle, h, false), ZnStatus(ZN_OK))
        XCTAssertEqual(d.columnPlugins, [])
        XCTAssertEqual(host.set_text_column!(inst.handle, 999, true), ZnStatus(ZN_ERR_STALE))
        // Disabling the plugin takes it back.
        XCTAssertEqual(host.set_text_column!(inst.handle, h, true), ZnStatus(ZN_OK))
        runtime.disable(inst.id)
        XCTAssertEqual(d.columnPlugins, [])
    }

    func testRefusedLayersChangeNothing() {
        XCTAssertEqual(send([raw(ZN_DECO_HIDE, 0, 2)]), ZnStatus(ZN_OK))
        XCTAssertEqual(send([], revision: 0), ZnStatus(ZN_ERR_STALE_REV))
        XCTAssertEqual(send([raw(ZN_DECO_HIDE, 0, 1), raw(ZN_DECO_HIDE, 12, 2)]), ZnStatus(ZN_ERR_OUT_OF_RANGE))
        var x = raw(ZN_DECO_HIDE, 0, 1)
        x.reveal_range = ZnRange(start: 5, len: 100)
        XCTAssertEqual(send([x]), ZnStatus(ZN_ERR_OUT_OF_RANGE))
        XCTAssertEqual(layer()?.map(\.range.length), [2])
        XCTAssertEqual(host.set_decorations!(inst.handle, h, 1, 0, ZnArray(ptr: nil, n: 3, elem_size: 80)), ZnStatus(ZN_ERR_INVALID_ARG))
    }

    func testTableReachesTheEditor() throws {
        func cell(_ start: UInt32, _ length: UInt32, missing: Bool = false) -> ZnTableCell {
            var c = ZnTableCell()
            c.place = ZnRange(start: start, len: length)
            c.range = ZnRange(start: start, len: length)
            c.flags = missing ? UInt32(ZN_TABLE_CELL_MISSING) : 0
            return c
        }
        func send(_ cells: [ZnTableCell], size: Int = MemoryLayout<ZnTable>.size) -> ZnStatus {
            let aligns: [UInt32] = [ZN_TABLE_ALIGN_NONE.rawValue, ZN_TABLE_ALIGN_CENTER.rawValue]
            return aligns.withUnsafeBytes { a in
                cells.withUnsafeBytes { c in
                    var table = ZnTable()
                    table.struct_size = UInt32(size)
                    table.aligns = ZnArray(ptr: a.baseAddress, n: 2, elem_size: 4)
                    table.cells = ZnArray(ptr: c.baseAddress, n: cells.count, elem_size: MemoryLayout<ZnTableCell>.stride)
                    return withUnsafePointer(to: table) { p in
                        var x = raw(ZN_DECO_WIDGET, 2, 9, id: 1)
                        x.widget_kind = ZN_WIDGET_TABLE.rawValue
                        x.widget_data = UnsafeRawPointer(p)
                        return self.send([x])
                    }
                }
            }
        }
        XCTAssertEqual(send([cell(3, 2), cell(6, 0), cell(7, 1), cell(8, 0, missing: true)]), ZnStatus(ZN_OK))
        let table = try XCTUnwrap(layer()?.first?.table)
        XCTAssertEqual(table.alignments, [.none, .center])
        XCTAssertEqual(table.cells.map(\.range), [NSRange(location: 1, length: 2), NSRange(location: 4, length: 0), NSRange(location: 5, length: 1), NSRange(location: 6, length: 0)])
        XCTAssertEqual(table.cells.map { $0.missing != nil }, [false, false, false, true])
        for broken in [[cell(3, 2)], [], [cell(1, 2), cell(5, 1)], [cell(3, 2), cell(10, 9)], [cell(6, 2), cell(3, 1)]] {
            XCTAssertEqual(send(broken), ZnStatus(ZN_ERR_INVALID_ARG))
        }
        XCTAssertEqual(send([cell(3, 2), cell(6, 1)], size: 8), ZnStatus(ZN_ERR_INVALID_ARG))
        var x = raw(ZN_DECO_WIDGET, 2, 9)
        x.widget_kind = ZN_WIDGET_TABLE.rawValue
        XCTAssertEqual(self.send([x]), ZnStatus(ZN_ERR_INVALID_ARG), "no data")
    }

    func testTextReachesTheEditor() throws {
        func send(_ bytes: [UInt8], size: Int = MemoryLayout<ZnWidgetText>.size) -> ZnStatus {
            bytes.withUnsafeBytes { b in
                var text = ZnWidgetText()
                text.struct_size = UInt32(size)
                text.text = ZnStr(ptr: b.baseAddress?.assumingMemoryBound(to: CChar.self), len: b.count)
                return withUnsafePointer(to: text) { p in
                    var x = raw(ZN_DECO_WIDGET, 2, 3, id: 1)
                    x.widget_kind = ZN_WIDGET_TEXT.rawValue
                    x.widget_data = UnsafeRawPointer(p)
                    x.style_flags = UInt32(ZN_STYLE_BOLD)
                    x.fg_token = ZN_COLOR_IMPORTANT.rawValue
                    return self.send([x])
                }
            }
        }
        let longest = String(repeating: "я", count: Int(ZN_WIDGET_TEXT_MAX) / 2)
        for good in ["Важно", longest] {
            XCTAssertEqual(send(Array(good.utf8)), ZnStatus(ZN_OK))
            let d = try XCTUnwrap(layer()?.first)
            XCTAssertEqual(d.text, good)
            XCTAssertEqual(d.styles, .bold)
            XCTAssertEqual(d.foreground, Decoration.Color.important.rawValue)
        }
        for broken in ["", longest + "a", "a\nb", "a\tb", "a\u{2028}b", "a\0"] {
            XCTAssertEqual(send(Array(broken.utf8)), ZnStatus(ZN_ERR_INVALID_ARG), broken)
        }
        XCTAssertEqual(send([0x61, 0xFF]), ZnStatus(ZN_ERR_INVALID_ARG), "not UTF-8")
        XCTAssertEqual(send([0x61], size: 8), ZnStatus(ZN_ERR_INVALID_ARG), "a part of the structure")
        var x = raw(ZN_DECO_WIDGET, 2, 3)
        x.widget_kind = ZN_WIDGET_TEXT.rawValue
        XCTAssertEqual(self.send([x]), ZnStatus(ZN_ERR_INVALID_ARG), "no data")
        XCTAssertEqual(layer()?.first?.text, longest, "a refused layer changes nothing")
    }

    func testLayoutReachesTheEditor() throws {
        func send(_ layout: ZnLayout, _ kind: ZnDecorationKind = ZN_DECO_BLOCK, flags: Int = ZN_DECO_LAYOUT) -> ZnStatus {
            withUnsafePointer(to: layout) { p in
                var x = raw(kind, 0, 9)
                x.flags = UInt32(flags)
                x.bar_token = ZN_COLOR_QUOTE_BAR.rawValue
                x.widget_data = UnsafeRawPointer(p)
                return self.send([x])
            }
        }
        let good = ZnLayout(struct_size: UInt32(MemoryLayout<ZnLayout>.size), rule_token: ZN_COLOR_QUOTE_BAR.rawValue, line_height: 1.5, empty_height: 0.5,
                            space_before: 2, pad_x: 1, pad_y: 0.25, corner_radius: 6, rule_gap: 0.75, rule_width: 3,
                            indent: 1.75, hang: 2)
        XCTAssertEqual(send(good), ZnStatus(ZN_OK))
        var want = Decoration.Layout()
        (want.lineHeight, want.emptyHeight, want.spaceBefore, want.padX, want.padY) = (1.5, 0.5, 2, 1, 0.25)
        (want.cornerRadius, want.rule, want.ruleGap, want.ruleWidth) = (6, Decoration.Color.quoteBar.rawValue, 0.75, 3)
        (want.indent, want.hang) = (1.75, 2)
        XCTAssertEqual(layer()?.first?.layout, want)
        XCTAssertEqual(layer()?.first?.bar, Decoration.Color.quoteBar.rawValue)

        // A part of the structure or none: refused, and the layer stays.
        for size in [0, 4, PluginRuntime.minLayoutSize - 1] {
            var short = good
            short.struct_size = UInt32(size)
            XCTAssertEqual(send(short), ZnStatus(ZN_ERR_INVALID_ARG), "\(size)")
        }
        var x = raw(ZN_DECO_BLOCK, 0, 9)
        x.flags = UInt32(ZN_DECO_LAYOUT)
        XCTAssertEqual(self.send([x]), ZnStatus(ZN_ERR_INVALID_ARG), "no data")
        XCTAssertEqual(layer()?.first?.layout, want, "a refused layer changes nothing")

        // A plugin built before `indent` and `hang`: what is after its structure is not read.
        var before = good
        before.struct_size = UInt32(PluginRuntime.minLayoutSize)
        XCTAssertEqual(PluginRuntime.minLayoutSize, 40)
        XCTAssertEqual(send(before), ZnStatus(ZN_OK))
        (want.indent, want.hang) = (0, 0)
        XCTAssertEqual(layer()?.first?.layout, want)

        // A structure of a later version, and numbers that are none.
        var odd = good
        odd.struct_size += 64
        (odd.line_height, odd.empty_height, odd.space_before, odd.pad_x) = (.nan, .infinity, -1, 1e9)
        (odd.indent, odd.hang) = (.nan, .max)
        XCTAssertEqual(send(odd), ZnStatus(ZN_OK))
        let read = try XCTUnwrap(layer()?.first?.layout)
        XCTAssertEqual([read.lineHeight, read.emptyHeight, read.spaceBefore, read.padX, read.indent], [0, 0, 0, 100, 0])
        XCTAssertEqual(read.hang, Int(UInt32.max))

        // Without the flag, or not of a block, the pointer is not read.
        XCTAssertEqual(send(good, flags: 0), ZnStatus(ZN_OK))
        XCTAssertNil(layer()?.first?.layout)
        XCTAssertEqual(send(good, ZN_DECO_STYLE), ZnStatus(ZN_OK))
        XCTAssertNil(layer()?.first?.layout)
    }

    func testCodeReachesTheEditor() throws {
        func send(_ language: [UInt8], code: (UInt32, UInt32) = (3, 4), size: Int = MemoryLayout<ZnSyntax>.size, _ kind: ZnDecorationKind = ZN_DECO_STYLE,
                  flags: Int = ZN_DECO_SYNTAX) -> ZnStatus {
            language.withUnsafeBytes { b in
                var syntax = ZnSyntax()
                syntax.struct_size = UInt32(size)
                syntax.code = ZnRange(start: code.0, len: code.1)
                syntax.language = ZnStr(ptr: b.baseAddress?.assumingMemoryBound(to: CChar.self), len: b.count)
                return withUnsafePointer(to: syntax) { p in
                    var x = raw(kind, 2, 8)
                    x.flags = UInt32(flags)
                    x.style_flags = UInt32(ZN_STYLE_MONO)
                    x.widget_data = UnsafeRawPointer(p)
                    return self.send([x])
                }
            }
        }
        XCTAssertTrue(znstr("decorations.syntax") { host.has_capability!($0) })
        let code = NSRange(location: 3, length: 4)
        XCTAssertEqual(send(Array("c++".utf8)), ZnStatus(ZN_OK))
        XCTAssertEqual(layer()?.first?.syntax, .init(code: code, language: "c++"))
        XCTAssertEqual(layer()?.first?.styles, .mono)
        // Of a later version.
        XCTAssertEqual(send(Array("js".utf8), size: 200), ZnStatus(ZN_OK))

        // A typo in the text of the user must not take the look off the document.
        let longest = String(repeating: "a", count: Int(ZN_SYNTAX_LANGUAGE_MAX))
        for (name, want) in [("такого нет", "такого нет"), ("", ""), (longest, longest), (longest + "a", "")] {
            XCTAssertEqual(send(Array(name.utf8)), ZnStatus(ZN_OK), name)
            XCTAssertEqual(layer()?.first?.syntax, .init(code: code, language: want))
        }
        for r in [(2, 8), (2, 0), (10, 0)] as [(UInt32, UInt32)] { XCTAssertEqual(send([0x61], code: r), ZnStatus(ZN_OK), "\(r)") }

        XCTAssertEqual(send(Array("js".utf8)), ZnStatus(ZN_OK))
        for r in [(1, 3), (3, 8), (11, 0), (900, 1), (.max, .max)] as [(UInt32, UInt32)] {
            XCTAssertEqual(send([0x61], code: r), ZnStatus(ZN_ERR_OUT_OF_RANGE), "\(r)")
        }
        XCTAssertEqual(send([0x61, 0xFF]), ZnStatus(ZN_ERR_INVALID_ARG), "not UTF-8")
        for size in [0, 4, PluginRuntime.minSyntaxSize - 1] { XCTAssertEqual(send([0x61], size: size), ZnStatus(ZN_ERR_INVALID_ARG), "\(size)") }
        var x = raw(ZN_DECO_STYLE, 2, 8)
        x.flags = UInt32(ZN_DECO_SYNTAX)
        XCTAssertEqual(self.send([x]), ZnStatus(ZN_ERR_INVALID_ARG), "no data")
        XCTAssertEqual(layer()?.first?.syntax, .init(code: code, language: "js"), "a refused layer changes nothing")

        // Without the flag, or not of a style, the pointer is not read.
        XCTAssertEqual(send([0xFF], flags: 0), ZnStatus(ZN_OK))
        XCTAssertNil(layer()?.first?.syntax)
        XCTAssertEqual(send([0xFF], ZN_DECO_HIDE), ZnStatus(ZN_OK))
        XCTAssertNil(layer()?.first?.syntax)
    }

    /// Many wide tables with a short row; the texts of their missing cells are ends of one text.
    func testMissingCellsShareTheirText() throws {
        let columns = 1000, tables = 72
        d = doc(String(repeating: "a", count: columns))
        let fill = Array((String(repeating: "  |", count: columns) + " ").utf8CString), bar = Array(" |".utf8CString)
        let aligns = [UInt32](repeating: 0, count: columns)
        try fill.withUnsafeBufferPointer { fill in
            try bar.withUnsafeBufferPointer { bar in
                let cells = (0..<2 * columns).map { i in
                    var c = ZnTableCell()
                    c.place = ZnRange(start: UInt32(min(i, columns)), len: 0)
                    c.range = c.place
                    guard i > columns else { return c }
                    let length = 3 * (i - columns - 1) + 1
                    c.flags = UInt32(ZN_TABLE_CELL_MISSING)
                    c.before = ZnStr(ptr: fill.baseAddress! + (3 * columns + 1 - length), len: length)
                    c.after = ZnStr(ptr: bar.baseAddress!, len: 2)
                    return c
                }
                try aligns.withUnsafeBytes { a in
                    try cells.withUnsafeBytes { c in
                        var table = ZnTable()
                        table.struct_size = UInt32(MemoryLayout<ZnTable>.size)
                        table.aligns = ZnArray(ptr: a.baseAddress, n: columns, elem_size: 4)
                        table.cells = ZnArray(ptr: c.baseAddress, n: cells.count, elem_size: MemoryLayout<ZnTableCell>.stride)
                        try withUnsafePointer(to: table) { p in
                            let list = (1...tables).map { id in
                                var x = raw(ZN_DECO_WIDGET, 0, columns, id: UInt64(id))
                                x.widget_kind = ZN_WIDGET_TABLE.rawValue
                                x.widget_data = UnsafeRawPointer(p)
                                return x
                            }
                            let before = try footprint()
                            XCTAssertEqual(send(list), ZnStatus(ZN_OK))
                            XCTAssertLessThan(try footprint() - before, 64)
                        }
                    }
                }
            }
        }
        let grids = try XCTUnwrap(layer()).compactMap(\.table)
        XCTAssertEqual(grids.count, tables)
        for i in [1, 2, 500, 999] {
            let missing = try XCTUnwrap(grids.last?.cells[columns + i].missing)
            XCTAssertEqual(missing.before, String(repeating: "  |", count: i - 1) + " ")
            XCTAssertEqual(missing.after, " |")
        }
    }

    /// Memory of this process, MB.
    private func footprint() throws -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        return Double(info.phys_footprint) / 1_048_576
    }

    func testOnlyOnTheMainThread() {
        let (host, plugin, doc) = (self.host, inst.handle, h)
        var answers: [ZnStatus] = []
        let done = expectation(description: "thread")
        Thread.detachNewThread {
            answers = [host.set_decorations!(plugin, doc, 1, 0, ZnArray()), host.clear_decorations!(plugin, doc, 0),
                       znstr("file.save") { host.run_host_command!(plugin, doc, 1, $0, nil) }]
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(answers, [ZnStatus](repeating: ZnStatus(ZN_ERR_WRONG_THREAD), count: 3))
    }

    // MARK: The cell with the cursor

    func testTableCursor() throws {
        XCTAssertTrue(znstr("decorations.widget.table.cursor") { host.has_capability!($0) })
        let smallest = 32
        func get(_ plugin: UInt64? = nil, _ doc: UInt64? = nil, size: Int = 32) -> (ZnStatus, [UInt64]) {
            // More room than any size here: what the host must not write stays as it was.
            let p = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
            defer { p.deallocate() }
            memset(p, 0xAB, 64)
            p.storeBytes(of: UInt32(size), as: UInt32.self)
            let code = host.table_cursor_get!(plugin ?? inst.handle, doc ?? h, p.assumingMemoryBound(to: ZnTableCursor.self))
            XCTAssertEqual((p + smallest).load(as: UInt32.self), 0xABAB_ABAB, "\(size)")
            let c = p.load(as: ZnTableCursor.self)
            return (code, code == ZnStatus(ZN_OK) ? [UInt64(c.struct_size), UInt64(c.row), UInt64(c.column), UInt64(c.rows), UInt64(c.columns), UInt64(c.reserved), c.deco_id] : [])
        }
        func set(_ plugin: UInt64? = nil, _ doc: UInt64? = nil) -> ZnStatus { host.table_cursor_set!(plugin ?? inst.handle, doc ?? h, 2, 3) }
        XCTAssertEqual(MemoryLayout<ZnTableCursor>.size, smallest)
        XCTAssertEqual(get().0, ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertEqual(set(), ZnStatus(ZN_OK), "the grid may come later")
        d.tableCursor = PluginTableCursor(table: .init(layer: .init(plugin: inst.id, layer: 4), id: 9), row: 1, column: 2, rows: 3, columns: 5)
        for size in [smallest, smallest + 24] {
            let (code, fields) = get(size: size)
            XCTAssertEqual(code, ZnStatus(ZN_OK))
            XCTAssertEqual(fields, [32, 1, 2, 3, 5, 0, 9])
        }
        for size in [0, 4, smallest - 1] { XCTAssertEqual(get(size: size).0, ZnStatus(ZN_ERR_INVALID_ARG), "\(size)") }
        XCTAssertEqual(host.table_cursor_get!(inst.handle, h, nil), ZnStatus(ZN_ERR_INVALID_ARG))
        XCTAssertEqual(set(), ZnStatus(ZN_OK))
        XCTAssertEqual(d.tableCursorsSet, [[2, 3], [2, 3]])

        // The table of another plugin.
        let (other, _) = try enableFixture(id: "dev.znotes.other")
        XCTAssertEqual(get(other.handle).0, ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertEqual(set(other.handle), ZnStatus(ZN_ERR_NOT_FOUND))

        let table = host, plugin = inst.handle, doc = h
        nonisolated(unsafe) var answers: [ZnStatus] = []
        let done = expectation(description: "thread")
        Thread.detachNewThread {
            var c = ZnTableCursor()
            c.struct_size = 32
            answers = [table.table_cursor_get!(plugin, doc, &c), table.table_cursor_set!(plugin, doc, 0, 0)]
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(answers, [ZnStatus](repeating: ZnStatus(ZN_ERR_WRONG_THREAD), count: 2))

        runtime.documentClosed(d)
        XCTAssertEqual([get(nil, doc).0, set(nil, doc)], [ZnStatus](repeating: ZnStatus(ZN_ERR_STALE), count: 2))
        XCTAssertEqual(d.tableCursorsSet.count, 2)
    }

    /// Layers go before DOC_DETACHED and `deinit`; a plugin that is not attached cannot leave one.
    func testLayersGoWithThePlugin() {
        XCTAssertEqual(send([raw(ZN_DECO_HIDE, 0, 2)]), ZnStatus(ZN_OK))
        var heard: [[String]] = []
        d.onRemoveDecorations = { [unowned self] _ in heard.append(log()) }
        runtime.documentClosed(d)
        XCTAssertEqual(d.layers.count, 0)
        XCTAssertEqual(heard, [[]])
        XCTAssertEqual(log(), ["ev\(ZN_EV_DOC_DETACHED.rawValue)"])

        ui.docs = []
        let other = doc("abc")
        d = other
        XCTAssertEqual(send([raw(ZN_DECO_HIDE, 0, 2)]), ZnStatus(ZN_OK))
        clearLog()
        var before: [String]?
        d.onRemoveDecorations = { [unowned self] _ in if before == nil { before = log() } }
        runtime.disable(inst.id)
        XCTAssertEqual(before, [])
        XCTAssertEqual(d.layers.count, 0)
        XCTAssertNotEqual(send([raw(ZN_DECO_HIDE, 0, 2)]), ZnStatus(ZN_OK))
    }

    func testUnattachedPluginIsRefused() throws {
        runtime.disable(inst.id)
        (inst, _) = try enableFixture(id: "dev.znotes.manual", activation: "\"manual\"")
        XCTAssertEqual(send([raw(ZN_DECO_HIDE, 0, 2)]), ZnStatus(ZN_ERR_STALE))
        XCTAssertNil(layer())
    }

    // MARK: Views of widgets

    func testViewIsMadeOnceAndReleasedOnce() {
        let id = DecorationStore.WidgetID(layer: .init(plugin: inst.id, layer: 0), id: 3)
        weak var weakView: AnyObject?
        autoreleasepool {
            var made: PluginWidgetView?
            runtime.makeWidgetView(id, in: d) { made = $0 }
            weakView = made?.view
            XCTAssertNotNil(weakView)
            var removed = 0
            for _ in 0..<2 { runtime.releaseWidgetView(made!) { _ in removed += 1 } }
            XCTAssertEqual(removed, 1)
            XCTAssertNil(made?.view)
        }
        XCTAssertEqual(log(), ["make3", "release"])
        XCTAssertNil(weakView, "the one reference of the plugin was taken over and let go")
        var answers: [Bool] = []
        runtime.makeWidgetView(.init(layer: id.layer, id: 404), in: d) { answers.append($0 == nil) }
        runtime.makeWidgetView(.init(layer: .init(plugin: "nobody", layer: 0), id: 3), in: d) { answers.append($0 == nil) }
        XCTAssertEqual(answers, [true, true])
    }

    /// An older plugin has no such functions.
    func testPluginWithoutWidgetFunctions() throws {
        runtime.disable(inst.id)
        let (short, _) = try enableFixture(id: "dev.znotes.short", defines: ["FIX_TABLE_short"])
        var answer: PluginWidgetView??
        runtime.makeWidgetView(.init(layer: .init(plugin: short.id, layer: 0), id: 3), in: d) { answer = $0 }
        XCTAssertEqual(answer.map { $0 == nil }, true)
    }

    // MARK: Commands of znotes

    private func run(_ id: String, _ target: (Int, Int)? = nil, revision: UInt64 = 1) -> ZnStatus {
        znstr(id) { s in
            guard let target else { return host.run_host_command!(inst.handle, h, revision, s, nil) }
            var r = ZnRange(start: UInt32(target.0), len: UInt32(target.1))
            return host.run_host_command!(inst.handle, h, revision, s, &r)
        }
    }

    func testCommandsReachTheEditor() {
        for id in ["list.checklist", "list.bulleted", "list.numbered"] { XCTAssertEqual(run(id, revision: 0), ZnStatus(ZN_OK), "no target: no revision") }
        XCTAssertEqual(run("list.toggle_done", (2, 3)), ZnStatus(ZN_OK))
        XCTAssertEqual(d.listCommands.map(\.command), [.toggle(.checklist), .toggle(.bulleted), .toggle(.numbered), .toggleDone])
        XCTAssertEqual(d.listCommands.map(\.target), [nil, nil, nil, NSRange(location: 2, length: 3)])
        XCTAssertEqual(run("list.toggle_done", (2, 3), revision: 0), ZnStatus(ZN_ERR_STALE_REV))
        XCTAssertEqual(run("list.toggle_done", (2, 300)), ZnStatus(ZN_ERR_OUT_OF_RANGE))
        XCTAssertEqual(run("no.such"), ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertEqual(d.listCommands.count, 4)
        XCTAssertEqual(log(), [], "nothing changed, nothing to tell")
    }

    func testSaveIsAnsweredOnce() throws {
        XCTAssertEqual(run("file.save"), ZnStatus(ZN_OK))
        XCTAssertEqual(run("file.save"), ZnStatus(ZN_OK))
        XCTAssertEqual(log(), [])
        let answers = try XCTUnwrap(d.saves)
        answers[1](false)
        answers[1](true)
        answers[0](true)
        let done = "ev\(ZN_EV_HOST_COMMAND_DONE.rawValue)"
        XCTAssertEqual(log(), [done, "file.save=0", done, "file.save=1"])
        d.saves = nil
        XCTAssertEqual(run("file.save"), ZnStatus(ZN_ERR_STALE), "the tab is in no window")
    }

    /// The question where to save is still open when the plugin goes.
    func testSaveAnsweredAfterThePluginIsOff() throws {
        XCTAssertEqual(run("file.save"), ZnStatus(ZN_OK))
        let read = Fixture.symbol("fixture_log", in: folder, as: LogFn.self)!
        runtime.disable(inst.id)
        try XCTUnwrap(d.saves?.first)(true)
        XCTAssertFalse(String(cString: read()).contains("file.save"))
    }
}
