import Foundation
import ZNotesCore
import ZNotesPluginABI

/// The view of a CUSTOM widget (an NSView), made by the plugin and owned by the host.
public final class PluginWidgetView {
    /// nil once it is released.
    public fileprivate(set) var view: AnyObject?
    fileprivate let owner: PluginInstance

    fileprivate init(_ view: AnyObject, owner: PluginInstance) {
        self.view = view
        self.owner = owner
    }
}

/// Decorations: `set_decorations`, `clear_decorations`, the views of CUSTOM widgets and WIDGET events. The document keeps
/// and draws them.
extension PluginRuntime {
    // MARK: Host functions

    func setDecorations(_ inst: PluginInstance, _ doc: PluginDocument, rev: UInt64, layer: UInt32, _ array: ZnArray) -> ZnStatus {
        // Nothing would ever remove the layer of a plugin that is not attached.
        guard isTold(inst, doc), !inst.stopping else { return ZnStatus(ZN_ERR_STALE) }
        let minElem = MemoryLayout<ZnDecoration>.offset(of: \ZnDecoration.bar_token)! + MemoryLayout<UInt32>.size
        guard let raw = readArray(array, minElem: minElem, as: ZnDecoration.self) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        guard rev == doc.pluginRevision else { return ZnStatus(ZN_ERR_STALE_REV) }
        let text = doc.pluginText
        var decorations: [Decoration] = []
        decorations.reserveCapacity(raw.count)
        var known: [LentText: TableGrid.Missing] = [:]
        for d in raw {
            var decoration = Decoration(d)
            // Of a newer version of the ABI: nothing is known about its other fields.
            guard decoration.isKnown else { continue }
            guard Self.validRange(decoration.range, in: text) else { return ZnStatus(ZN_ERR_OUT_OF_RANGE) }
            if case .inside(let r) = decoration.reveal, !Self.validRange(r, in: text) { return ZnStatus(ZN_ERR_OUT_OF_RANGE) }
            if decoration.widgetKind == .table, decoration.kind == .widget {
                guard let table = readTable(d.widget_data, in: decoration.range, known: &known) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                decoration.table = table
            }
            if decoration.widgetKind == .text, decoration.kind == .widget {
                guard let text = readWidgetText(d.widget_data) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                decoration.text = text
            }
            if decoration.kind == .block, d.flags & UInt32(ZN_DECO_LAYOUT) != 0 {
                guard let raw = readSized(d.widget_data, minSize: Self.minLayoutSize, as: ZnLayout.self) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                decoration.layout = Decoration.Layout(raw)
            }
            if decoration.kind == .style, d.flags & UInt32(ZN_DECO_SYNTAX) != 0 {
                guard let (code, language) = readSyntax(d.widget_data) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
                guard Self.validRange(code, in: text), code.location >= decoration.range.location, NSMaxRange(code) <= NSMaxRange(decoration.range) else {
                    return ZnStatus(ZN_ERR_OUT_OF_RANGE)
                }
                decoration.syntax = .init(code: code, language: language)
            }
            decorations.append(decoration)
        }
        do {
            try doc.pluginSetDecorations(decorations, layer: .init(plugin: inst.id, layer: layer), revision: rev)
        } catch {
            return ZnStatus(error as? DecorationStore.Refusal == .outOfRange ? ZN_ERR_OUT_OF_RANGE : ZN_ERR_STALE_REV)
        }
        return ZnStatus(ZN_OK)
    }

    /// `widget_data` of a TABLE. nil: broken, or a cell is outside of the table or out of order. `known`: the texts of missing
    /// cells read in this call.
    private func readTable(_ data: UnsafeRawPointer?, in range: NSRange, known: inout [LentText: TableGrid.Missing]) -> TableGrid? {
        guard let raw = readSized(data, minSize: Self.minTableSize, as: ZnTable.self) else { return nil }
        let minCell = MemoryLayout<ZnTableCell>.offset(of: \ZnTableCell.after)! + MemoryLayout<ZnStr>.size
        guard let aligns = readArray(raw.aligns, minElem: MemoryLayout<UInt32>.size, as: UInt32.self),
              let cells = readArray(raw.cells, minElem: minCell, as: ZnTableCell.self) else { return nil }
        var last = 0
        func relative(_ r: ZnRange, inside outer: NSRange) -> NSRange? {
            let r = NSRange(location: Int(r.start), length: Int(r.len))
            return r.location >= outer.location && NSMaxRange(r) <= NSMaxRange(outer) ? NSRange(location: r.location - range.location, length: r.length) : nil
        }
        var out: [TableGrid.Cell] = []
        out.reserveCapacity(cells.count)
        for c in cells {
            guard let place = relative(c.place, inside: range),
                  let text = relative(c.range, inside: NSRange(location: Int(c.place.start), length: Int(c.place.len))) else { return nil }
            let isMissing = c.flags & UInt32(ZN_TABLE_CELL_MISSING) != 0
            var missing: TableGrid.Missing?
            if isMissing {
                let lent = LentText(before: c.before.ptr, beforeLength: c.before.len, after: c.after.ptr, afterLength: c.after.len)
                if let read = known[lent] {
                    missing = read
                } else {
                    guard let before = string(c.before), let after = string(c.after) else { return nil }
                    missing = .init(before: before, after: after)
                    known[lent] = missing
                }
            }
            guard place.location >= last || isMissing else { return nil }
            last = max(last, NSMaxRange(place))
            out.append(.init(place: place, range: text, missing: missing))
        }
        return TableGrid(alignments: aligns.map { TableGrid.Alignment(rawValue: $0) ?? .none }, cells: out)
    }

    /// `widget_data` of a TEXT. nil: broken, empty, too long or not one line.
    private func readWidgetText(_ data: UnsafeRawPointer?) -> String? {
        guard let raw = readSized(data, minSize: Self.minWidgetTextSize, as: ZnWidgetText.self), (1...Int(ZN_WIDGET_TEXT_MAX)).contains(raw.text.len),
              let text = string(raw.text) else { return nil }
        let breaks = text.unicodeScalars.contains { [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
        return breaks ? nil : text
    }

    /// `widget_data` of a STYLE with code. nil: broken. The language is empty when nothing can be known by that name.
    private func readSyntax(_ data: UnsafeRawPointer?) -> (code: NSRange, language: String)? {
        guard let raw = readSized(data, minSize: Self.minSyntaxSize, as: ZnSyntax.self) else { return nil }
        let code = NSRange(location: Int(raw.code.start), length: Int(raw.code.len))
        guard (1...Int(ZN_SYNTAX_LANGUAGE_MAX)).contains(raw.language.len) else { return (code, "") }
        return string(raw.language).map { (code, $0) }
    }

    func clearDecorations(_ inst: PluginInstance, _ doc: PluginDocument, layer: UInt32) -> ZnStatus {
        doc.pluginClearDecorations(.init(plugin: inst.id, layer: layer))
        return ZnStatus(ZN_OK)
    }

    /// The plugin is being disabled, or detached from one document.
    func removeDecorations(of inst: PluginInstance, in doc: PluginDocument? = nil) {
        for d in doc.map({ [$0] }) ?? knownDocuments { d.pluginRemoveDecorations(of: inst.id) }
    }

    // MARK: From the app

    /// Asks the plugin for the view of a CUSTOM widget. `done` gets nil when there is none. A plugin is never called
    /// inside another call, so the answer may come later, when the widget is gone: release the view then.
    public func makeWidgetView(_ id: DecorationStore.WidgetID, in doc: PluginDocument, done: @escaping (PluginWidgetView?) -> Void) {
        enqueue { [weak self, weak doc] in
            guard let self, let doc, let inst = self.instances[id.layer.plugin], inst.alive, !inst.stopping, self.isTold(inst, doc),
                  let create = inst.api.create_widget_view else { done(nil); return }
            let h = self.handle(for: doc)
            var made: UnsafeMutableRawPointer?
            self.callPlugin(inst, checkResult: false) {
                made = create(inst.api.ctx, h, id.id)
                return ZnStatus(ZN_OK)
            }
            done(made.map { PluginWidgetView(Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue(), owner: inst) })
        }
    }

    /// The widget is gone: tells the plugin, takes the view off the screen with `remove` and lets it go.
    public func releaseWidgetView(_ widget: PluginWidgetView, remove: @escaping (AnyObject) -> Void) {
        enqueue { [weak self] in
            guard let view = widget.view else { return }
            let inst = widget.owner
            // After `deinit` the plugin has nothing left to be told with.
            if inst.alive, let self, let willRelease = inst.api.will_release_widget_view {
                self.callPlugin(inst, checkResult: false) {
                    willRelease(inst.api.ctx, Unmanaged.passUnretained(view).toOpaque())
                    return ZnStatus(ZN_OK)
                }
            }
            // The view may be of a class of the plugin: its code runs here.
            CrashGuard.plugin(inst.slot) {
                remove(view)
                widget.view = nil
            }
        }
    }

    /// The user acted on a widget the host draws. CHECKBOX: `action` is the state it would get, 1 or 0. TABLE: one of
    /// `TableAction`.
    public func widgetUsed(_ id: DecorationStore.WidgetID, in doc: PluginDocument, action: Double) {
        guard let inst = instances[id.layer.plugin], inst.alive, isTold(inst, doc) else { return }
        send(ZN_EV_WIDGET, doc: doc, to: [inst], { $0.deco_id = id.id; $0.value = action })
    }
}

/// What the user wants of the rows of a table. The cursor is in one of its cells.
public enum TableAction: Double {
    case addRow = 1, deleteRow = 2
}

public extension Decoration {
    struct Styles: OptionSet, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let bold = Styles(rawValue: UInt32(ZN_STYLE_BOLD)), italic = Styles(rawValue: UInt32(ZN_STYLE_ITALIC))
        /// The monospaced font of the settings.
        public static let mono = Styles(rawValue: UInt32(ZN_STYLE_MONO))
        /// Bold in a font that has no such weight.
        public static let semibold = Styles(rawValue: UInt32(ZN_STYLE_SEMIBOLD))
        public static let strike = Styles(rawValue: UInt32(ZN_STYLE_STRIKE)), underline = Styles(rawValue: UInt32(ZN_STYLE_UNDERLINE))
        /// Smaller, above or below the line. Both: only smaller.
        public static let superscript = Styles(rawValue: UInt32(ZN_STYLE_SUPERSCRIPT)), `subscript` = Styles(rawValue: UInt32(ZN_STYLE_SUBSCRIPT))
    }

    var styles: Styles { Styles(rawValue: styleFlags) }

    var isChecked: Bool { widgetFlags & UInt32(ZN_WIDGET_CHECKED) != 0 }

    /// Where the source is shown, the view stands under its last line.
    var isBelow: Bool { kind == .widget && widgetKind == .custom && widgetFlags & UInt32(ZN_WIDGET_BELOW) != 0 }

    /// `ZN_COLOR_*`, without "none".
    enum Color: UInt32, Sendable {
        case text = 1, secondary, accent, link, codeBackground, quoteBar, highlight, warning, error, success, important
    }
}

/// Where the texts of a missing cell are in the memory of the plugin. Cells that share them are read once in a call.
private struct LentText: Hashable {
    var before: UnsafePointer<CChar>?, beforeLength: Int, after: UnsafePointer<CChar>?, afterLength: Int
}

extension Decoration.Layout {
    init(_ l: ZnLayout) {
        // Nobody needs more than that many font sizes or points.
        func length(_ v: Float) -> Float { v.isFinite && v > 0 ? min(v, 100) : 0 }
        self.init()
        rule = l.rule_token
        lineHeight = length(l.line_height)
        emptyHeight = length(l.empty_height)
        spaceBefore = length(l.space_before)
        padX = length(l.pad_x)
        padY = length(l.pad_y)
        cornerRadius = length(l.corner_radius)
        ruleGap = length(l.rule_gap)
        ruleWidth = length(l.rule_width)
        indent = length(l.indent)
        hang = Int(l.hang)
    }
}

extension Decoration {
    init(_ d: ZnDecoration) {
        func range(_ r: ZnRange) -> NSRange { NSRange(location: Int(r.start), length: Int(r.len)) }
        func points(_ v: Float) -> Float { v.isFinite && v > 0 ? min(v, 10_000) : 0 }
        let reveal: Reveal = d.reveal_range.len > 0 ? .inside(range(d.reveal_range))
            : d.flags & UInt32(ZN_DECO_REVEAL_ON_CARET_LINE) != 0 ? .onItsLines : .never
        self.init(id: d.deco_id, Kind(rawValue: d.kind), range(d.range), reveal: reveal)
        styleFlags = d.style_flags
        fontScale = d.font_scale.isFinite && d.font_scale > 0 ? min(max(d.font_scale, 0.1), 10) : 0
        foreground = d.fg_token
        background = d.bg_token
        bar = d.bar_token
        widgetKind = WidgetKind(rawValue: d.widget_kind)
        widgetFlags = d.widget_flags
        isWide = d.flags & UInt32(ZN_DECO_WIDE) != 0
        widgetWidth = points(d.widget_width)
        widgetHeight = points(d.widget_height)
    }
}
