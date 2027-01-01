import AppKit
import CSoftText
import ZNotesCore
import ZNotesPlugins

/// Decorations of plugins in one editor: connects `DecorationStore` with the text, the selection and the screen.
///
/// The text storage never gets them: `EditorController` gives TextKit a decorated copy of each paragraph. When they change,
/// the paragraph is reported as edited, without a change of characters: that is no step of Undo and no edit of the user.
final class EditorDecorations {
    private unowned let textView: ZTextView
    private unowned let document: Document
    weak var editor: EditorController?
    private let lines: LineIndex
    private var store: DecorationStore

    /// Lines to draw anew, once TextKit can be told.
    private var outdated: [NSRange] = []
    private var flushScheduled = false
    /// While it is not 0 the mouse button is down or an arrow key is at work: nothing is revealed or hidden.
    private var holds = 0
    private var selectionIsNew = false

    /// Revision of the text the last layer was made for (`make measure-typing`).
    private(set) var layerRevision: UInt64 = 0

    init(textView: ZTextView, document: Document, lines: LineIndex) {
        self.textView = textView
        self.document = document
        self.lines = lines
        store = DecorationStore(revision: document.revision)
    }

    var isEmpty: Bool { store.isEmpty }

    /// Decorations of the paragraph at `range`. None in a line that TextKit has in pieces, unless a grid stands for it.
    func placed(in range: NSRange) -> [DecorationStore.Placed] {
        guard !store.isEmpty, !isInPieces(range.location) else { return [] }
        var placed = store.decorations(in: range)
        // A view stands for everything in its lines: a background under it would be seen around it.
        let views = placed.filter { $0.decoration.kind == .widget && $0.decoration.widgetKind == .custom && !$0.isRevealed }
        if !views.isEmpty {
            placed.removeAll { p in
                p.decoration.kind != .widget && p.decoration.layout == nil
                    && views.contains { NSUnionRange($0.decoration.range, p.decoration.range) == $0.decoration.range }
            }
            placed = placed.map { p in
                let isUnder = views.contains { NSUnionRange($0.decoration.range, p.decoration.range) == $0.decoration.range }
                guard isUnder, p.decoration.kind == .block else { return p }
                var space = Self.spaceOnly(p)
                // In the line where the view is, what hangs to the left of the text is beside it.
                if NSLocationInRange(p.decoration.range.location, range) { space.decoration.layout?.hang = p.decoration.layout?.hang ?? 0 }
                return space
            }
        }
        guard store.hasTables else { return placed }
        // A grid stands for everything in it. Its source is shown with all of its markup.
        let tables = placed.filter(\.decoration.isTable)
        guard !tables.isEmpty else { return placed }
        return placed.compactMap { p in
            let d = p.decoration
            guard !d.isTable, let table = tables.first(where: { NSIntersectionRange($0.decoration.range, d.range).length > 0 }) else { return p }
            if table.isRevealed { return d.kind == .hide ? nil : p }
            guard d.layout != nil else { return nil }
            // What is around the grid stays around it.
            return NSUnionRange(table.decoration.range, d.range) == table.decoration.range ? Self.spaceOnly(p) : p
        }
    }

    /// A block that is behind a view: only the space before it is left.
    private static func spaceOnly(_ placed: DecorationStore.Placed) -> DecorationStore.Placed {
        var placed = placed, layout = Decoration.Layout()
        layout.spaceBefore = placed.decoration.layout?.spaceBefore ?? 0
        placed.decoration.layout = layout
        (placed.decoration.background, placed.decoration.bar, placed.decoration.isWide) = (0, 0, false)
        return placed
    }

    // MARK: Code

    private let codeColors = CodeColors()
    var hasCode: Bool { store.hasCode }

    /// `false`: nothing has changed.
    func setCodeColors(on: Bool) -> Bool {
        guard codeColors.isOn != on else { return false }
        codeColors.isOn = on
        return true
    }

    /// Tokens of every decoration with code among `placed`, relative to the start of `line`.
    func codeTokens(_ placed: [DecorationStore.Placed], in line: NSRange) -> [[Token]] {
        placed.compactMap(\.decoration.syntax).map { syntax in
            codeColors.tokens(of: syntax.code, language: syntax.language, in: line, text: textView.text) {
                // Also those that are shown now: the colors do not depend on the caret.
                store.decorations(in: syntax.code).filter { $0.decoration.kind == .hide }.map(\.decoration.range).sorted { $0.location < $1.location }
            }
        }
    }

    /// Decorations with code that touch `range`.
    func placedCode(in range: NSRange) -> [DecorationStore.Placed] {
        store.hasCode ? store.decorations(in: range).filter { $0.decoration.syntax != nil } : []
    }

    /// Lines with decorations in `range`: sorted, without gaps between neighbors.
    func decoratedLines(in range: NSRange) -> [NSRange] { store.isEmpty ? [] : lines(of: store.decorations(in: range)) }

    /// The same of these decorations.
    func lines(of placed: [DecorationStore.Placed]) -> [NSRange] {
        var out: [NSRange] = []
        for r in placed.map(\.decoration.range).sorted(by: { $0.location < $1.location }) {
            let a = lines.start(ofLine: lines.line(at: r.location)), last = lines.line(at: max(r.location, NSMaxRange(r) - 1))
            let b = last + 1 < lines.lineCount ? lines.start(ofLine: last + 1) : lines.length
            if let l = out.last, a <= NSMaxRange(l) { out[out.count - 1].length = max(NSMaxRange(l), b) - l.location }
            else { out.append(NSRange(location: a, length: b - a)) }
        }
        return out
    }

    // MARK: Layers

    func set(_ decorations: [Decoration], layer: DecorationStore.LayerID, revision: UInt64) throws {
        // The grid with the unfinished text goes: the text stays in the document, and this layer is for the text before it.
        if let cell = composedCell, cell.table.layer == layer, !decorations.contains(where: { $0.isTable && $0.id == cell.table.id }) { cellEditor?.finishComposition() }
        let hadCode = store.hasCode, change = try store.replace(layer, with: decorations, revision: revision, lines: lines, text: textView.text)
        apply(change)
        // The language of a block or what is code in it may be another one: the lines that look different are found later.
        if hadCode || store.hasCode { editor?.colorsChanged() }
        // A new layer may have another view for a widget that got none.
        widgetsWithoutView = widgetsWithoutView.filter { $0.layer != layer }
        layerRevision = revision
    }

    func clear(_ layer: DecorationStore.LayerID) {
        if composedCell?.table.layer == layer { cellEditor?.finishComposition() }
        apply(store.clear(layer, lines: lines))
    }

    func removeLayers(of plugin: String) {
        if composedCell?.table.layer.plugin == plugin { cellEditor?.finishComposition() }
        apply(store.removeLayers(of: plugin, lines: lines))
    }

    private func apply(_ change: DecorationStore.Change) {
        codeColors.textChanged()
        for id in change.releasedWidgets {
            widgetsWithoutView.remove(id)
            if let widget = widgetViews.removeValue(forKey: id) { release(widget) }
            goneTables += grids[id] == nil ? [] : [id]
        }
        noteTables(in: change.lines)
        redraw(change.lines)
    }

    // MARK: Text and selection

    /// Before the plugins hear of the edit: they answer with layers for the new text. `edited` is in the new text.
    func textEdited(_ edited: NSRange, changeInLength delta: Int, revision: UInt64) {
        codeColors.textChanged()
        outdated = outdated.map { $0.shifted(byEdit: edited, changeInLength: delta) }
        let edits = textView.editsBeingApplied?.map { DecorationStore.Edit($0.range, length: $0.replacement.utf16.count) }
        matchRange = nil
        if let old = chosen { chosen?.caret = NSRange(location: old.caret, length: 0).shifted(byEdit: edited, changeInLength: delta).location }
        staleCells = staleCells.map { $0.shifted(byEdit: edited, changeInLength: delta) }
        farOutdated = farOutdated.map { $0.shifted(byEdit: edited, changeInLength: delta) }
        for i in blocks.indices {
            let old = blocks[i].range
            blocks[i].range = old.shifted(byEdit: edited, changeInLength: delta)
            if blocks[i].range.touches(edited) { blocks[i].wanted = nil }
        }
        if let undo = textView.undoManager, undo.isUndoing || undo.isRedoing {
            historyEdit = (edited, redoneCell)
            redoneCell = nil
        }
        // TextKit asks for the edited paragraph again anyway.
        let gone = store.edit(edits ?? [.init(NSRange(location: edited.location, length: edited.length - delta), length: edited.length)],
                              revision: revision, lines: lines, text: textView.text, table: expected.map { ($0.id, $0.change.grid) })
        noteTables(in: [edited] + gone)
        redraw(gone)
    }

    func selectionChanged() {
        selectionIsNew = true
        showTakenTables()
        flush()
    }

    /// The selection as plugins see it.
    private var selection: PluginSelection {
        if textView.block != nil { return PluginSelection(kind: .block, ranges: textView.blockSegments) }
        let ranges = textView.allSelectionRanges
        return PluginSelection(kind: ranges.count > 1 ? .multi : .linear, ranges: ranges)
    }

    /// Nothing is revealed or hidden until `body` returns.
    func holdingReveal<T>(_ body: () -> T) -> T {
        holds += 1
        defer {
            holds -= 1
            flush()
        }
        return body()
    }

    // MARK: Places of the caret
    //
    // Only for the arrows and the mouse; everything else puts the caret exactly where it was told to.

    /// Where an arrow key that was to put the caret at `target` puts it. Not on a line that takes no place: the caret
    /// would not be seen there. `byRow`: the key goes one row up.
    func arrowStop(from: Int, to target: Int, byRow: Bool = false) -> Int {
        guard !store.isEmpty, !isInPieces(target) else { return target }
        let isForward = target >= from
        var at = store.arrowStop(from: from, to: target, entering: true, byRow: byRow)
        while hasNoPlace(at) {
            let line = lines.line(at: at)
            // Nothing is seen up to the end of the text: only there, for typing.
            guard isForward ? line + 1 < lines.lineCount : line > 0 else { return isForward ? lines.length : 0 }
            let next = isForward ? lines.start(ofLine: line + 1) : NSMaxRange(lines.contentRange(ofLine: line - 1))
            if isInPieces(next) { return next }
            at = store.arrowStop(from: at, to: next, entering: true)
        }
        return at
    }

    /// Both edges of what is hidden around `location`; the same place twice outside of it. An edge where the caret would
    /// not be seen does not count.
    func edges(around location: Int, forCaret: Bool = false) -> (before: Int, after: Int) {
        guard !store.isEmpty, !isInPieces(location) else { return (location, location) }
        let before = store.arrowStop(from: location + 1, to: location), after = store.arrowStop(from: location, to: location)
        guard forCaret, before != after else { return (before, after) }
        if hasNoPlace(after) { return (before, before) }
        return hasNoPlace(before) ? (after, after) : (before, after)
    }

    /// The line at `location` is hidden whole, and stays so with the caret there.
    private func hasNoPlace(_ location: Int) -> Bool {
        guard shownTable(at: NSRange(location: location, length: 0)) == nil, let rect = textView.caretRect(at: location), rect.height < 1 else { return false }
        return !store.isRevealed(byCaretAt: location, lines: lines)
    }

    /// In pieces and shown as text. A line of a table that is a grid keeps the decorations: without them its row would
    /// be left out of the grid, with the other rows still hidden behind it.
    private func isInPieces(_ location: Int) -> Bool {
        let line = lines.contentRange(ofLine: lines.line(at: location))
        return textView.isInPieces(line) && shownTable(at: line) == nil
    }

    /// The source with a view under it (`Decoration.isBelow`) that has `location` in one of its lines.
    func sourceAboveWidget(at location: Int) -> NSRange? { store.isEmpty ? nil : store.sourceAboveWidget(at: location, lines: lines) }

    // MARK: Drawing again

    private func redraw(_ ranges: [NSRange]) {
        guard !ranges.isEmpty else { return }
        outdated += ranges
        flush()
    }

    /// Brings the screen up to date. During an edit TextKit must not hear of another one, so it waits until the edit is over.
    func flush() {
        guard selectionIsNew && holds == 0 || !outdated.isEmpty || tablesAreStale || blocksAreStale else { return }
        guard let storage = textView.textStorage, storage.editedMask.isEmpty, !textView.isLayingOut else {
            guard !flushScheduled else { return }
            flushScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.flushScheduled = false
                self?.flush()
            }
            return
        }
        if selectionIsNew, holds == 0 {
            selectionIsNew = false
            let selection = selection, first = selection.ranges.first ?? NSRange(location: 0, length: 0)
            if let open = openTable, store.table(at: first)?.id != open { openTable = nil }
            if first != matchRange { matchRange = nil }
            outdated += store.select(selection, isMatch: matchRange != nil, openTable: openTable, lines: lines, text: textView.text)
            tablesAreStale = tablesAreStale || store.hasTables || cell != nil
        }
        if holds == 0, tablesAreStale { updateTables() }
        if blocksAreStale { measureBlocks() }
        guard !outdated.isEmpty else { return }
        let changed = Self.joined(outdated, length: lines.length)
        outdated = []
        guard let first = changed.first else { return }
        let anchor = anchor(ifChangedFrom: first.location)
        // One by one: edits reported together become one range from the first to the last.
        // Each in an editing session of its own: at its end TextKit is done with the range. Without one it keeps the range until
        // the next layout, and a letter typed before that would move the caret to the end of the range.
        for r in changed {
            storage.beginEditing()
            storage.edited(.editedAttributes, range: r, changeInLength: 0)
            storage.endEditing()
        }
        // TextKit forgets the layout, but only an edit of the user makes the view ask for a new one.
        textView.needsLayout = true
        editor?.decorationsChanged()
        if let anchor {
            // To the row first, which lays it out. Drawing the old place at once makes TextKit look for it by estimates of
            // the whole text, and in a long one that never ends.
            editor?.scrollRow(at: anchor.offset) { $0.minY - anchor.y }
            // The row may have had to move nowhere: the places are the old ones until the text is drawn.
            textView.layoutViewport()
            editor?.scrollRow(at: anchor.offset) { $0.minY - anchor.y }
        }
    }

    private static func joined(_ ranges: [NSRange], length: Int) -> [NSRange] {
        let sorted = ranges.compactMap { r -> NSRange? in
            let r = NSIntersectionRange(r, NSRange(location: 0, length: length))
            return r.length > 0 ? r : nil
        }.sorted { $0.location < $1.location }
        // Each range costs a pass of TextKit; far more of them than fit on a screen are reported with what is between.
        let gap = sorted.count > 200 ? length : 0
        var out: [NSRange] = []
        for r in sorted {
            if let last = out.last, r.location <= NSMaxRange(last) + gap { out[out.count - 1] = NSUnionRange(last, r) } else { out.append(r) }
        }
        return out
    }

    /// The row that has to stay where it is on the screen when the heights above it change: that of the caret, or the first
    /// one when the caret is not on the screen. nil: nothing above it changes.
    /// Heights above the screen may be estimates: when the first row changes, TextKit learns the real ones and moves the text.
    private func anchor(ifChangedFrom start: Int) -> (offset: Int, y: CGFloat)? {
        // While the width changes, the editor keeps the row at the top itself.
        guard textView.window != nil, textView.topToPutBack == nil else { return nil }
        let visible = textView.visibleRect, rows = textView.rows(in: visible)
        guard let top = rows.first else { return nil }
        // The cell grows below the caret, or together with it: the top of the grid is what stays.
        let caret = activeCell?.range.location ?? textView.selectedRange().location
        let line = lines.start(ofLine: lines.line(at: min(caret, lines.length)))
        let row = rows.first { $0.range.location == line } ?? rows.first { NSLocationInRange(caret, $0.range) } ?? top
        return start < row.range.location || start == top.range.location && start > 0 ? (row.range.location, row.minY - visible.minY) : nil
    }

    // MARK: Blocks and rules

    /// Under the text and the selection. From the rows as they are drawn, so that blocks move together with their text.
    func drawBlocks(in dirty: NSRect) {
        let rows = textView.drawnRows
        guard rows.contains(where: { $0.look != nil }) else { return }
        let origin = textView.textContainerOrigin.x, padding = textView.textContainer?.lineFragmentPadding ?? 0
        let column = textView.column
        /// Edges of the text, and how far the backgrounds go beyond them.
        func edges(_ wide: TextColumn.Wide?) -> (left: CGFloat, right: CGFloat, around: CGFloat) {
            guard let column else { return (origin + padding, textView.bounds.maxX - origin - padding, padding) }
            let left = column.x + (wide?.shift ?? 0)
            return (left, left + (wide?.width ?? column.width), min(5, column.margin))
        }
        func fill(_ rect: NSRect, _ token: UInt32) {
            guard let color = Theme.color(token: token), rect.intersects(dirty) else { return }
            color.setFill()
            rect.fill(using: .sourceOver)
        }
        // Level by level, rows of one look together: between two transparent rectangles there would be a seam.
        for level in 0..<(rows.map { $0.look?.blocks.count ?? 0 }.max() ?? 0) {
            var i = rows.startIndex
            while i < rows.endIndex {
                guard let blocks = rows[i].look?.blocks, level < blocks.count else { i += 1; continue }
                let block = blocks[level], first = i, wide = rows[i].look?.wide
                while i < rows.endIndex, let look = rows[i].look, level < look.blocks.count, look.blocks[level] == block, look.wide == wide {
                    // Another block, as in two blocks of code one after the other.
                    if i > first, rows[i].isFirst, look.reach(level)?.starts == true { break }
                    i += 1
                }
                let last = rows[i - 1], start = rows[first].look?.reach(level), end = last.look?.reach(level)
                // The room above and below the rows between them is a part of the block, too.
                let isTop = rows[first].isFirst, isBottom = last.isLast
                let y = (rows[first].minY - (isTop ? start?.above ?? 0 : 0)).rounded()
                let height = (last.maxY + (isBottom ? end?.below ?? 0 : 0)).rounded() - y
                let (left, right, around) = edges(wide)
                if let radius = block.radius {
                    let box = NSRect(x: left + block.x, y: y, width: right - left - block.x - block.right, height: height)
                    if let color = Theme.color(token: block.background), box.intersects(dirty) {
                        color.setFill()
                        Self.path(box, radius: radius, top: isTop && start?.starts == true, bottom: isBottom && end?.ends == true).fill()
                    }
                } else {
                    fill(NSRect(x: left - around + block.x, y: y, width: right - left + 2 * around - block.x, height: height), block.background)
                }
                fill(NSRect(x: left + block.x, y: y, width: ParagraphLook.barWidth, height: height), block.bar)
            }
        }
        for row in rows {
            guard let look = row.look else { continue }
            if row.isLast {
                let (left, right, _) = edges(look.wide)
                for rule in look.rules {
                    fill(NSRect(x: left + rule.x, y: (row.maxY + rule.below).rounded(), width: right - left - rule.x - rule.right, height: rule.width), rule.color)
                }
            }
            for w in look.widgets where w.kind == .rule && NSLocationInRange(row.paragraph.location + w.at, row.range) {
                let (left, right, _) = edges(look.wide), x = left + look.indent
                fill(NSRect(x: x, y: (row.minY + (row.height - look.ruleWidth + 1) / 2).rounded(), width: right - x - look.tail, height: look.ruleWidth), Decoration.Color.quoteBar.rawValue)
            }
        }
    }

    /// Only the corners at the edges of the block are round: the rest of it may be above or below the screen.
    private static func path(_ box: NSRect, radius: CGFloat, top: Bool, bottom: Bool) -> NSBezierPath {
        let r = min(radius, box.width / 2, box.height / 2)
        guard r > 0, top || bottom else { return NSBezierPath(rect: box) }
        let path = NSBezierPath(), (a, b) = (top ? r : 0, bottom ? r : 0)
        path.move(to: NSPoint(x: box.minX, y: box.minY + a))
        path.appendArc(from: NSPoint(x: box.minX, y: box.minY), to: NSPoint(x: box.midX, y: box.minY), radius: a)
        path.appendArc(from: NSPoint(x: box.maxX, y: box.minY), to: NSPoint(x: box.maxX, y: box.midY), radius: a)
        path.appendArc(from: NSPoint(x: box.maxX, y: box.maxY), to: NSPoint(x: box.midX, y: box.maxY), radius: b)
        path.appendArc(from: NSPoint(x: box.minX, y: box.maxY), to: NSPoint(x: box.minX, y: box.midY), radius: b)
        path.close()
        return path
    }

    // MARK: Width

    /// Wide blocks of text (`Decoration.isWide`) TextKit has asked for, with the width of their longest lines.
    private struct Block {
        var range: NSRange
        /// nil: the text has changed.
        var wanted: CGFloat?
        /// What its paragraphs were laid out with.
        var shown: CGFloat
    }
    private var blocks: [Block] = []
    private var measure: (font: NSFont, lines: LineMeasure)?
    private var blocksAreStale: Bool { blocks.contains { $0.wanted == nil } }

    /// The width the longest line of the block needs, in steps: a letter typed there does not move the block.
    func width(ofBlock range: NSRange) -> CGFloat {
        if let known = blocks.first(where: { $0.range == range })?.wanted { return known }
        let new = measured(range)
        let old = blocks.filter { NSIntersectionRange($0.range, range).length > 0 }
        blocks.removeAll { NSIntersectionRange($0.range, range).length > 0 }
        blocks.append(Block(range: range, wanted: new, shown: new))
        // The rest of its lines have the old width.
        if old.contains(where: { $0.shown != new }) { redrawLater(range) }
        return new
    }

    private func measured(_ range: NSRange) -> CGFloat {
        let decorations = store.decorations(in: NSRange(location: range.location, length: 1)).map(\.decoration)
        let styles = decorations.filter { $0.kind == .style }
        let text = textView.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        let scale = styles.reduce(1) { $0 * ($1.fontScale > 0 ? CGFloat($1.fontScale) : 1) }
        let base = styles.contains { $0.styles.contains(.mono) } ? editor?.styler.mono ?? text : text
        let font = scale == 1 ? base : NSFont(descriptor: base.fontDescriptor, size: text.pointSize * scale) ?? base
        if measure?.font != font { measure = (font, LineMeasure(font: font, tab: textView.defaultParagraphStyle?.defaultTabInterval ?? 0)) }
        var padding: CGFloat = 0
        for block in decorations where block.kind == .block { padding += CGFloat(block.layout?.padX ?? 0) * text.pointSize * 2 }
        let widest = measure?.lines.widest(in: textView.text, NSIntersectionRange(range, NSRange(location: 0, length: textView.text.length)), enough: TextColumn.widest) ?? 0
        return min(TextColumn.widest, ceil((widest + padding + 1 + (editor?.lineBreakLabelWidth ?? 0)) / 64) * 64)
    }

    /// Blocks with a changed text.
    private func measureBlocks() {
        for i in blocks.indices.reversed() where blocks[i].wanted == nil {
            let known = blocks[i].range
            guard let d = store.decorations(in: known).first(where: { $0.decoration.kind == .block && $0.decoration.isWide })?.decoration else { blocks.remove(at: i); continue }
            let new = measured(d.range)
            if new != blocks[i].shown { outdated.append(d.range) }
            blocks[i] = Block(range: d.range, wanted: new, shown: new)
        }
    }

    private func redrawLater(_ range: NSRange) {
        outdated.append(range)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.flushScheduled = false
            self?.flush()
        }
    }

    /// Blocks far from the screen that got another place.
    private var farOutdated: [NSRange] = []
    private var farIsScheduled = false

    /// There is more or less room for the blocks, and TextKit does not lay them out anew by itself: their place is a part of
    /// their paragraphs, and without wrapping the container always has the same width. `old`: the column before.
    /// Only those that change are laid out: at once near the screen, the others after the last of the changes.
    func roomChanged(from old: TextColumn?) {
        guard !store.isEmpty else { return }
        let column = textView.column, whole = NSRange(location: 0, length: lines.length)
        var changed: [NSRange] = []
        for p in store.decorations(in: whole) {
            let d = p.decoration
            guard d.kind == .widget && (d.isTable || d.widgetKind == .custom) || d.kind == .block && d.isWide, !p.isRevealed else { continue }
            if let column, let old {
                // What is in the column is laid out anew together with its text.
                guard d.isWide else { continue }
                let wanted: CGFloat
                if d.kind == .block {
                    // The others have never been laid out.
                    guard let known = blocks.first(where: { $0.range == d.range })?.wanted else { continue }
                    wanted = known
                } else if d.isTable {
                    guard let grid = grids[DecorationStore.WidgetID(layer: p.layer, id: d.id)] else { continue }
                    let before = grid.currentSize
                    if grid.size(in: column.room) != before { changed.append(d.range); continue }
                    wanted = before.width
                } else { wanted = CGFloat(d.widgetWidth) }
                guard old.place(ofBlock: wanted) != column.place(ofBlock: wanted) else { continue }
            }
            changed.append(d.range)
        }
        guard !changed.isEmpty else { return }
        let near = textView.drawnRows.first.map { first in
            NSUnionRange(first.paragraph, textView.drawnRows.last?.paragraph ?? first.paragraph)
        } ?? NSRange(location: 0, length: 0)
        farOutdated += changed.filter { !$0.touches(near) }
        redraw(changed.filter { $0.touches(near) })
        guard !farOutdated.isEmpty, !farIsScheduled else { return }
        farIsScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.farIsScheduled = false
            let far = self.farOutdated
            self.farOutdated = []
            self.redraw(far)
        }
    }

    // MARK: Widgets

    /// The widget the host draws under `point`, in the coordinates of the text view.
    func widget(at point: NSPoint) -> ParagraphLook.Widget? {
        guard !store.isEmpty, let row = textView.drawnRows.first(where: { $0.minY <= point.y && point.y < $0.maxY }), let look = row.look else { return nil }
        return look.widgets.first { rect(of: $0, inParagraphAt: row.paragraph.location)?.contains(point) == true }
    }

    func rect(of widget: ParagraphLook.Widget, inParagraphAt start: Int) -> NSRect? {
        guard let manager = textView.textLayoutManager, let content = manager.textContentManager,
              let at = content.location(content.documentRange.location, offsetBy: start + widget.at),
              let fragment = manager.textLayoutFragment(for: at) else { return nil }
        let r = fragment.frameForTextAttachment(at: at), origin = textView.textContainerOrigin
        guard !r.isEmpty, r.minX.isFinite, r.minY.isFinite, r.width.isFinite, r.height.isFinite else { return nil }
        return r.offsetBy(dx: fragment.layoutFragmentFrame.minX + origin.x, dy: fragment.layoutFragmentFrame.minY + origin.y - widget.lift)
    }

    func used(_ widget: ParagraphLook.Widget) {
        Document.widgetHost?.widgetUsed(widget.id, in: document, action: widget.isChecked ? 0 : 1)
    }

    /// Views of CUSTOM widgets. One lives until its widget goes from the layer, also while it is not on the screen.
    private var widgetViews: [DecorationStore.WidgetID: PluginWidgetView] = [:]
    /// The plugin has none for them: it is not asked again on every layout.
    private var widgetsWithoutView: Set<DecorationStore.WidgetID> = []
    private var widgetsRequested: Set<DecorationStore.WidgetID> = []

    /// Called after every layout of the visible text.
    func placeViews() {
        guard !store.isEmpty || !widgetViews.isEmpty || !grids.isEmpty else { textView.leastHeight = 0; return }
        var shown: Set<DecorationStore.WidgetID> = [], lastParagraph = -1
        for row in textView.drawnRows where row.paragraph.location != lastParagraph {
            lastParagraph = row.paragraph.location
            for w in row.look?.widgets ?? [] where w.kind == .table {
                shown.insert(w.id)
                guard let grid = grids[w.id], let frame = rect(of: w, inParagraphAt: row.paragraph.location) else { continue }
                grid.place(at: frame, visible: textView.visibleRect)
                if grid.superview !== textView { textView.addSubview(grid) }
                if grid.isHidden { grid.isHidden = false }
                if cell?.table == w.id { placeCellEditor() }
            }
            for w in row.look?.widgets ?? [] where w.kind == .custom {
                shown.insert(w.id)
                place(w.id, at: rect(of: w, inParagraphAt: row.paragraph.location))
            }
        }
        for row in textView.drawnRows where row.isLast {
            for w in row.look?.under ?? [] {
                shown.insert(w.id)
                place(w.id, at: frame(of: w, under: row))
            }
        }
        let last = textView.drawnRows.last
        textView.leastHeight = last?.look?.under.isEmpty == false ? (last?.bottom ?? 0) + textView.textContainerInset.height : 0
        for (id, grid) in grids where !shown.contains(id) && !grid.isHidden {
            // The view with the focus has to stay visible, or it would lose it: it is only moved away with its row.
            if cell?.table == id, grid.superview != nil { continue }
            grid.isHidden = true
        }
        for (id, widget) in widgetViews where !shown.contains(id) {
            if let view = widget.view as? NSView, !view.isHidden { view.isHidden = true }
        }
    }

    private func place(_ id: DecorationStore.WidgetID, at frame: NSRect?) {
        guard let view = widgetViews[id]?.view as? NSView else { return request(id) }
        guard let frame else { return }
        if view.superview !== textView { textView.addSubview(view) }
        if view.frame != frame { view.frame = frame }
        if view.isHidden { view.isHidden = false }
    }

    /// As wide as the same view is in place of its source.
    private func frame(of w: ParagraphLook.Under, under row: DrawnRow) -> NSRect {
        var left = textView.textContainerOrigin.x + (textView.textContainer?.lineFragmentPadding ?? 0)
        var room = editor?.styler.visibleWidth() ?? textView.bounds.width - 2 * left
        if let column = textView.column {
            let wide = w.isWide ? column.place(ofBlock: w.width) : nil
            (left, room) = (column.x + (wide?.shift ?? 0), wide?.width ?? column.width)
        }
        room = max(1, room - w.x - w.right)
        return NSRect(x: left + w.x, y: row.maxY + w.below, width: w.width > 0 ? min(w.width, room) : room, height: w.height)
    }

    /// Not during the layout: the code of the plugin may ask for the text or change it.
    private func request(_ id: DecorationStore.WidgetID) {
        guard Document.widgetHost != nil, !widgetsWithoutView.contains(id), widgetsRequested.insert(id).inserted else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.isShown(id), let host = Document.widgetHost else { self.widgetsRequested.remove(id); return }
            host.makeWidgetView(id, in: self.document) { [weak self] widget in
                guard let self else {
                    if let widget { host.releaseWidgetView(widget) { ($0 as? NSView)?.removeFromSuperview() } }
                    return
                }
                self.widgetsRequested.remove(id)
                guard let widget else { self.widgetsWithoutView.insert(id); return }
                // Making it, the plugin may have changed the layer.
                guard widget.view is NSView, self.store.hasWidget(id) else { self.release(widget); return }
                self.widgetViews[id] = widget
                self.placeViews()
            }
        }
    }

    // MARK: Tables

    /// Grids asked for so far. One lives until its table goes from the layer.
    private var grids: [DecorationStore.WidgetID: TableGridView] = [:]
    private var goneTables: [DecorationStore.WidgetID] = []
    /// Where cells may look different.
    private var staleCells: [NSRange] = []
    private var tablesAreStale = false
    private var stylesAreStale = false
    /// The one with the cursor, as it is on the screen now.
    private var cell: TableCell?
    private(set) var cellEditor: TableCellEditor?
    /// The cell the cursor went to: the missing cells of a row are all in one place of the text. Not its number: that is another
    /// cell once the table has more or fewer columns.
    private var chosen: (cell: Place, caret: Int)?
    private struct Place {
        var row: Int, column: Int

        init(row: Int, column: Int) { (self.row, self.column) = (row, column) }
        init(_ index: Int, of grid: TableGrid) { self.init(row: index / grid.columns, column: index % grid.columns) }

        /// nil: the grid has no such cell.
        func index(in grid: TableGrid) -> Int? { row < grid.rows && column < grid.columns ? row * grid.columns + column : nil }
    }
    /// The user asked for the source of this table with the mouse.
    private var openTable: DecorationStore.WidgetID?
    /// The current match of a search, while it is selected.
    private var matchRange: NSRange?
    /// The edit of a cell being made.
    private var expected: (id: DecorationStore.WidgetID, change: TableGrid.Change)?
    /// What Undo or Redo changed last.
    var historyEdit: (range: NSRange, cell: HistoryCell?)?
    /// The cell of the edit that Redo makes next.
    var redoneCell: HistoryCell?
    /// Where the text of the composition will go, or a finished one has just gone.
    private var composedCell: TableCell? { cellEditor?.isComposing == true ? cell : nil }

    var hasTables: Bool { store.hasTables }

    /// The table shown as a grid that `range` touches.
    func shownTable(at range: NSRange) -> DecorationStore.PlacedTable? {
        store.table(at: range).flatMap { $0.isRevealed ? nil : $0 }
    }

    /// The first grid an arrow meets on its way.
    func firstTable(on way: NSRange, forward: Bool) -> DecorationStore.PlacedTable? {
        let found = store.decorations(in: NSRange(location: way.location, length: way.length + 1)).filter { $0.decoration.isTable && !$0.isRevealed }
        guard let d = forward ? found.first : found.last else { return nil }
        return store.table(DecorationStore.WidgetID(layer: d.layer, id: d.decoration.id))
    }

    /// The cell with the cursor of the main text view. The edges of a table are in its first and last cells.
    var activeCell: TableCell? {
        guard store.hasTables, !textView.hasMultiSelection else { return nil }
        let selection = textView.selectedRange()
        guard matchRange != selection || selection.length == 0, let table = shownTable(at: selection), table.id != openTable,
              table.range.location <= selection.location, NSMaxRange(selection) <= NSMaxRange(table.range) else { return nil }
        let base = table.range.location
        let known = expected?.id == table.id ? expected?.change.cell : chosen.flatMap { $0.caret == selection.location ? $0.cell.index(in: table.grid) : nil }
        guard let index = table.grid.cell(at: NSRange(location: selection.location - base, length: selection.length), known: known, in: textView.text, at: base) else { return nil }
        return TableCell(table: table.id, range: table.range, grid: table.grid, index: index,
                         shown: table.grid.shown(index, selection: selection, in: textView.text, at: base))
    }

    /// The next caret goes to this cell of the table.
    func choose(_ index: Int, of grid: TableGrid) { nextCell = Place(index, of: grid) }
    func choose(row: Int, column: Int) { nextCell = Place(row: row, column: column) }
    private var nextCell: Place?

    /// The same for a plugin that has just put the caret there; its new layer may not have come yet. False: there is no one
    /// caret, or the table is of another plugin.
    func setCursor(row: Int, column: Int, of plugin: String) -> Bool {
        guard !textView.hasMultiSelection else { return false }
        let selection = textView.selectedRange()
        if let table = store.table(at: selection), table.id.layer.plugin != plugin { return false }
        chosen = (Place(row: row, column: column), selection.location)
        // The selection is the same, and the cell may be another one.
        selectionChanged()
        return true
    }

    /// Called by the text view for every new selection.
    func caretMoved() {
        let caret = textView.selectedRange().location
        if let next = nextCell { chosen = (next, caret) } else if let expected { chosen = (Place(expected.change.cell, of: expected.change.grid), caret) } else if chosen?.caret != caret { chosen = nil }
        nextCell = nil
    }

    /// The edit about to be made in a cell, and nil after it.
    func expect(_ change: TableGrid.Change?, in table: DecorationStore.WidgetID) { expected = change.map { (table, $0) } }

    /// The selection that comes next is a match of a search: a table with it shows its source.
    func selectingMatch(_ range: NSRange) { matchRange = range }

    /// Shows the source of a table until the cursor leaves it.
    private func open(_ id: DecorationStore.WidgetID) {
        cellEditor?.finishComposition()
        openTable = id
        selectionIsNew = true
        flush()
    }

    private func noteTables(in ranges: [NSRange]) {
        guard store.hasTables || !grids.isEmpty || cell != nil, !ranges.isEmpty || !goneTables.isEmpty else { return }
        staleCells += ranges
        tablesAreStale = true
    }

    /// The font, the colors or the tab width are others.
    func stylesChanged() {
        style = nil
        blocks = []
        measure = nil
        guard !grids.isEmpty else { return }
        stylesAreStale = true
        tablesAreStale = true
        flush()
    }

    /// Only the background of the editor is another: the tables draw it and the colors that depend on it, their cells stay as they are.
    func backgroundChanged() {
        style = nil
        for grid in grids.values { grid.needsDisplay = true }
        cellEditor?.needsDisplay = true
    }

    private var style: TableGridView.Style?
    var cellStyle: TableGridView.Style {
        if let style { return style }
        let font = textView.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        let new = TableGridView.Style(styler: editor?.styler ?? DecorationStyler(mono: font) { 0 }, font: font, color: textView.textColor ?? .textColor,
                                      background: textView.backgroundColor)
        style = new
        return new
    }

    private var textHasFocus: Bool { textView.window?.isKeyWindow == true && textView.hasTextFocus }

    /// Of a selected table: the same as the plain selection of the text around it.
    var selectionColor: NSColor { textHasFocus ? textView.selectionColor : .unemphasizedSelectedTextBackgroundColor }

    func selectionColorChanged() {
        cellEditor?.selectedTextAttributes[.backgroundColor] = textView.selectionColor
        cellEditor?.needsDisplay = true
        focusChanged()
    }

    /// The window or the text became active or stopped being it: selected tables have another color.
    func focusChanged() {
        for grid in grids.values where grid.isTaken { grid.needsDisplay = true }
    }

    /// TextKit asks how much place a grid takes. Its view is made then, so tables far from the screen have none.
    func tableSize(_ id: DecorationStore.WidgetID, room: CGFloat) -> NSSize? { grid(for: id)?.size(in: room) }

    private func grid(for id: DecorationStore.WidgetID) -> TableGridView? {
        if let known = grids[id] { return known }
        guard let table = store.table(id) else { return nil }
        let new = TableGridView(id: id, grid: table.grid, owner: self)
        grids[id] = new
        update(new, table, changed: nil)
        return new
    }

    private func update(_ grid: TableGridView, _ table: DecorationStore.PlacedTable, changed: [NSRange]?) {
        let active = cell.flatMap { cell -> TableGridView.Active? in
            guard cell.table == table.id else { return nil }
            let composed = cellEditor.flatMap { $0.isComposing ? NSAttributedString(attributedString: $0.attributedString()) : nil }
            return .init(cell: cell.index, shown: cell.shown, composed: composed)
        }
        grid.update(table.grid, start: table.range.location, active: active, changed: changed, isRestyled: stylesAreStale, text: textView.text, style: cellStyle, cuts: { [textView] in (textView.textStorage as? ZSoftTextStorage)?.boundaries(inside: $0).map(\.intValue) ?? [] }) { range in
            store.decorations(in: range).map(\.decoration).filter { $0.kind == .style || $0.kind == .hide || $0.text != nil }
        }
    }

    /// Brings the grids and the editor of the cell in line with the text and the selection.
    private func updateTables() {
        tablesAreStale = false
        for id in goneTables where !store.hasWidget(id) {
            guard let grid = grids.removeValue(forKey: id) else { continue }
            if cell?.table == id { leaveCell() }
            grid.removeFromSuperview()
        }
        goneTables = []
        // An input method keeps its cell until it is done.
        if cellEditor?.isComposing != true || activeCell?.table != cell?.table {
            let new = activeCell
            if let old = cell, old.table != new?.table, let grid = grids[old.table], let table = store.table(old.table) {
                cell = nil
                redrawIfResized(grid, table) { update(grid, table, changed: []) }
            }
            cell = new
        } else if let now = activeCell, let old = cell {
            // The text above may have changed.
            cell = now
            cell?.index = old.index
        }
        let changed = staleCells
        staleCells = []
        for (id, grid) in grids {
            guard let table = store.table(id) else { continue }
            let isNear = changed.contains { $0.location <= NSMaxRange(table.range) && NSMaxRange($0) >= table.range.location }
            guard isNear || stylesAreStale || cell?.table == id || grid.start != table.range.location else { continue }
            redrawIfResized(grid, table) { update(grid, table, changed: changed) }
        }
        stylesAreStale = false
        showCell()
        showTakenTables()
    }

    /// The text gets another place for a grid that has another size now.
    private func redrawIfResized(_ grid: TableGridView, _ table: DecorationStore.PlacedTable, _ change: () -> Void) {
        let old = grid.currentSize
        change()
        guard grid.currentSize != old, !table.isRevealed else { return }
        let line = lines.line(at: table.range.location), start = lines.start(ofLine: line)
        outdated.append(NSRange(location: start, length: (line + 1 < lines.lineCount ? lines.start(ofLine: line + 1) : lines.length) - start))
    }

    private func showCell() {
        guard let cell, let grid = grid(for: cell.table) else { return leaveCell() }
        let editor = cellEditor ?? TableCellEditor(owner: textView)
        cellEditor = editor
        if editor.superview !== grid { grid.addSubview(editor) }
        var typing: [NSAttributedString.Key: Any] = [.font: cellStyle.font, .foregroundColor: cellStyle.color]
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = switch cell.grid.alignments[cell.column] { case .center: .center; case .right: .right; default: .left }
        typing[.paragraphStyle] = paragraph
        if grid.superview == nil { textView.addSubview(grid) }
        // A hidden view gets no focus. It is put in its place after the layout.
        if grid.isHidden { grid.isHidden = false }
        editor.insertionPointColor = textView.insertionPointColor
        editor.selectedTextAttributes[.backgroundColor] = textView.selectionColor
        placeCellEditor()
        editor.cellFont = cellStyle.font
        editor.show(grid.attributedText(of: cell.index), at: cell.shown, selection: textView.selectedRange(), typing: typing)
        editor.needsDisplay = true
        takeFocus()
    }

    private func placeCellEditor() {
        guard let cell, let editor = cellEditor, let grid = editor.superview as? TableGridView, grid.id == cell.table else { return }
        let frame = grid.textRect(of: cell.index)
        if editor.frame != frame { editor.frame = frame }
    }

    /// Only from the text: a search field or a terminal keeps the focus.
    func takeFocus() {
        guard cell != nil, let editor = cellEditor, let window = textView.window, window.firstResponder === textView else { return }
        window.makeFirstResponder(editor)
    }

    private func leaveCell() {
        cell = nil
        guard let editor = cellEditor, editor.superview != nil else { return }
        if let window = textView.window, window.firstResponder === editor { window.makeFirstResponder(textView) }
        editor.removeFromSuperview()
    }

    /// The letters an input method has not finished may need another line.
    func compositionChanged() {
        guard let cell else { return }
        staleCells.append(cell.shown)
        tablesAreStale = true
        flush()
    }

    /// Accepts what an input method has not finished in a cell. Returns the edit of the document it was: places after it moved.
    func finishCellComposition() -> [TextEdit] {
        guard let editor = cellEditor, editor.isComposing else { return [] }
        let before = textView.text.copy() as! NSString
        editor.finishComposition()
        let edit = CellText.difference(before, textView.text)
        return edit.range.length == 0 && edit.replacement.isEmpty ? [] : [edit]
    }

    /// A selection made in the text takes a table whole, also while the button is still down.
    private func showTakenTables() {
        guard !grids.isEmpty else { return }
        let ranges = textView.hasMultiSelection ? [] : [textView.selectedRange()].filter { $0.length > 0 }
        for (id, grid) in grids {
            guard !ranges.isEmpty, let table = store.table(id) else { grid.isTaken = false; continue }
            grid.isTaken = ranges.contains { NSIntersectionRange($0, table.range).length > 0 } && activeCell?.table != id
        }
    }

    // MARK: Places in a grid

    /// Of a character in a cell, in the coordinates of the text view; nil when its table is not shown as a grid.
    func caretRectInTable(at location: Int) -> NSRect? {
        guard store.hasTables, !textView.isLayingOut, let table = shownTable(at: NSRange(location: location, length: 0)), let grid = grids[table.id],
              grid.superview === textView, !grid.isHidden else { return nil }
        if let cell, cell.table == table.id, let editor = cellEditor, editor.superview === grid, cell.shown.location <= location, location <= NSMaxRange(cell.shown) {
            return textView.convert(editor.caretRect(at: location), from: editor)
        }
        guard let i = table.grid.cell(at: NSRange(location: location - table.range.location, length: 0), in: textView.text, at: table.range.location) else { return nil }
        var r = textView.convert(grid.textRect(of: i), from: grid)
        r.size.width = 0
        return r
    }

    /// The place under or above `x` of the text view in the cell with the cursor, in its first or last line.
    func location(x: CGFloat, inFirstLine: Bool) -> Int? {
        flush()
        guard cell != nil, let editor = cellEditor, editor.superview != nil else { return nil }
        let height = editor.caretRect(at: editor.place.location).height
        return editor.location(at: NSPoint(x: editor.convert(NSPoint(x: x, y: 0), from: textView).x, y: inFirstLine ? height / 2 : editor.bounds.maxY - height / 2))
    }

    func column(x: CGFloat, of table: DecorationStore.PlacedTable) -> Int? {
        guard let grid = grids[table.id], grid.superview === textView else { return nil }
        return grid.cell(at: NSPoint(x: x - grid.frame.minX, y: 0)) % table.grid.columns
    }

    func headerHeight(of row: DrawnRow) -> CGFloat? {
        row.look?.widgets.first { $0.kind == .table }.flatMap { grids[$0.id]?.headerHeight }
    }

    // MARK: Mouse in a grid

    func press(_ event: NSEvent, in grid: TableGridView) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let index = grid.cell(at: grid.convert(event.locationInWindow, from: nil))
        if flags.contains(.option) || flags.contains(.command) {
            // Columns of the source, or one more caret: both need the source.
            enter(index, of: grid)
            open(grid.id)
            textView.window?.makeFirstResponder(textView)
            textView.layoutViewport()
            return textView.mouseDown(with: event)
        }
        if flags.contains(.shift), cell?.table != grid.id { return textView.mouseDown(with: event) }
        if !(flags.contains(.shift) && cell?.index == index) { enter(index, of: grid) }
        cellEditor?.track(event)
    }

    /// Puts the cursor into the cell and gives it the focus.
    func enter(_ index: Int, of grid: TableGridView) {
        cellEditor?.finishComposition()
        guard let table = store.table(grid.id), !table.isRevealed, table.grid.cells.indices.contains(index) else { return }
        MainActor.assumeIsolated { CompletionController.shared.close(for: textView) }
        if cell?.table != grid.id || cell?.index != index {
            textView.collapseMultiSelection()
            choose(index, of: table.grid)
            textView.setSelectedRange(NSRange(location: table.range.location + NSMaxRange(table.grid.cells[index].range), length: 0))
            selectionIsNew = true
            flush()
        }
        if let editor = cellEditor, editor.superview != nil { textView.window?.makeFirstResponder(editor) }
    }

    func menu(for event: NSEvent, in grid: TableGridView) -> NSMenu? {
        let index = grid.cell(at: grid.convert(event.locationInWindow, from: nil))
        if cell?.table != grid.id || cell?.index != index { enter(index, of: grid) }
        return cellEditor?.menu(for: event)
    }

    private func isShown(_ id: DecorationStore.WidgetID) -> Bool {
        store.hasWidget(id) && textView.drawnRows.contains { row in
            guard let look = row.look else { return false }
            return look.widgets.contains { $0.id == id } || look.under.contains { $0.id == id }
        }
    }

    private func release(_ widget: PluginWidgetView) {
        let remove = { (view: AnyObject) in _ = (view as? NSView)?.removeFromSuperview() }
        // Without a runtime (tests) there is nobody to tell.
        if let host = Document.widgetHost { host.releaseWidgetView(widget, remove: remove) } else if let view = widget.view { remove(view) }
    }
}
