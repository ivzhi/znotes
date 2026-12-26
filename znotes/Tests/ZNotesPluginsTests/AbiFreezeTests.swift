import Darwin
import XCTest
import ZNotesPluginABI
@testable import ZNotesPlugins

/// ABI v1 is frozen: plugins built with the header of its final revision (Tests/Fixtures/ZNTestPluginV1) keep working.
final class AbiFreezeTests: PluginTestCase {
    private let frozen = packageRoot.appendingPathComponent("Tests/Fixtures/ZNTestPluginV1")
    private let id = "dev.znotes.v1"
    private let text = "| a | b |\n|---|---|\n| 1 | 2 |"

    // MARK: A plugin of the final revision

    func testPluginBuiltWithTheFrozenHeader() throws {
        XCTAssertEqual(ZN_ABI_DRAFT_REVISION, 4, "the final revision does not change")
        try install(try Fixture.build(id: id, source: frozen.appendingPathComponent("plugin.c"), include: frozen, in: root))
        let inst = try runtime.enable(id)
        let d = doc(text, path: "/tmp/table.md")

        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "table"), ZnStatus(ZN_OK))
        let layer = try XCTUnwrap(d.layers[.init(plugin: id, layer: 3)])
        XCTAssertEqual(layer.map(\.kind), [.widget, .style])
        XCTAssertEqual(layer.first?.widgetHeight, 20)
        XCTAssertEqual(layer.first?.reveal, .inside(NSRange(location: 0, length: 1)))
        let table = try XCTUnwrap(layer.first?.table)
        XCTAssertEqual(table.alignments, [.none, .right])
        XCTAssertEqual(table.cells.map { d.pluginText.substring(with: $0.range) }, ["a", "b", "1", "2"])

        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "rest"), ZnStatus(ZN_OK))
        XCTAssertEqual(d.selection.ranges, [NSRange(location: 0, length: 1), NSRange(location: 2, length: 1)])
        XCTAssertEqual(runtime.toolbarItems(for: d).map(\.state), [2 << UInt32(ZN_TB_STATE_SELECTED_SHIFT)])
        XCTAssertEqual(d.listCommands.map(\.command), [.toggleDone])

        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "edit"), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "| a | b |\n|---|---|\n| 22 | 2 |")
        XCTAssertEqual(d.undoNames, ["Edit"])
        XCTAssertTrue(inst.alive)
    }

    /// What the plugin above does not call: the header only grows at the ends of its structs.
    func testHeaderOnlyAddsToTheFrozenOne() throws {
        let old = try Header(frozen.appendingPathComponent("znotes_plugin.h"))
        let new = try Header(packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include/znotes_plugin.h"))
        XCTAssertGreaterThan(old.structs.count, 15)
        XCTAssertGreaterThan(old.constants.count, 80)
        for (name, fields) in old.structs {
            let now = new.structs[name] ?? []
            if ["ZnStr", "ZnBuf", "ZnArray", "ZnRange", "ZnBlockRect"].contains(name) {
                XCTAssertEqual(now, fields, "\(name) never grows")
            } else {
                XCTAssertEqual(Array(now.prefix(fields.count)), fields, "\(name): fields are only added at the end")
            }
        }
        for (name, value) in old.constants { XCTAssertEqual(new.constants[name], value, name) }
    }

    /// The fields of the structs and the values of the constants, without comments and spacing.
    private struct Header {
        var structs: [String: [String]] = [:]
        var constants: [String: String] = [:]

        init(_ file: URL) throws {
            let text = try String(contentsOf: file, encoding: .utf8).replacing(#/(?s)/\*.*?\*//#, with: " ")
            for m in text.matches(of: #/(?s)typedef struct (\w+) \{(.*?)\} \w+;/#) {
                structs[String(m.1)] = m.2.split(separator: ";").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }
            }
            for m in text.matches(of: #/(ZN_\w+) = ([^,}]+)/#) { constants[String(m.1)] = m.2.trimmingCharacters(in: .whitespacesAndNewlines) }
            for m in text.matches(of: #/#define (ZN_\w+) (.+)/#) { constants[String(m.1)] = m.2.trimmingCharacters(in: .whitespaces) }
        }
    }

    // MARK: Drafts

    func testDraftsAreRefusedWithAClearError() throws {
        for draft in 1...3 {
            let id = "dev.znotes.draft\(draft)"
            try install(try Fixture.build(id: id, defines: ["FIX_DRAFT=\(draft)"], in: root))
            XCTAssertThrowsError(try runtime.enable(id)) { e in
                XCTAssertEqual(e as? PluginError, .draftRevisionMismatch(plugin: UInt32(draft), host: 4))
                let message = (e as? PluginError)?.message
                XCTAssertEqual(message?.text(in: .russian), "Плагин собран под черновую ревизию API \(draft), а нужна финальная, 4 — пересоберите плагин с новым SDK.")
                XCTAssertEqual(message?.text(in: .english), "The plugin is built for draft API revision \(draft), the final revision 4 is required — rebuild the plugin with the current SDK.")
            }
        }
    }

    // MARK: The smallest structs

    /// Runs `body` with `size` bytes that end where readable memory ends: one byte further is a crash.
    private func atTheEndOfMemory<R>(_ size: Int, _ body: (UnsafeMutableRawPointer) -> R) -> R {
        let page = Int(getpagesize())
        let base = mmap(nil, 2 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)!
        precondition(base != MAP_FAILED && mprotect(base + page, page, PROT_NONE) == 0)
        defer { munmap(base, 2 * page) }
        return body(base + page - size)
    }

    func testSmallestEdit() throws {
        let (inst, _) = try enableFixture()
        let d = doc("abc")
        let smallest = 24
        XCTAssertEqual(PluginRuntime.minEditSize, smallest)
        func apply(elementSize: Int) -> ZnStatus {
            "X".withCString { x in
                atTheEndOfMemory(elementSize) { p in
                    var e = ZnEdit(range: ZnRange(start: 0, len: 1), text: ZnStr(ptr: x, len: 1))
                    p.copyMemory(from: &e, byteCount: min(elementSize, MemoryLayout<ZnEdit>.size))
                    return znstr("Test") { host.apply_edits!(inst.handle, runtime.handle(for: d), d.pluginRevision, ZnArray(ptr: p, n: 1, elem_size: elementSize), $0) }
                }
            }
        }
        for size in [4, smallest - 8, smallest - 1] {
            XCTAssertEqual(apply(elementSize: size), ZnStatus(ZN_ERR_INVALID_ARG), "\(size)")
            XCTAssertEqual(d.text, "abc")
        }
        XCTAssertEqual(apply(elementSize: smallest), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "Xbc")
    }

    func testSmallestTable() throws {
        let (inst, _) = try enableFixture()
        let d = doc(text)
        let smallest = 56
        XCTAssertEqual(PluginRuntime.minTableSize, smallest)
        let aligns: [UInt32] = [0, 0]
        let cells = [UInt32(1), 5, 21, 25].map { start in
            var c = ZnTableCell()
            c.place = ZnRange(start: start, len: 3)
            c.range = ZnRange(start: start + 1, len: 1)
            return c
        }
        func set(size: Int) -> ZnStatus {
            aligns.withUnsafeBytes { a in
                cells.withUnsafeBytes { c in
                    atTheEndOfMemory(size) { p in
                        var t = ZnTable()
                        t.struct_size = UInt32(size)
                        t.aligns = ZnArray(ptr: a.baseAddress, n: 2, elem_size: 4)
                        t.cells = ZnArray(ptr: c.baseAddress, n: 4, elem_size: MemoryLayout<ZnTableCell>.stride)
                        p.copyMemory(from: &t, byteCount: min(size, MemoryLayout<ZnTable>.size))
                        var x = ZnDecoration()
                        x.kind = ZN_DECO_WIDGET.rawValue
                        x.range = ZnRange(start: 0, len: UInt32(d.pluginText.length))
                        x.widget_kind = ZN_WIDGET_TABLE.rawValue
                        x.widget_data = UnsafeRawPointer(p)
                        return withUnsafePointer(to: x) {
                            host.set_decorations!(inst.handle, runtime.handle(for: d), d.pluginRevision, 0, ZnArray(ptr: $0, n: 1, elem_size: MemoryLayout<ZnDecoration>.stride))
                        }
                    }
                }
            }
        }
        for size in [4, smallest - 16, smallest - 1] {
            XCTAssertEqual(set(size: size), ZnStatus(ZN_ERR_INVALID_ARG), "\(size)")
            XCTAssertTrue(d.layers.isEmpty)
        }
        XCTAssertEqual(set(size: smallest), ZnStatus(ZN_OK))
        XCTAssertEqual(d.layers.values.first?.first?.table?.cells.count, 4)
    }

    /// The path is the last field of v1: a plugin that has room for it gets it.
    func testSmallestDocInfoWithAPath() throws {
        let (inst, _) = try enableFixture()
        let d = doc("abc", path: "/tmp/a.md")
        let size = MemoryLayout<ZnDocInfo>.offset(of: \.path)! + MemoryLayout<ZnBuf>.size
        atTheEndOfMemory(size) { p in
            p.storeBytes(of: UInt32(size), as: UInt32.self)
            let out = p.assumingMemoryBound(to: ZnDocInfo.self)
            XCTAssertEqual(host.doc_info!(inst.handle, runtime.handle(for: d), out), ZnStatus(ZN_OK))
            XCTAssertEqual(out.pointee.path.len, 9)
            host.buf_free!(out.pointee.path.ptr)
        }
    }
}
