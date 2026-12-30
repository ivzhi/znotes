// ZNotesPluginKit: a thin Swift layer over the C ABI (znotes_plugin.h) for plugins written in Swift.
//
// A plugin is a SwiftPM `.dynamic` library. It implements `ZNotesPlugin` and exports the three C symbols
// with `@_cdecl` (Swift cannot generate them from a library):
//
//     @_cdecl("znotes_plugin_abi_version") public func abiVersion() -> UInt32 { ZNotesPluginKit.abiVersion }
//     @_cdecl("znotes_plugin_abi_draft_revision") public func abiDraft() -> UInt32 { ZNotesPluginKit.abiDraftRevision }
//     @_cdecl("znotes_plugin_entry_v1")
//     public func entry(_ host: UnsafePointer<ZnHostApiV1>?, _ out: UnsafeMutablePointer<ZnPluginApiV1>?) -> ZnStatus {
//         ZNotesPluginKit.entry(MyPlugin.self, host, out)
//     }
//
// Swift has no panic recovery: a trap (force unwrap, index out of range) crashes znotes. Return errors instead.
// See docs/plugins/swift.md.

import AppKit
@_exported import ZNotesPluginABI

public enum ZNotesPluginKit {
    public static let abiVersion = UInt32(ZN_ABI_VERSION)
    public static let abiDraftRevision = UInt32(ZN_ABI_DRAFT_REVISION)

    /// Body of `znotes_plugin_entry_v1`.
    public static func entry<P: ZNotesPlugin>(_ type: P.Type, _ host: UnsafePointer<ZnHostApiV1>?,
                                              _ out: UnsafeMutablePointer<ZnPluginApiV1>?) -> ZnStatus {
        guard let host, let out else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        guard host.pointee.api_version == abiVersion, host.pointee.draft_revision == abiDraftRevision else {
            return ZnStatus(ZN_ERR_UNSUPPORTED)
        }
        let ctx = Context<P>(api: host)
        var table = ZnPluginApiV1()
        table.struct_size = UInt32(MemoryLayout<ZnPluginApiV1>.size)
        table.ctx = Unmanaged.passRetained(ctx as ContextBase).toOpaque()
        // C function pointers cannot capture the generic parameter: dispatch through the non-generic base class.
        table.`init` = { ctx, me in ContextBase.from(ctx).start(me) }
        table.`deinit` = { ctx in
            guard let ctx else { return }
            let c = Unmanaged<ContextBase>.fromOpaque(ctx)
            c.takeUnretainedValue().stop()
            c.release()
        }
        table.on_event = { ctx, ev in
            guard let ev else { return ZnStatus(ZN_ERR_INVALID_ARG) }
            return ContextBase.from(ctx).event(ev.pointee)
        }
        table.on_command = { ctx, id, doc in ContextBase.from(ctx).command(id, doc) }
        table.create_widget_view = { ctx, doc, id in
            ContextBase.from(ctx).widgetView(doc, id).map { Unmanaged.passRetained($0).toOpaque() }
        }
        table.will_release_widget_view = { ctx, view in
            guard let view else { return }
            ContextBase.from(ctx).willRelease(Unmanaged<NSView>.fromOpaque(view).takeUnretainedValue())
        }
        // Write at most the host's capacity.
        let cap = min(Int(out.pointee.struct_size), MemoryLayout<ZnPluginApiV1>.size)
        withUnsafeBytes(of: &table) { src in
            UnsafeMutableRawPointer(out).copyMemory(from: src.baseAddress!, byteCount: cap)
        }
        if cap >= 4 { out.pointee.struct_size = UInt32(MemoryLayout<ZnPluginApiV1>.size) }
        return ZnStatus(ZN_OK)
    }
}

// MARK: Errors

/// An ABI status code. Host errors are -1…-99; `.plugin` is the plugin's handled failure (stays enabled).
public struct ZNotesError: Error, Equatable, Hashable, CustomStringConvertible {
    public let code: ZnStatus
    public init(_ code: ZnStatus) { self.code = code }

    public static let invalidArgument = ZNotesError(ZnStatus(ZN_ERR_INVALID_ARG))
    public static let outOfRange = ZNotesError(ZnStatus(ZN_ERR_OUT_OF_RANGE))
    public static let stale = ZNotesError(ZnStatus(ZN_ERR_STALE))
    public static let staleRevision = ZNotesError(ZnStatus(ZN_ERR_STALE_REV))
    /// A live panel (or command) with this id exists already.
    public static let conflict = ZNotesError(ZnStatus(ZN_ERR_CONFLICT))
    public static let unsupported = ZNotesError(ZnStatus(ZN_ERR_UNSUPPORTED))
    public static let notFound = ZNotesError(ZnStatus(ZN_ERR_NOT_FOUND))
    /// "Nothing to do": the plugin stays enabled.
    public static let plugin = ZNotesError(ZnStatus(ZN_ERR_PLUGIN))

    public var description: String { "znotes error \(code)" }

    static func check(_ rc: ZnStatus) throws { if rc != ZnStatus(ZN_OK) { throw ZNotesError(rc) } }
}

// MARK: Plugin protocol

public protocol ZNotesPlugin: AnyObject {
    /// A new instance per `init` (enabling again creates a fresh one). Throwing refuses to start.
    init(host: ZNotesHost) throws
    func onCommand(_ id: String, doc: ZNotesDoc?) throws
    func onEvent(_ event: ZNotesEvent) throws
    /// The view of a `.custom` widget that came on the screen; `id` is that of its decoration. nil: its place stays empty.
    /// The view lives while the widget with this id stays in its layer, also from one layer to the next.
    func makeWidgetView(id: UInt64, doc: ZNotesDoc) -> NSView?
    /// znotes is about to let a view of `makeWidgetView` go: drop what still refers to it.
    func willReleaseWidgetView(_ view: NSView)
    /// When the plugin is disabled (manager, uninstall, reportError, unexpected code). Not on quit: see `.appWillTerminate`.
    func deinitialize()
}

public extension ZNotesPlugin {
    func onEvent(_ event: ZNotesEvent) throws {}
    func makeWidgetView(id: UInt64, doc: ZNotesDoc) -> NSView? { nil }
    func willReleaseWidgetView(_ view: NSView) {}
    func deinitialize() {}
}

class ContextBase {
    static func from(_ p: UnsafeMutableRawPointer?) -> ContextBase { Unmanaged<ContextBase>.fromOpaque(p!).takeUnretainedValue() }
    func start(_ me: ZnPlugin) -> ZnStatus { ZnStatus(ZN_ERR_UNSUPPORTED) }
    func stop() {}
    func event(_ e: ZnEvent) -> ZnStatus { ZnStatus(ZN_OK) }
    func command(_ id: ZnStr, _ doc: ZnDoc) -> ZnStatus { ZnStatus(ZN_ERR_PLUGIN) }
    func widgetView(_ doc: ZnDoc, _ id: UInt64) -> NSView? { nil }
    func willRelease(_ view: NSView) {}
}

final class Context<P: ZNotesPlugin>: ContextBase {
    let api: UnsafePointer<ZnHostApiV1>
    var host: ZNotesHost?
    var plugin: P?

    init(api: UnsafePointer<ZnHostApiV1>) { self.api = api }

    static func status(_ body: () throws -> Void) -> ZnStatus {
        do { try body(); return ZnStatus(ZN_OK) } catch let e as ZNotesError { return e.code } catch {
            return ZnStatus(ZN_ERR_PLUGIN)
        }
    }

    override func start(_ me: ZnPlugin) -> ZnStatus {
        let h = ZNotesHost(api: api, me: me)
        host = h
        return Self.status { plugin = try P(host: h) }
    }

    override func stop() {
        plugin?.deinitialize()
        plugin = nil
    }

    override func event(_ e: ZnEvent) -> ZnStatus {
        guard let host, let plugin else { return ZnStatus(ZN_OK) }
        return Self.status { try plugin.onEvent(ZNotesEvent(e, host: host)) }
    }

    override func command(_ id: ZnStr, _ doc: ZnDoc) -> ZnStatus {
        guard let host, let plugin else { return ZnStatus(ZN_ERR_PLUGIN) }
        return Self.status { try plugin.onCommand(string(id), doc: doc == 0 ? nil : ZNotesDoc(host: host, handle: doc)) }
    }

    override func widgetView(_ doc: ZnDoc, _ id: UInt64) -> NSView? {
        guard let host else { return nil }
        return plugin?.makeWidgetView(id: id, doc: ZNotesDoc(host: host, handle: doc))
    }

    override func willRelease(_ view: NSView) { plugin?.willReleaseWidgetView(view) }
}

// MARK: Strings

func string(_ s: ZnStr) -> String {
    guard let p = s.ptr, s.len > 0 else { return "" }
    return String(decoding: UnsafeRawBufferPointer(start: p, count: s.len), as: UTF8.self)
}

extension String {
    func replacingUnderscores() -> String { String(map { $0 == "_" ? "-" : $0 }) }
}

/// Calls `body` with a borrowed ZnStr of `s`.
func withZnStr<R>(_ s: String, _ body: (ZnStr) throws -> R) rethrows -> R {
    var s = s
    return try s.withUTF8 { b in
        try body(ZnStr(ptr: UnsafeRawPointer(b.baseAddress)?.assumingMemoryBound(to: CChar.self), len: b.count))
    }
}

/// Keeps UTF-8 copies of several strings alive for one call.
final class StringPool {
    private var buffers: [UnsafeMutableBufferPointer<UInt8>] = []
    func str(_ s: String) -> ZnStr {
        let bytes = Array(s.utf8)
        let b = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(1, bytes.count))
        _ = b.initialize(from: bytes)
        buffers.append(b)
        return ZnStr(ptr: UnsafeRawPointer(b.baseAddress)?.assumingMemoryBound(to: CChar.self), len: bytes.count)
    }
    deinit { buffers.forEach { $0.deallocate() } }
}

// MARK: Host

/// The host and this plugin instance.
public struct ZNotesHost {
    let api: UnsafePointer<ZnHostApiV1>
    public let me: ZnPlugin

    /// An older znotes has a shorter table: the functions it does not have are nil.
    var table: ZnHostApiV1 {
        var t = ZnHostApiV1()
        let size = Int(UnsafeRawPointer(api).load(as: UInt32.self))
        withUnsafeMutableBytes(of: &t) { $0.copyMemory(from: UnsafeRawBufferPointer(start: api, count: min(size, $0.count))) }
        return t
    }

    func take(_ b: ZnBuf) -> [UInt8] {
        guard let p = b.ptr else { return [] }
        let a = Array(UnsafeBufferPointer(start: p, count: b.len))
        table.buf_free(p)
        return a
    }

    func takeString(_ b: ZnBuf) -> String { String(decoding: take(b), as: UTF8.self) }

    public func log(_ message: String, level: ZnLogLevel = ZN_LOG_INFO) {
        withZnStr(message) { table.log(me, level.rawValue, $0) }
    }

    /// Disables the plugin after the current call and shows `message`.
    public func reportError(_ message: String) { withZnStr(message) { table.report_error(me, $0) } }

    /// Whether this znotes implements an optional capability, e.g. `panels.cover`.
    public func hasCapability(_ name: String) -> Bool { withZnStr(name) { table.has_capability?($0) ?? false } }

    public func activeDoc() throws -> ZNotesDoc? {
        var d: ZnDoc = 0
        try ZNotesError.check(table.active_doc(me, &d))
        return d == 0 ? nil : ZNotesDoc(host: self, handle: d)
    }

    // MARK: Languages

    /// The language of the interface: `ru`, `en`, `es`, `pt-BR`… It does not change while znotes runs.
    public var language: String { (try? settingString("host.language")) ?? "en" }

    /// The translation of a built-in plugin's text from the active language plugin; nil: there is none, or this plugin
    /// is not built into znotes. `text(_:)` asks for it itself.
    public func translate(_ en: String) -> String? {
        guard let translate = table.translate else { return nil }
        var b = ZnBuf()
        guard withZnStr(en, { translate(me, $0, &b) }) == ZnStatus(ZN_OK) else { return nil }
        return takeString(b)
    }

    /// Chooses the text to show: `host.text(["en": "Split", "ru": "Сплит", "es": "Dividir"])`.
    /// The order: the active language plugin (built-in plugins only), this very language, the language without its
    /// region, English, the first text given.
    public func text(_ texts: KeyValuePairs<String, String>) -> String {
        if let en = Self.find("en", in: texts), let t = translate(en) { return t }
        return Self.choose(texts, language: language)
    }

    static func choose(_ texts: KeyValuePairs<String, String>, language: String) -> String {
        var tag = language.replacingUnderscores()
        while true {
            if let t = find(tag, in: texts) { return t }
            guard let cut = tag.lastIndex(of: "-") else { break }
            tag = String(tag[..<cut])
        }
        return find("en", in: texts) ?? texts.first { !$0.value.isEmpty }?.value ?? ""
    }

    private static func find(_ tag: String, in texts: KeyValuePairs<String, String>) -> String? {
        let tag = tag.lowercased()
        return texts.first { !$0.value.isEmpty && $0.key.replacingUnderscores().lowercased() == tag }?.value
    }

    // MARK: Commands and toolbar

    /// A command whose title is already in the language of the interface (see `text(_:)`).
    /// `anyTab`: it also works in tabs the plugin is not attached to. Running it there attaches the plugin until the tab
    /// closes: `.docAttached`, then `onCommand`. An older znotes throws `.unsupported`; ask `hasCapability("commands.any_tab")`.
    public func registerCommand(id: String, title: String, shortcut: String? = nil, anyTab: Bool = false) throws {
        try registerCommand(id: id, titleRu: "", titleEn: title, shortcut: shortcut, anyTab: anyTab)
    }

    /// A command with a Russian and an English title; in other languages the English one is shown.
    public func registerCommand(id: String, titleRu: String, titleEn: String = "", shortcut: String? = nil, anyTab: Bool = false) throws {
        if anyTab, !hasCapability("commands.any_tab") { throw ZNotesError.unsupported }
        let pool = StringPool()
        var d = ZnCommandDesc()
        d.struct_size = UInt32(MemoryLayout<ZnCommandDesc>.size)
        d.flags = anyTab ? UInt32(ZN_CMD_ANY_TAB) : 0
        d.id = pool.str(id)
        d.title_ru = pool.str(titleRu)
        d.title_en = pool.str(titleEn)
        d.shortcut = pool.str(shortcut ?? "")
        try withExtendedLifetime(pool) { try ZNotesError.check(table.register_command(me, &d)) }
    }

    public struct ToolbarButton {
        public var id, title, symbol, command: String
        public init(id: String, title: String, symbol: String = "", command: String) {
            self.id = id; self.title = title; self.symbol = symbol; self.command = command
        }
    }

    /// Replaces this plugin's toolbar buttons (for every attached tab when `doc` is nil).
    public func setToolbar(_ buttons: [ToolbarButton], doc: ZNotesDoc? = nil) throws {
        let pool = StringPool()
        let items = buttons.map { b -> ZnToolbarItem in
            var i = ZnToolbarItem()
            i.kind = ZN_TB_BUTTON.rawValue
            i.id = pool.str(b.id)
            i.title = pool.str(b.title)
            i.symbol = pool.str(b.symbol)
            i.command_id = pool.str(b.command)
            return i
        }
        try withExtendedLifetime(pool) {
            try items.withUnsafeBufferPointer { p in
                let arr = ZnArray(ptr: UnsafeRawPointer(p.baseAddress), n: p.count, elem_size: MemoryLayout<ZnToolbarItem>.stride)
                try ZNotesError.check(table.set_toolbar(me, doc?.handle ?? 0, arr))
            }
        }
    }

    /// Sets the state of a toolbar item: it replaces the whole state. `selected` is the chosen option of a dropdown;
    /// without one the button has its title.
    public func setToolbarItemState(id: String, on: Bool = false, disabled: Bool = false, selected: UInt16? = nil,
                                    doc: ZNotesDoc? = nil) throws {
        let state = Self.toolbarState(on: on, disabled: disabled, selected: selected)
        try withZnStr(id) { try ZNotesError.check(table.set_toolbar_item_state(me, doc?.handle ?? 0, $0, state)) }
    }

    static func toolbarState(on: Bool, disabled: Bool, selected: UInt16?) -> UInt32 {
        // 0 = nothing is chosen; `UInt16.max` has no index + 1 in the 16 bits and counts as the option before it.
        let chosen = selected.map { UInt32(min($0, UInt16.max - 1)) + 1 } ?? 0
        return (on ? UInt32(ZN_TB_STATE_ON) : 0) | (disabled ? UInt32(ZN_TB_STATE_DISABLED) : 0)
            | chosen << UInt32(ZN_TB_STATE_SELECTED_SHIFT)
    }

    public func settingBool(_ key: String) throws -> Bool {
        var v = false
        try withZnStr(key) { try ZNotesError.check(table.setting_bool(me, $0, &v)) }
        return v
    }

    public func settingString(_ key: String) throws -> String {
        var b = ZnBuf()
        try withZnStr(key) { try ZNotesError.check(table.setting_string(me, $0, &b)) }
        return takeString(b)
    }
}

// MARK: Documents

public struct ZNotesRange: Equatable, Hashable {
    public var start: UInt32
    public var length: UInt32
    public init(start: UInt32, length: UInt32) { self.start = start; self.length = length }
    var raw: ZnRange { ZnRange(start: start, len: length) }
}

public struct ZNotesDoc: Equatable, Hashable {
    let host: ZNotesHost
    public let handle: ZnDoc

    public static func == (a: Self, b: Self) -> Bool { a.handle == b.handle }
    public func hash(into h: inout Hasher) { h.combine(handle) }

    public struct Info { public var length: UInt32; public var revision: UInt64; public var dirty: Bool; public var path: String? }

    public func info() throws -> Info {
        var i = ZnDocInfo()
        i.struct_size = UInt32(MemoryLayout<ZnDocInfo>.size)
        try ZNotesError.check(host.table.doc_info(host.me, handle, &i))
        let path = host.takeString(i.path)
        return Info(length: i.length, revision: i.rev, dirty: i.dirty, path: i.has_path ? path : nil)
    }

    public func text(_ range: ZNotesRange) throws -> String {
        var b = ZnBuf()
        try ZNotesError.check(host.table.doc_text(host.me, handle, range.raw, &b))
        return host.takeString(b)
    }

    /// Every range of the selection (multi and block selections: one per piece).
    public func selectionRanges() throws -> [ZNotesRange] {
        var s = ZnSelection()
        s.struct_size = UInt32(MemoryLayout<ZnSelection>.size)
        try ZNotesError.check(host.table.get_selection(host.me, handle, &s))
        defer { if let p = s.ranges.ptr { host.table.buf_free(UnsafeMutableRawPointer(mutating: p)) } }
        guard let p = s.ranges.ptr else { return [] }
        let stride = s.ranges.elem_size == 0 ? MemoryLayout<ZnRange>.stride : s.ranges.elem_size
        return (0..<s.ranges.n).map { i in
            let r = p.advanced(by: i * stride).loadUnaligned(as: ZnRange.self)
            return ZNotesRange(start: r.start, length: r.len)
        }
    }

    /// Atomic edits relative to `baseRevision`, one Undo step.
    public func applyEdits(_ edits: [(ZNotesRange, String)], baseRevision: UInt64, undoName: String) throws {
        let pool = StringPool()
        let raw = edits.map { ZnEdit(range: $0.0.raw, text: pool.str($0.1)) }
        try withExtendedLifetime(pool) {
            try raw.withUnsafeBufferPointer { p in
                let arr = ZnArray(ptr: UnsafeRawPointer(p.baseAddress), n: p.count, elem_size: MemoryLayout<ZnEdit>.stride)
                try withZnStr(undoName) { try ZNotesError.check(host.table.apply_edits(host.me, handle, baseRevision, arr, $0)) }
            }
        }
    }
}

// MARK: Decorations

/// The grid of `ZNotesDecoration.Widget.table`.
public struct ZNotesTable: Equatable {
    public struct Cell: Equatable {
        /// Everything between the separators, with the spaces around the text.
        public var place: ZNotesRange
        /// The text without spaces and tabs around it, or where to type it.
        public var range: ZNotesRange
        /// The row is too short and has no such cell: what the first typed text needs around it.
        public var missing: Missing?

        public init(place: ZNotesRange, range: ZNotesRange, missing: Missing? = nil) {
            self.place = place
            self.range = range
            self.missing = missing
        }
    }

    public struct Missing: Equatable {
        public var before: String
        public var after: String

        public init(before: String, after: String) {
            self.before = before
            self.after = after
        }
    }

    /// One for every column.
    public var aligns: [ZnTableAlign]
    /// Row by row, the header first; every row has a cell for every column.
    public var cells: [Cell]

    public init(aligns: [ZnTableAlign], cells: [Cell]) {
        self.aligns = aligns
        self.cells = cells
    }
}

/// A table in the types of the ABI, with everything it points to.
final class RawTable {
    let table = UnsafeMutablePointer<ZnTable>.allocate(capacity: 1)
    private let aligns: UnsafeMutableBufferPointer<UInt32>
    private let cells: UnsafeMutableBufferPointer<ZnTableCell>
    private var texts: [UnsafeMutableBufferPointer<UInt8>] = []

    init(_ t: ZNotesTable) {
        aligns = .allocate(capacity: t.aligns.count)
        _ = aligns.initialize(from: t.aligns.map(\.rawValue))
        cells = .allocate(capacity: t.cells.count)
        var raw: [ZnTableCell] = []
        for c in t.cells {
            var r = ZnTableCell()
            r.place = c.place.raw
            r.range = c.range.raw
            if let m = c.missing {
                r.flags = UInt32(ZN_TABLE_CELL_MISSING)
                r.before = str(m.before)
                r.after = str(m.after)
            }
            raw.append(r)
        }
        _ = cells.initialize(from: raw)
        table.initialize(to: ZnTable(
            struct_size: UInt32(MemoryLayout<ZnTable>.size), reserved: 0,
            aligns: ZnArray(ptr: UnsafeRawPointer(aligns.baseAddress), n: aligns.count, elem_size: MemoryLayout<UInt32>.stride),
            cells: ZnArray(ptr: UnsafeRawPointer(cells.baseAddress), n: cells.count, elem_size: MemoryLayout<ZnTableCell>.stride)))
    }

    private func str(_ s: String) -> ZnStr {
        let text = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: s.utf8.count)
        _ = text.initialize(from: s.utf8)
        texts.append(text)
        return ZnStr(ptr: UnsafeRawPointer(text.baseAddress)?.assumingMemoryBound(to: CChar.self), len: text.count)
    }

    deinit {
        table.deallocate()
        aligns.deallocate()
        cells.deallocate()
        texts.forEach { $0.deallocate() }
    }
}

/// The same for the text of a widget.
final class RawWidgetText {
    let data = UnsafeMutablePointer<ZnWidgetText>.allocate(capacity: 1)
    private let text: UnsafeMutableBufferPointer<UInt8>

    init(_ s: String) {
        text = .allocate(capacity: s.utf8.count)
        _ = text.initialize(from: s.utf8)
        data.initialize(to: ZnWidgetText(struct_size: UInt32(MemoryLayout<ZnWidgetText>.size), reserved: 0, text: ZnStr(
            ptr: UnsafeRawPointer(text.baseAddress)?.assumingMemoryBound(to: CChar.self), len: text.count)))
    }

    deinit {
        data.deallocate()
        text.deallocate()
    }
}

/// The room the lines of a block take, in sizes of the font of the tab (`ZnLayout` tells more). Ask for the capability
/// `decorations.layout`: an older znotes shows the block without it.
public struct ZNotesLayout: Equatable {
    /// The least height of a row.
    public var lineHeight: Float = 0
    /// The exact height of a line with nothing to see.
    public var emptyHeight: Float = 0
    /// Above the first line.
    public var spaceBefore: Float = 0
    /// From the edge of the background or from the bar to the text.
    public var padX: Float = 0, padY: Float = 0
    /// In points.
    public var cornerRadius: Float = 0
    /// Of a line under the last row.
    public var rule = ZN_COLOR_NONE
    public var ruleGap: Float = 0
    /// In points, 0 = 1. Also of a `rule` widget in the block.
    public var ruleWidth: Float = 0
    /// On the left, outside of the background and the bar. This and `hang`: the capability `decorations.layout.hang`.
    public var indent: Float = 0
    /// So many first UTF-16 units of the line where the block starts stand to the left of its text: the marks and the spaces
    /// of a list item, counted from the start of that line.
    public var hang: UInt32 = 0

    public init() {}

    var raw: ZnLayout {
        ZnLayout(struct_size: UInt32(MemoryLayout<ZnLayout>.size), rule_token: rule.rawValue, line_height: lineHeight, empty_height: emptyHeight,
                 space_before: spaceBefore, pad_x: padX, pad_y: padY, corner_radius: cornerRadius, rule_gap: ruleGap, rule_width: ruleWidth,
                 indent: indent, hang: hang)
    }
}

/// Code for znotes to color as it does files in this language. Ask for the capability `decorations.syntax`: an older znotes
/// shows the style without it.
public struct ZNotesSyntax: Equatable {
    /// Inside the range of the decoration, without the fences.
    public var code: ZNotesRange
    /// As the author wrote it. One znotes does not know is no error: the code has one color.
    public var language: String

    public init(code: ZNotesRange, language: String) {
        self.code = code
        self.language = language
    }
}

/// `ZNotesSyntax` in the types of the ABI, with the text it points to.
final class RawSyntax {
    let data = UnsafeMutablePointer<ZnSyntax>.allocate(capacity: 1)
    private let language: UnsafeMutableBufferPointer<UInt8>

    init(_ s: ZNotesSyntax) {
        language = .allocate(capacity: s.language.utf8.count)
        _ = language.initialize(from: s.language.utf8)
        data.initialize(to: ZnSyntax(struct_size: UInt32(MemoryLayout<ZnSyntax>.size), reserved: 0, code: s.code.raw, language: ZnStr(
            ptr: UnsafeRawPointer(language.baseAddress)?.assumingMemoryBound(to: CChar.self), len: language.count)))
    }

    deinit {
        data.deallocate()
        language.deallocate()
    }
}

/// How a part of the text looks in the editor, see `ZNotesDoc.setDecorations`. The text itself does not change.
public struct ZNotesDecoration: Equatable {
    /// When what is hidden shows its source.
    public enum Reveal: Equatable {
        case never
        /// The cursor is on a line of the decoration.
        case onCaretLine
        /// The cursor is in this range, its ends included. An empty range is the same as `onCaretLine`.
        case inside(ZNotesRange)
    }

    public enum Widget: Equatable {
        /// A click gives `ZNotesEvent.widget` with the state it would get: 1 checked, 0 not. The plugin changes the text.
        case checkbox(checked: Bool)
        case rule
        /// A view of the plugin, see `ZNotesPlugin.makeWidgetView`.
        case custom
        /// The same view, but it does not go where the source is shown: it stands under the last line of the source. Ask for
        /// the capability `decorations.widget.below`: an older znotes takes it for a `custom`. With `Reveal.never` nothing
        /// hides the source, and the view is always under it.
        case customBelow
        /// A grid with cells to edit; ask for the capability `decorations.widget.table`. The range of the decoration is the
        /// lines of the table without the last line break. `ZNotesEvent.widget` asks for a change of its rows with a
        /// `ZnTableAction`.
        case table(ZNotesTable)
        /// A short text in the font of the line, up to `ZN_WIDGET_TEXT_MAX` bytes in one line; ask for the capability
        /// `decorations.widget.text`. `flags`: `ZN_STYLE_BOLD`, `ITALIC`, `MONO`, `STRIKE`, `UNDERLINE`.
        case text(String, flags: UInt32 = 0, foreground: ZnColorToken = ZN_COLOR_NONE)
    }

    public enum Kind: Equatable {
        /// `flags`: `ZN_STYLE_*`. `fontScale` 0 = 1. For `ZN_STYLE_SUPERSCRIPT` and `ZN_STYLE_SUBSCRIPT` ask for the capability
        /// `decorations.style.script`, for `ZN_STYLE_SEMIBOLD` for `decorations.layout`.
        case style(flags: UInt32, fontScale: Float = 0, foreground: ZnColorToken = ZN_COLOR_NONE,
                   background: ZnColorToken = ZN_COLOR_NONE)
        case hide(Reveal)
        /// Whole lines. Nested blocks give several bars.
        case block(background: ZnColorToken = ZN_COLOR_NONE, bar: ZnColorToken = ZN_COLOR_NONE)
        /// Stands in place of its range, also of several lines. `width` is a hint for `custom`, `height` 0 = one line.
        case widget(Widget, reveal: Reveal = .never, width: Float = 0, height: Float = 0)
    }

    /// Unique within the layer; a widget that keeps its id keeps its view.
    public var id: UInt64
    public var range: ZNotesRange
    public var kind: Kind

    /// A block or a widget may be wider than the column of text (`ZNotesDoc.setTextColumn`). An older znotes ignores it.
    public var isWide = false
    /// Of a block.
    public var layout: ZNotesLayout?
    /// Of a style.
    public var syntax: ZNotesSyntax?

    public init(id: UInt64, range: ZNotesRange, kind: Kind) {
        self.id = id
        self.range = range
        self.kind = kind
    }

    /// `widget_data` is empty: see `RawTable`, `RawWidgetText`, `RawSyntax` and `setDecorations`.
    var raw: ZnDecoration {
        var d = ZnDecoration()
        d.deco_id = id
        d.range = range.raw
        var reveal = Reveal.never
        switch kind {
        case let .style(flags, fontScale, foreground, background):
            d.kind = ZN_DECO_STYLE.rawValue
            d.style_flags = flags
            d.font_scale = fontScale
            d.fg_token = foreground.rawValue
            d.bg_token = background.rawValue
        case let .hide(r):
            d.kind = ZN_DECO_HIDE.rawValue
            reveal = r
        case let .block(background, bar):
            d.kind = ZN_DECO_BLOCK.rawValue
            d.bg_token = background.rawValue
            d.bar_token = bar.rawValue
        case let .widget(widget, r, width, height):
            d.kind = ZN_DECO_WIDGET.rawValue
            d.widget_width = width
            d.widget_height = height
            reveal = r
            switch widget {
            case let .checkbox(checked):
                d.widget_kind = ZN_WIDGET_CHECKBOX.rawValue
                d.widget_flags = checked ? UInt32(ZN_WIDGET_CHECKED) : 0
            case .rule: d.widget_kind = ZN_WIDGET_HRULE.rawValue
            case .custom: d.widget_kind = ZN_WIDGET_CUSTOM.rawValue
            case .customBelow:
                d.widget_kind = ZN_WIDGET_CUSTOM.rawValue
                d.widget_flags = UInt32(ZN_WIDGET_BELOW)
            case .table: d.widget_kind = ZN_WIDGET_TABLE.rawValue
            case let .text(_, flags, foreground):
                d.widget_kind = ZN_WIDGET_TEXT.rawValue
                d.style_flags = flags
                d.fg_token = foreground.rawValue
            }
        }
        switch reveal {
        case .never: break
        case .onCaretLine: d.flags = UInt32(ZN_DECO_REVEAL_ON_CARET_LINE)
        case let .inside(r):
            // The flag too: an empty range then means the line of the decoration.
            d.flags = UInt32(ZN_DECO_REVEAL_ON_CARET_LINE)
            d.reveal_range = r.raw
        }
        if isWide { d.flags |= UInt32(ZN_DECO_WIDE) }
        if layout != nil, d.kind == ZN_DECO_BLOCK.rawValue { d.flags |= UInt32(ZN_DECO_LAYOUT) }
        if syntax != nil, d.kind == ZN_DECO_STYLE.rawValue { d.flags |= UInt32(ZN_DECO_SYNTAX) }
        return d
    }
}

/// The cell of a table that has the cursor on the screen.
public struct ZNotesTableCursor: Equatable {
    /// From 0; row 0 is the header.
    public var row: Int, column: Int
    /// Of the grid on the screen, the header included.
    public var rows: Int, columns: Int
    /// `ZNotesDecoration.id` of the table.
    public var id: UInt64
}

// MARK: Commands of znotes

/// A command of znotes a plugin can run with `ZNotesDoc.runHostCommand`.
public enum ZNotesHostCommand: String {
    case checklist = "list.checklist"
    case bulletedList = "list.bulleted"
    case numberedList = "list.numbered"
    case toggleDone = "list.toggle_done"
    /// Saves the file (an untitled tab asks where); `ZNotesEvent.hostCommandDone` follows.
    case saveFile = "file.save"
}

public extension ZNotesDoc {
    /// Puts `decorations` in place of everything `layer` had. A layer made for an older revision is dropped.
    func setDecorations(_ decorations: [ZNotesDecoration], layer: UInt32, revision: UInt64) throws {
        var tables: [RawTable] = [], texts: [RawWidgetText] = [], syntaxes: [RawSyntax] = []
        let layouts = UnsafeMutableBufferPointer<ZnLayout>.allocate(capacity: decorations.count)
        defer { layouts.deallocate() }
        let raw = decorations.indices.map { i in
            let d = decorations[i]
            var raw = d.raw
            if case .block = d.kind, let layout = d.layout {
                layouts.initializeElement(at: i, to: layout.raw)
                raw.widget_data = UnsafeRawPointer(layouts.baseAddress! + i)
            }
            if case .style = d.kind, let syntax = d.syntax {
                syntaxes.append(RawSyntax(syntax))
                raw.widget_data = UnsafeRawPointer(syntaxes[syntaxes.count - 1].data)
            }
            if case let .widget(.table(table), _, _, _) = d.kind {
                tables.append(RawTable(table))
                raw.widget_data = UnsafeRawPointer(tables[tables.count - 1].table)
            }
            if case let .widget(.text(text, _, _), _, _, _) = d.kind {
                texts.append(RawWidgetText(text))
                raw.widget_data = UnsafeRawPointer(texts[texts.count - 1].data)
            }
            return raw
        }
        try withExtendedLifetime((tables, texts, syntaxes)) {
            try raw.withUnsafeBufferPointer { p in
                let arr = ZnArray(ptr: UnsafeRawPointer(p.baseAddress), n: p.count, elem_size: MemoryLayout<ZnDecoration>.stride)
                try ZNotesError.check(host.table.set_decorations(host.me, handle, revision, layer, arr))
            }
        }
    }

    func clearDecorations(layer: UInt32) throws {
        try ZNotesError.check(host.table.clear_decorations(host.me, handle, layer))
    }

    /// The cell with the cursor, also when several missing cells are at one place of the text. nil: the cursor is not in a grid of
    /// this plugin, or the source of the table is shown. An older znotes throws `.unsupported`.
    func tableCursor() throws -> ZNotesTableCursor? {
        guard let get = host.table.table_cursor_get else { throw ZNotesError.unsupported }
        var c = ZnTableCursor()
        c.struct_size = UInt32(MemoryLayout<ZnTableCursor>.size)
        let status = get(host.me, handle, &c)
        if status == ZnStatus(ZN_ERR_NOT_FOUND) { return nil }
        try ZNotesError.check(status)
        return ZNotesTableCursor(row: Int(c.row), column: Int(c.column), rows: Int(c.rows), columns: Int(c.columns), id: c.deco_id)
    }

    /// Which of the cells at the cursor has it: call it right after setting the selection. The new layer may come later.
    /// An older znotes throws `.unsupported`.
    func setTableCursor(row: Int, column: Int) throws {
        guard let set = host.table.table_cursor_set else { throw ZNotesError.unsupported }
        guard let row = UInt32(exactly: row), let column = UInt32(exactly: column) else { throw ZNotesError.invalidArgument }
        try ZNotesError.check(set(host.me, handle, row, column))
    }

    /// The plugin shows formatted text in this tab: znotes may keep it in a column of the width in the settings
    /// (`host.text_column_unit`, `host.text_column`). `false` gives the text the whole width again.
    /// Formatted text also has its own choice of the font, at first the main one: call it with no limit in the settings, too.
    /// An older znotes throws `.unsupported`; ask `hasCapability("editor.text_column")`.
    func setTextColumn(_ on: Bool) throws {
        guard let set = host.table.set_text_column else { throw ZNotesError.unsupported }
        try ZNotesError.check(set(host.me, handle, on))
    }

    /// One line in the status bar while this tab is active, up to `ZN_STATUS_MAX` bytes; it replaces the previous one, empty:
    /// none. An older znotes throws `.unsupported`; ask `hasCapability("status")`.
    func setStatus(_ text: String) throws {
        guard let set = host.table.set_status else { throw ZNotesError.unsupported }
        try withZnStr(text) { try ZNotesError.check(set(host.me, handle, $0)) }
    }

    /// Runs a command of znotes on `target`, or on the current selection (`nil`; `baseRevision` is then not checked).
    /// Returning means the command is accepted. An older znotes throws `.unsupported`.
    func runHostCommand(_ command: ZNotesHostCommand, baseRevision: UInt64, target: ZNotesRange? = nil) throws {
        guard let run = host.table.run_host_command else { throw ZNotesError.unsupported }
        try withZnStr(command.rawValue) { id in
            if var range = target?.raw {
                try ZNotesError.check(run(host.me, handle, baseRevision, id, &range))
            } else {
                try ZNotesError.check(run(host.me, handle, baseRevision, id, nil))
            }
        }
    }
}

// MARK: Events

public enum ZNotesEvent {
    case docAttached(ZNotesDoc)
    case docDetached(ZNotesDoc)
    case textChanged(ZNotesDoc, revision: UInt64, range: ZNotesRange, text: String)
    case selectionChanged(ZNotesDoc)
    case didSave(ZNotesDoc)
    case activeDocChanged(ZNotesDoc?)
    /// A scroll, a resize of the visible part or an edit that moved the visible lines. At most once per frame; ask
    /// `ZNotesDoc.visibleRange()`.
    case scroll(ZNotesDoc)
    case panelResized(ZNotesPanel, width: Double)
    /// Shown or hidden: by the plugin, by the user, by another panel, or restored from the session.
    case panelVisibility(ZNotesPanel, visible: Bool)
    /// The handle is stale: drop your views of the panel.
    case panelDestroyed(ZNotesPanel)
    case settingsChanged(key: String)
    case appWillTerminate
    /// A click or another action on a widget: `action` and `payload` belong to the kind of the widget.
    case widget(ZNotesDoc, id: UInt64, action: Double, payload: String)
    /// The end of a command that waits for the user (`saveFile`): exactly one for every call that did not throw. `done` is
    /// false when it was cancelled or failed.
    case hostCommandDone(ZNotesDoc, command: String, done: Bool)
    /// Types this kit does not know: ignore.
    case other(UInt32)

    init(_ e: ZnEvent, host: ZNotesHost) {
        let doc = ZNotesDoc(host: host, handle: e.doc)
        let panel = ZNotesPanel(doc: doc, handle: e.panel)
        switch ZnEventType(rawValue: e.type) {
        case ZN_EV_DOC_ATTACHED: self = .docAttached(doc)
        case ZN_EV_DOC_DETACHED: self = .docDetached(doc)
        case ZN_EV_TEXT_CHANGED:
            self = .textChanged(doc, revision: e.rev, range: ZNotesRange(start: e.range.start, length: e.range.len), text: string(e.text))
        case ZN_EV_SELECTION_CHANGED: self = .selectionChanged(doc)
        case ZN_EV_DID_SAVE: self = .didSave(doc)
        case ZN_EV_ACTIVE_DOC_CHANGED: self = .activeDocChanged(e.doc == 0 ? nil : doc)
        case ZN_EV_SCROLL: self = .scroll(doc)
        case ZN_EV_PANEL_RESIZED: self = .panelResized(panel, width: e.value)
        case ZN_EV_PANEL_VISIBILITY: self = .panelVisibility(panel, visible: e.value != 0)
        case ZN_EV_PANEL_DESTROYED: self = .panelDestroyed(panel)
        case ZN_EV_SETTINGS_CHANGED: self = .settingsChanged(key: string(e.key))
        case ZN_EV_APP_WILL_TERMINATE: self = .appWillTerminate
        case ZN_EV_WIDGET: self = .widget(doc, id: e.deco_id, action: e.value, payload: string(e.text))
        case ZN_EV_HOST_COMMAND_DONE: self = .hostCommandDone(doc, command: string(e.key), done: e.value != 0)
        default: self = .other(e.type)
        }
    }
}
