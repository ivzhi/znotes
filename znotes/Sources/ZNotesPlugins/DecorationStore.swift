import Foundation
import ZNotesCore

/// How a plugin wants a part of the text to look. The text itself never changes.
public struct Decoration: Equatable, Sendable {
    /// Open like the enums of the ABI: a newer plugin can send a kind this version does not know.
    public struct Kind: RawRepresentable, Hashable, Sendable {
        public var rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let style = Kind(rawValue: 0)
        /// Takes no place on the screen.
        public static let hide = Kind(rawValue: 1)
        public static let block = Kind(rawValue: 2)
        /// Stands in place of its range, also of several lines.
        public static let widget = Kind(rawValue: 3)
    }

    public struct WidgetKind: RawRepresentable, Hashable, Sendable {
        public var rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let checkbox = WidgetKind(rawValue: 0)
        public static let rule = WidgetKind(rawValue: 1)
        public static let custom = WidgetKind(rawValue: 2)
        /// A grid with cells to edit.
        public static let table = WidgetKind(rawValue: 4)
        /// A short text (`Decoration.text`) in the font of the line.
        public static let text = WidgetKind(rawValue: 5)
    }

    /// `ZnLayout`. In sizes of the font of the tab, `cornerRadius` and `ruleWidth` in points.
    public struct Layout: Equatable, Sendable {
        public var lineHeight: Float = 0, emptyHeight: Float = 0, spaceBefore: Float = 0
        public var padX: Float = 0, padY: Float = 0, cornerRadius: Float = 0
        /// A color token.
        public var rule: UInt32 = 0
        public var ruleGap: Float = 0, ruleWidth: Float = 0
        public var indent: Float = 0
        /// So many first characters of the line where the block starts stand to the left of its text.
        public var hang = 0

        public init() {}
    }

    /// When a `hide` or a `widget` shows its source. With a block selection or several cursors it does on every line
    /// they touch, whatever is set here.
    public enum Reveal: Equatable, Sendable {
        case never
        /// The cursor is on a line of the decoration.
        case onItsLines
        /// The cursor is in this range, its ends included.
        case inside(NSRange)
    }

    /// `ZnSyntax`: code to color.
    public struct Syntax: Equatable, Sendable {
        /// Inside the range of the decoration.
        public var code: NSRange
        /// As the author wrote it.
        public var language: String

        public init(code: NSRange, language: String) {
            self.code = code
            self.language = language
        }
    }

    /// Unique among the widgets of a layer. A widget that keeps its id keeps its view.
    public var id: UInt64
    public var range: NSRange
    public var kind: Kind
    public var reveal: Reveal
    /// Bits and color tokens of the ABI.
    public var styleFlags: UInt32 = 0
    public var fontScale: Float = 0
    public var foreground: UInt32 = 0
    public var background: UInt32 = 0
    public var bar: UInt32 = 0
    public var widgetKind = WidgetKind.checkbox
    public var widgetFlags: UInt32 = 0
    public var widgetWidth: Float = 0
    public var widgetHeight: Float = 0
    /// A block or a widget may take more room than the column of the text.
    public var isWide = false
    /// Of a block: the room its lines take.
    public var layout: Layout?
    /// Of a style.
    public var syntax: Syntax?
    /// A block that is seen by itself: the others only have a layout.
    public var isSeenBlock: Bool { kind == .block && (background != 0 || bar != 0 || layout == nil) }
    /// A widget with a size of its own.
    public var isView: Bool { kind == .widget && (isTable || widgetKind == .custom) }
    /// Of a table; its positions are relative to `range`.
    public var table: TableGrid?
    /// Of a text widget: one line, not empty.
    public var text: String?

    public init(id: UInt64 = 0, _ kind: Kind, _ range: NSRange, reveal: Reveal = .never) {
        self.id = id
        self.kind = kind
        self.range = range
        self.reveal = reveal
    }

    /// Stands in place of the source, so it can be revealed and the cursor goes over it.
    var replacesSource: Bool { kind == .hide || kind == .widget }

    public var isTable: Bool { kind == .widget && widgetKind == .table }

    var isKnown: Bool {
        switch kind {
        case .style, .hide, .block: return true
        case .widget: return [.checkbox, .rule, .custom, .table, .text].contains(widgetKind)
        default: return false
        }
    }

    /// Ids matter only for widgets: a plugin may number everything else anew every time. The colors of code are compared by
    /// themselves, line by line: another name of its language is no reason to draw all of it again.
    func looksLike(_ other: Decoration) -> Bool {
        var other = other
        if syntax != nil, other.syntax != nil { other.syntax = syntax }
        if kind != .widget { other.id = id }
        return self == other
    }
}

/// Decorations of one document, in layers of plugins: keeps them in place while the text is edited and decides which of
/// them show their source. It draws nothing and does not hold the text.
///
/// The order of the calls is: the text and its `LineIndex` change, `edit`, then `select` with the new selection. A layer
/// can come at any time in between. Everything that returns ranges returns whole lines to draw again: sorted, not
/// overlapping, neighbors joined.
///
/// Decorations are kept in chunks, and the positions in a chunk are relative to it. An edit moves the chunks after it and
/// looks only into those around it.
public final class DecorationStore {
    public struct LayerID: Hashable, Comparable, Sendable {
        public var plugin: String
        public var layer: UInt32

        public init(plugin: String, layer: UInt32) {
            self.plugin = plugin
            self.layer = layer
        }

        public static func < (a: LayerID, b: LayerID) -> Bool { (a.plugin, a.layer) < (b.plugin, b.layer) }
    }

    public struct WidgetID: Hashable, Sendable {
        public var layer: LayerID
        public var id: UInt64

        public init(layer: LayerID, id: UInt64) {
            self.layer = layer
            self.id = id
        }
    }

    /// The layer was not taken; the previous one stays.
    public enum Refusal: Error, Equatable {
        /// Made for another revision of the text.
        case stale
        /// A decoration is not inside the text.
        case outOfRange
    }

    public struct Change: Equatable {
        /// Lines that look different now.
        public var lines: [NSRange] = []
        /// Widgets whose views are not needed any more. All others keep theirs, also those an edit took off before.
        public var releasedWidgets: [WidgetID] = []
        /// Decorations left out: of an unknown kind, or a widget with an id that is already taken.
        public var skipped = 0
    }

    public struct Placed: Equatable {
        public var layer: LayerID
        public var decoration: Decoration
        /// The source is shown instead of the decoration.
        public var isRevealed: Bool
    }

    private struct Item {
        var decoration: Decoration
        var isRevealed: Bool

        /// The decoration together with the range that reveals it.
        var extent: NSRange {
            guard case .inside(let r) = decoration.reveal else { return decoration.range }
            // Not NSUnionRange: positions in a chunk can be negative, and it takes them as unsigned.
            let from = min(start, r.location)
            return NSRange(location: from, length: max(NSMaxRange(decoration.range), NSMaxRange(r)) - from)
        }

        var start: Int { decoration.range.location }

        /// The source is shown with the view under it.
        var isUnder: Bool { isRevealed && decoration.isBelow }

        /// Where it is seen: a view under the source changes nothing in the lines above the last one.
        var seen: NSRange { isUnder ? NSRange(location: NSMaxRange(decoration.range) - 1, length: 1) : decoration.range }
    }

    private struct Chunk {
        /// Added to every position in `items`, `low` and `high`.
        var base = 0
        /// In the order of their starts.
        var items: [Item]
        /// Ends of what the extents of the items cover.
        var low = 0, high = 0
        var revealed = 0

        init(_ items: ArraySlice<Item>) {
            self.items = Array(items)
            measure()
        }

        var extent: NSRange { NSRange(location: base + low, length: high - low) }

        mutating func measure() {
            low = .max
            high = .min
            revealed = 0
            for item in items {
                let e = item.extent
                low = min(low, e.location)
                high = max(high, NSMaxRange(e))
                revealed += item.isRevealed ? 1 : 0
            }
        }
    }

    private struct Layer {
        var id: LayerID
        var chunks: [Chunk]
        /// Widgets of the last taken layer, also those an edit took off: the next layer can bring them back.
        let widgets: [UInt64: Decoration.WidgetKind]
        let hasTables: Bool
        let hasCode: Bool

        init(id: LayerID, chunks: [Chunk], widgets: [UInt64: Decoration.WidgetKind], hasCode: Bool) {
            self.id = id
            self.chunks = chunks
            self.widgets = widgets
            hasTables = widgets.values.contains(.table)
            self.hasCode = hasCode
        }

        /// With positions in the text.
        var items: [Item] {
            chunks.flatMap { chunk in chunk.items.map { Item(decoration: $0.decoration.moved(by: chunk.base), isRevealed: $0.isRevealed) } }
        }
    }

    /// Where the source is shown.
    private struct Focus {
        /// The cursor; both ends of an ordinary selection; all of a block and of several selections.
        var places: [NSRange] = []
        /// Whole lines with `places`.
        var lines: [NSRange] = []
        /// A block or several cursors.
        var isMultiple = false
        var tables = TableFocus()
        /// Of the document: the spaces at the end of a row are in the place of no cell.
        var text: NSString?

        func reveals(_ d: Decoration, in layer: LayerID) -> Bool {
            guard d.replacesSource else { return false }
            if isMultiple, DecorationStore.overlaps(lines, d.range) { return true }
            if d.isBelow, d.reveal == .never { return true }
            if d.isTable, !isMultiple { return tables.reveals(d, id: WidgetID(layer: layer, id: d.id), in: text) }
            switch d.reveal {
            case .never: return false
            case .onItsLines: return DecorationStore.overlaps(lines, d.range)
            case .inside(let r): return DecorationStore.touches(places, r)
            }
        }
    }

    /// When a table shows its source although the plugin sent a grid. A cursor in it does not count: it is in a cell.
    public struct TableFocus: Equatable, Sendable {
        /// An ordinary selection, or the cursor.
        public var selection = NSRange(location: 0, length: 0)
        /// The selection is the current match of a search.
        public var isMatch = false
        /// The user asked for the source of this one.
        public var open: WidgetID?

        public init(selection: NSRange = NSRange(location: 0, length: 0), isMatch: Bool = false, open: WidgetID? = nil) {
            self.selection = selection
            self.isMatch = isMatch
            self.open = open
        }

        fileprivate func reveals(_ d: Decoration, id: WidgetID, in text: NSString?) -> Bool {
            let touches = selection.location <= NSMaxRange(d.range) && d.range.location <= NSMaxRange(selection)
            guard touches else { return false }
            if open == id { return true }
            let overlaps = selection.location < NSMaxRange(d.range) && d.range.location < NSMaxRange(selection)
            guard selection.length > 0, overlaps else { return false }
            if isMatch { return true }
            // Taken whole, or a part of one cell. Anything else would not be seen.
            if selection.location <= d.range.location, NSMaxRange(selection) >= NSMaxRange(d.range) { return false }
            return d.table?.cell(at: NSRange(location: selection.location - d.range.location, length: selection.length), in: text, at: d.range.location) == nil
        }
    }

    static let chunkSize = 128

    /// Revision of the text the positions belong to.
    public private(set) var revision: UInt64
    /// In the order they are drawn: later ones are above.
    private var layers: [Layer] = []
    private var places: [NSRange] = []
    private var isMultiple = false
    private var tableFocus = TableFocus()
    /// Chunks and decorations looked at so far. For tests: the work does not grow with the document.
    private(set) var examined = 0

    public init(revision: UInt64) { self.revision = revision }

    public var isEmpty: Bool { layers.allSatisfy { $0.chunks.isEmpty } }

    /// The last taken layer has the widget. An edit may have taken it off: the next layer can bring it back.
    public func hasWidget(_ id: WidgetID) -> Bool { layers.contains { $0.id == id.layer && $0.widgets[id.id] != nil } }

    // MARK: Layers

    /// Puts `decorations` in place of everything the layer had. Those with the same start keep their order.
    /// Ranges are checked against the length of the text only: whether one splits a surrogate pair is up to the caller.
    public func replace(_ id: LayerID, with decorations: [Decoration], revision: UInt64, lines: LineIndex, text: NSString? = nil) throws -> Change {
        guard revision == self.revision else { throw Refusal.stale }
        let focus = focus(in: lines, text)
        var change = Change(), items: [Item] = [], widgets: [UInt64: Decoration.WidgetKind] = [:]
        items.reserveCapacity(decorations.count)
        for d in decorations {
            guard d.isKnown, d.kind != .widget || widgets[d.id] == nil else { change.skipped += 1; continue }
            guard Self.isValid(d.range, length: lines.length) else { throw Refusal.outOfRange }
            if case .inside(let r) = d.reveal, !Self.isValid(r, length: lines.length) { throw Refusal.outOfRange }
            guard d.range.length > 0 else { continue }
            if d.kind == .widget { widgets[d.id] = d.widgetKind }
            items.append(Item(decoration: d, isRevealed: focus.reveals(d, in: id)))
        }
        if !zip(items, items.dropFirst()).allSatisfy({ $0.start <= $1.start }) {
            items = items.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        }

        let at = layers.firstIndex { $0.id >= id } ?? layers.count
        let old = at < layers.count && layers[at].id == id ? layers.remove(at: at) : nil
        change.lines = Self.wholeLines(Self.differences(old?.items ?? [], items), lines)
        change.releasedWidgets = (old?.widgets ?? [:]).filter { widgets[$0.key] != $0.value }.keys.sorted().map { WidgetID(layer: id, id: $0) }
        if !items.isEmpty {
            let chunks = stride(from: 0, to: items.count, by: Self.chunkSize).map { Chunk(items[$0..<min($0 + Self.chunkSize, items.count)]) }
            layers.insert(Layer(id: id, chunks: chunks, widgets: widgets, hasCode: items.contains { $0.decoration.syntax != nil }), at: at)
        }
        return change
    }

    /// Unlike an empty layer in `replace`, it does not depend on the revision.
    public func clear(_ id: LayerID, lines: LineIndex) -> Change { remove(lines) { $0 == id } }

    /// The plugin is disabled.
    public func removeLayers(of plugin: String, lines: LineIndex) -> Change { remove(lines) { $0.plugin == plugin } }

    private func remove(_ lines: LineIndex, where isRemoved: (LayerID) -> Bool) -> Change {
        let gone = layers.filter { isRemoved($0.id) }
        layers.removeAll { isRemoved($0.id) }
        return Change(lines: Self.wholeLines(gone.flatMap { $0.items.map(\.decoration.range) }, lines),
                      releasedWidgets: gone.flatMap { layer in layer.widgets.keys.sorted().map { WidgetID(layer: layer.id, id: $0) } })
    }

    // MARK: Edits

    /// One replacement: `range` of the text before any edit of the same list became `length` characters.
    public struct Edit: Equatable, Sendable {
        public var range: NSRange
        public var length: Int

        public init(_ range: NSRange, length: Int) {
            self.range = range
            self.length = length
        }
    }

    /// The text was changed in all these places at once: one edit, or one for every cursor. They do not overlap and can
    /// come in any order. `lines` are those of the new text.
    ///
    /// An edit inside a style or a block makes it longer or shorter; at its edge the new text stays outside. A `hide` or a
    /// `widget` goes away when an edit changes something inside it; what is between the edits stays. The lines returned are
    /// those of the ones that went away. A widget under its source (`isBelow`) stays with it like a block; the line it stands
    /// under is returned when that may be another one.
    ///
    /// A table stays when all the edits in it are inside of one cell: `text`, the new one, tells whether it is still a cell.
    /// The host knows more of an edit it makes in a cell itself: `table` is what the table is after it.
    public func edit(_ edits: [Edit], revision: UInt64, lines: LineIndex, text: NSString? = nil,
                     table known: (id: WidgetID, grid: TableGrid)? = nil) -> [NSRange] {
        self.revision = revision
        guard !edits.isEmpty else { return [] }
        let edits = Edits(edits)
        places = places.map(edits.moveSelection)
        tableFocus.selection = edits.moveSelection(tableFocus.selection)
        var gone: [NSRange] = []
        for l in layers.indices {
            for c in layers[l].chunks.indices {
                examined += 1
                let near = edits.near(layers[l].chunks[c].extent)
                if near.isEmpty {
                    layers[l].chunks[c].base += edits.shift(before: near)
                    continue
                }
                let base = layers[l].chunks[c].base, layer = layers[l].id
                examined += layers[l].chunks[c].items.count
                layers[l].chunks[c].items = layers[l].chunks[c].items.compactMap { item in
                    var d = item.decoration.moved(by: base)
                    if d.isTable, let new = edits.table(d, known: known?.id == WidgetID(layer: layer, id: d.id) ? known?.grid : nil, in: text) {
                        return Item(decoration: new.moved(by: -base), isRevealed: item.isRevealed)
                    }
                    let isUnder = item.isUnder
                    guard let moved = edits.move(d, staysWhenEdited: isUnder) else {
                        if d.replacesSource { gone.append(edits.place(ofGone: d.range)) }
                        return nil
                    }
                    if isUnder, edits.reachEnd(of: d.range) { gone.append(NSRange(location: NSMaxRange(moved) - 1, length: 1)) }
                    d.range = moved
                    if case .inside(let r) = d.reveal { d.reveal = .inside(edits.stretch(r)) }
                    // The first letter of the code is a part of it.
                    if let code = d.syntax?.code { d.syntax?.code = Self.clipped(edits.stretch(code), to: moved) }
                    return Item(decoration: d.moved(by: -base), isRevealed: item.isRevealed)
                }
                layers[l].chunks[c].measure()
            }
            layers[l].chunks.removeAll { $0.items.isEmpty }
        }
        return Self.wholeLines(gone, lines)
    }

    /// The edits of one change in the order of the text. A range meets only the edits near it, the last one first, so the
    /// places of the others stay those of the old text; then it is shifted by all the edits before.
    private struct Edits {
        private let edits: [Replacement]
        /// How far the first n edits move what is after them.
        private let shifts: [Int]

        init(_ list: [Edit]) {
            // An insertion goes before a replacement that starts at the same place.
            edits = list.map { Replacement(start: $0.range.location, end: NSMaxRange($0.range), length: $0.length) }
                .sorted { ($0.start, $0.end) < ($1.start, $1.end) }
            var shifts = [0]
            shifts.reserveCapacity(edits.count + 1)
            for e in edits { shifts.append(shifts[shifts.count - 1] + e.delta) }
            self.shifts = shifts
        }

        /// Those that overlap or touch `r`.
        func near(_ r: NSRange) -> Range<Int> {
            let from = first { $0.end >= r.location }
            return from..<max(from, first { $0.start > NSMaxRange(r) })
        }

        func shift(before near: Range<Int>) -> Int { shifts[near.lowerBound] }

        /// Where the range of a decoration is now; nil: the decoration is gone.
        func move(_ d: Decoration, staysWhenEdited: Bool) -> NSRange? {
            let near = near(d.range)
            var r = d.range
            for e in edits[near].reversed() {
                guard let moved = e.move(r, replacesSource: d.replacesSource && !staysWhenEdited) else { return nil }
                r = moved
            }
            return shifted(r, near)
        }

        /// Something at the end of `r` is changed.
        func reachEnd(of r: NSRange) -> Bool { edits[near(r)].last.map { $0.end >= NSMaxRange(r) } ?? false }

        /// The table after edits inside of one cell; nil: they are not, or none is in the table.
        func table(_ d: Decoration, known: TableGrid?, in text: NSString?) -> Decoration? {
            let near = near(d.range), inside = edits[near]
            guard !inside.isEmpty, let grid = d.table, let text else { return nil }
            var d = d
            let shift = shift(before: near)
            let from = d.range.location
            d.range.location += shift
            d.range.length += inside.reduce(0) { $0 + $1.delta }
            guard d.range.length > 0, inside.allSatisfy({ $0.start >= from }) else { return nil }
            d.table = known ?? grid.edited(inside.map { NSRange(location: $0.start - from, length: $0.end - $0.start) },
                                           lengths: inside.map(\.length), in: text, at: d.range.location)
            return d.table == nil ? nil : d
        }

        /// What is now in place of a decoration that went away.
        func place(ofGone r: NSRange) -> NSRange {
            let near = near(r)
            return shifted(edits[near].reversed().reduce(r) { $1.place(ofGone: $0) }, near)
        }

        func stretch(_ r: NSRange) -> NSRange {
            let near = near(r)
            return shifted(edits[near].reversed().reduce(r) { $1.stretch($0) }, near)
        }

        func moveSelection(_ r: NSRange) -> NSRange {
            let near = near(r)
            return shifted(edits[near].reversed().reduce(r) { $1.moveSelection($0) }, near)
        }

        private func shifted(_ r: NSRange, _ near: Range<Int>) -> NSRange {
            NSRange(location: r.location + shift(before: near), length: r.length)
        }

        /// The first edit for which `isAfter` is true: it is false for all before and true for all after.
        private func first(where isAfter: (Replacement) -> Bool) -> Int {
            var low = 0, high = edits.count
            while low < high {
                let middle = (low + high) / 2
                if isAfter(edits[middle]) { high = middle } else { low = middle + 1 }
            }
            return low
        }
    }

    /// [start, end) of the text became `length` characters.
    private struct Replacement {
        let start, end, length: Int
        var delta: Int { length - (end - start) }

        /// Where the range of a decoration is now; nil: the decoration is gone.
        func move(_ r: NSRange, replacesSource: Bool) -> NSRange? {
            let from = r.location, to = NSMaxRange(r)
            if to <= start { return r }
            if from >= end { return NSRange(location: from + delta, length: r.length) }
            // Something inside is changed.
            if replacesSource { return nil }
            let newFrom = from <= start && (to >= end || from < start) ? from : start + length
            let newTo = to >= end ? to + delta : start
            return newTo > newFrom ? NSRange(location: newFrom, length: newTo - newFrom) : nil
        }

        /// With the new text of the edits inside it, but not of those at its edges. It can be empty already.
        func place(ofGone r: NSRange) -> NSRange {
            if r.location >= end { return NSRange(location: r.location + delta, length: r.length) }
            return NSMaxRange(r) <= start ? r : stretch(r)
        }

        /// Takes in all the new text, also at its edges: the cursor stays in the range that reveals a decoration.
        func stretch(_ r: NSRange) -> NSRange {
            let from = r.location, to = NSMaxRange(r)
            let newFrom = from < start ? from : from > end ? from + delta : start
            let newTo = to < start ? to : to > end ? to + delta : start + length
            return NSRange(location: newFrom, length: newTo - newFrom)
        }

        /// The cursor goes after what was typed.
        func moveSelection(_ r: NSRange) -> NSRange {
            func move(_ at: Int) -> Int { at < start ? at : at >= end ? at + delta : start + length }
            let from = move(r.location)
            return NSRange(location: from, length: move(NSMaxRange(r)) - from)
        }
    }

    // MARK: Selection

    /// The selection changed: returns the lines where a source is shown or hidden now. The selection is taken as it is,
    /// also inside something hidden. While the mouse button is down the editor does not call it.
    /// With the `text` a selection of spaces at the end of a row of a table is in its last cell, as for the editor.
    public func select(_ selection: PluginSelection, isMatch: Bool = false, openTable: WidgetID? = nil, lines: LineIndex, text: NSString? = nil) -> [NSRange] {
        isMultiple = selection.kind != .linear
        tableFocus = TableFocus(selection: selection.ranges.first ?? NSRange(location: 0, length: 0), isMatch: isMatch, open: openTable)
        places = isMultiple ? selection.ranges : selection.ranges.flatMap { r in
            // Only the ends of an ordinary selection count.
            [NSRange(location: r.location, length: 0), NSRange(location: NSMaxRange(r), length: 0)]
        }
        let focus = focus(in: lines, text)
        var changed: [NSRange] = []
        for l in layers.indices {
            for c in layers[l].chunks.indices {
                examined += 1
                let chunk = layers[l].chunks[c]
                guard chunk.revealed > 0 || Self.touches(focus.places, chunk.extent) || Self.overlaps(focus.lines, chunk.extent) else { continue }
                for i in chunk.items.indices {
                    examined += 1
                    let d = chunk.items[i].decoration.moved(by: chunk.base), isRevealed = focus.reveals(d, in: layers[l].id)
                    guard isRevealed != chunk.items[i].isRevealed else { continue }
                    layers[l].chunks[c].items[i].isRevealed = isRevealed
                    layers[l].chunks[c].revealed += isRevealed ? 1 : -1
                    changed.append(d.range)
                }
            }
        }
        return Self.wholeLines(changed, lines)
    }

    /// Where an arrow key puts the cursor that goes from `from` to `target`: never inside something hidden, but at its far
    /// edge. A `hide` right after another one is hidden together with it: nothing on the screen is between them. A widget
    /// is seen, so the cursor stops next to it. Only for arrows: a search, a line number and `set_selection` go exactly
    /// where they were told.
    ///
    /// `entering`: a widget that shows its source with the cursor anywhere in it (`Reveal.inside`) is not passed. The cursor
    /// stops at the near edge, in the first line of the source or at the end of the last one. `byRow`: the key goes one row
    /// up; TextKit takes the start of such a widget for its only row.
    public func arrowStop(from: Int, to target: Int, entering: Bool = false, byRow: Bool = false) -> Int {
        let isForward = target >= from
        var at = target
        if entering, let r = opening(at: target, from: from, byRow: byRow && !isForward) { return isForward ? r.location : NSMaxRange(r) }
        while true {
            var next = at, isAfterHidden = false, isBeforeHidden = false, neighbor = at
            visit(NSRange(location: at, length: 0)) { _, item in
                let r = item.decoration.range, end = NSMaxRange(r)
                guard item.decoration.replacesSource, !item.isRevealed, r.location <= at, end >= at else { return }
                if r.location < at, end > at {
                    next = isForward ? max(next, end) : min(next, r.location)
                } else if item.decoration.kind == .hide {
                    if end == at { isAfterHidden = true } else { isBeforeHidden = true }
                    neighbor = isForward ? max(neighbor, end) : min(neighbor, r.location)
                }
            }
            if next == at, isAfterHidden, isBeforeHidden { next = neighbor }
            if next == at { return at }
            at = next
        }
    }

    /// The widget a cursor from `from` goes into at `target`, if it opens there.
    private func opening(at target: Int, from: Int, byRow: Bool) -> NSRange? {
        var found: NSRange?
        visit(NSRange(location: target, length: 0)) { _, item in
            let d = item.decoration, r = d.range, end = NSMaxRange(r)
            guard d.kind == .widget, !item.isRevealed, case .inside(let place) = d.reveal, place.location <= r.location, NSMaxRange(place) >= end,
                  from < r.location || from > end, end > target, r.location < target || byRow && r.location == target else { return }
            found = r
        }
        return found
    }

    /// Whether a caret at `location` shows a source in its line. Changes nothing.
    public func isRevealed(byCaretAt location: Int, lines: LineIndex) -> Bool {
        let place = NSRange(location: location, length: 0), line = Self.lines(from: location, to: location, lines)
        let focus = Focus(places: [place], lines: [line], tables: TableFocus(selection: place))
        var found = false
        visit(line) { layer, item in
            if Self.overlaps([line], item.decoration.range), focus.reveals(item.decoration, in: layer) { found = true }
        }
        return found
    }

    /// The range of the widget that stands under its source (`Decoration.isBelow`), if `location` is in a line of that source.
    public func sourceAboveWidget(at location: Int, lines: LineIndex) -> NSRange? {
        var found: NSRange?
        visit(Self.lines(from: location, to: location, lines)) { _, item in
            guard found == nil, item.isUnder else { return }
            let r = item.decoration.range, own = Self.lines(from: r.location, to: NSMaxRange(r) - 1, lines)
            let isIn = own.location <= location && (location < NSMaxRange(own) || lines.line(at: location) == lines.line(at: NSMaxRange(r) - 1))
            if isIn { found = r }
        }
        return found
    }

    public struct PlacedTable: Equatable {
        public var id: WidgetID
        public var range: NSRange
        public var grid: TableGrid
        public var isRevealed: Bool
    }

    /// The table that touches `range`.
    public func table(at range: NSRange) -> PlacedTable? {
        guard hasTables else { return nil }
        var found: PlacedTable?
        visit(range) { layer, item in
            let d = item.decoration
            guard found == nil, d.isTable, let grid = d.table, d.range.location <= NSMaxRange(range), NSMaxRange(d.range) >= range.location else { return }
            found = PlacedTable(id: WidgetID(layer: layer, id: d.id), range: d.range, grid: grid, isRevealed: item.isRevealed)
        }
        return found
    }

    public func table(_ id: WidgetID) -> PlacedTable? {
        guard let layer = layers.first(where: { $0.id == id.layer }), layer.widgets[id.id] == .table else { return nil }
        for chunk in layer.chunks {
            for item in chunk.items where item.decoration.isTable && item.decoration.id == id.id {
                guard let grid = item.decoration.table else { return nil }
                return PlacedTable(id: id, range: item.decoration.moved(by: chunk.base).range, grid: grid, isRevealed: item.isRevealed)
            }
        }
        return nil
    }

    public var hasTables: Bool { layers.contains { $0.hasTables } }

    /// Some style has code to color.
    public var hasCode: Bool { layers.contains { $0.hasCode } }

    private func focus(in lines: LineIndex, _ text: NSString?) -> Focus {
        Focus(places: Self.joined(places),
              lines: Self.joined(places.map { Self.lines(from: $0.location, to: NSMaxRange($0), lines) }), isMultiple: isMultiple, tables: tableFocus, text: text)
    }

    // MARK: Drawing

    /// What to draw in `range`: layer by layer, inside a layer by the start.
    public func decorations(in range: NSRange) -> [Placed] {
        var out: [Placed] = []
        visit(range) { layer, item in
            let r = item.decoration.range
            guard r.location < NSMaxRange(range), NSMaxRange(r) > range.location else { return }
            out.append(Placed(layer: layer, decoration: item.decoration, isRevealed: item.isRevealed))
        }
        return out
    }

    /// Items of the chunks near `range`, with positions in the text.
    private func visit(_ range: NSRange, _ body: (LayerID, Item) -> Void) {
        for layer in layers {
            for chunk in layer.chunks {
                examined += 1
                guard Self.touches([range], chunk.extent) else { continue }
                examined += chunk.items.count
                for item in chunk.items {
                    body(layer.id, Item(decoration: item.decoration.moved(by: chunk.base), isRevealed: item.isRevealed))
                }
            }
        }
    }

    // MARK: Ranges

    /// The part of `r` in `outer`; an empty one at its edge when there is none.
    private static func clipped(_ r: NSRange, to outer: NSRange) -> NSRange {
        let from = min(max(r.location, outer.location), NSMaxRange(outer))
        return NSRange(location: from, length: max(from, min(NSMaxRange(r), NSMaxRange(outer))) - from)
    }

    private static func isValid(_ r: NSRange, length: Int) -> Bool {
        r.location >= 0 && r.length >= 0 && r.location <= length && r.length <= length - r.location
    }

    /// Ranges of what is only in one of the lists or looks different. Both are in the order of their starts.
    private static func differences(_ old: [Item], _ new: [Item]) -> [NSRange] {
        var out: [NSRange] = [], i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, old[i].isRevealed == new[j].isRevealed, old[i].decoration.looksLike(new[j].decoration) {
                i += 1
                j += 1
            } else if j == new.count || (i < old.count && old[i].start <= new[j].start) {
                out.append(old[i].seen)
                i += 1
            } else {
                out.append(new[j].seen)
                j += 1
            }
        }
        return out
    }

    /// The lines the characters of `ranges` are on.
    private static func wholeLines(_ ranges: [NSRange], _ index: LineIndex) -> [NSRange] {
        joined(ranges.map { lines(from: $0.location, to: max($0.location, NSMaxRange($0) - 1), index) })
    }

    /// Whole lines, with their breaks, from the one with `first` to the one with `last`.
    private static func lines(from first: Int, to last: Int, _ index: LineIndex) -> NSRange {
        let start = index.start(ofLine: index.line(at: first)), next = index.line(at: last) + 1
        return NSRange(location: start, length: (next < index.lineCount ? index.start(ofLine: next) : index.length) - start)
    }

    /// Sorted, with those that overlap or touch joined.
    private static func joined(_ ranges: [NSRange]) -> [NSRange] {
        var out: [NSRange] = []
        for r in ranges.sorted(by: { $0.location < $1.location }) {
            if let last = out.last, r.location <= NSMaxRange(last) {
                out[out.count - 1].length = max(NSMaxRange(last), NSMaxRange(r)) - last.location
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// One of the `joined` ranges has a common character with `r`.
    private static func overlaps(_ ranges: [NSRange], _ r: NSRange) -> Bool {
        guard let first = first(ranges, endingAtOrAfter: r.location + 1) else { return false }
        return first.location < NSMaxRange(r)
    }

    /// The same, but a common edge is enough.
    private static func touches(_ ranges: [NSRange], _ r: NSRange) -> Bool {
        guard let first = first(ranges, endingAtOrAfter: r.location) else { return false }
        return first.location <= NSMaxRange(r)
    }

    private static func first(_ ranges: [NSRange], endingAtOrAfter at: Int) -> NSRange? {
        var low = 0, high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(ranges[middle]) < at { low = middle + 1 } else { high = middle }
        }
        return low < ranges.count ? ranges[low] : nil
    }
}

private extension Decoration {
    func moved(by offset: Int) -> Decoration {
        var d = self
        d.range.location += offset
        if case .inside(let r) = reveal { d.reveal = .inside(NSRange(location: r.location + offset, length: r.length)) }
        d.syntax?.code.location += offset
        return d
    }
}
