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

    /// Decorations of the paragraph at `range`. None in a very long line: TextKit has it in pieces.
    func placed(in range: NSRange) -> [DecorationStore.Placed] {
        guard !store.isEmpty, lines.contentRange(ofLine: lines.line(at: range.location)).length <= ZSoftLongLine else { return [] }
        return store.decorations(in: range)
    }

    /// Lines with decorations in `range`: sorted, without gaps between neighbors.
    func decoratedLines(in range: NSRange) -> [NSRange] {
        guard !store.isEmpty else { return [] }
        var out: [NSRange] = []
        for r in store.decorations(in: range).map(\.decoration.range).sorted(by: { $0.location < $1.location }) {
            let a = lines.start(ofLine: lines.line(at: r.location)), last = lines.line(at: max(r.location, NSMaxRange(r) - 1))
            let b = last + 1 < lines.lineCount ? lines.start(ofLine: last + 1) : lines.length
            if let l = out.last, a <= NSMaxRange(l) { out[out.count - 1].length = max(NSMaxRange(l), b) - l.location }
            else { out.append(NSRange(location: a, length: b - a)) }
        }
        return out
    }

    // MARK: Layers

    func set(_ decorations: [Decoration], layer: DecorationStore.LayerID, revision: UInt64) throws {
        apply(try store.replace(layer, with: decorations, revision: revision, lines: lines))
        // A new layer may have another view for a widget that got none.
        widgetsWithoutView = widgetsWithoutView.filter { $0.layer != layer }
        layerRevision = revision
    }

    func clear(_ layer: DecorationStore.LayerID) { apply(store.clear(layer, lines: lines)) }

    func removeLayers(of plugin: String) { apply(store.removeLayers(of: plugin, lines: lines)) }

    private func apply(_ change: DecorationStore.Change) {
        for id in change.releasedWidgets {
            widgetsWithoutView.remove(id)
            if let widget = widgetViews.removeValue(forKey: id) { release(widget) }
        }
        redraw(change.lines)
    }

    // MARK: Text and selection

    /// Before the plugins hear of the edit: they answer with layers for the new text. `edited` is in the new text.
    func textEdited(_ edited: NSRange, changeInLength delta: Int, revision: UInt64) {
        outdated = outdated.map { $0.shifted(byEdit: edited, changeInLength: delta) }
        let edits = textView.editsBeingApplied?.map { DecorationStore.Edit($0.range, length: $0.replacement.utf16.count) }
        // TextKit asks for the edited paragraph again anyway.
        redraw(store.edit(edits ?? [.init(NSRange(location: edited.location, length: edited.length - delta), length: edited.length)],
                          revision: revision, lines: lines))
    }

    func selectionChanged() {
        selectionIsNew = true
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
    /// would not be seen there.
    func arrowStop(from: Int, to target: Int) -> Int {
        guard !store.isEmpty, !isInLongLine(target) else { return target }
        let isForward = target >= from
        var at = store.arrowStop(from: from, to: target)
        while hasNoPlace(at) {
            let line = lines.line(at: at)
            // Nothing is seen up to the end of the text: only there, for typing.
            guard isForward ? line + 1 < lines.lineCount : line > 0 else { return isForward ? lines.length : 0 }
            let next = isForward ? lines.start(ofLine: line + 1) : NSMaxRange(lines.contentRange(ofLine: line - 1))
            if isInLongLine(next) { return next }
            at = store.arrowStop(from: at, to: next)
        }
        return at
    }

    /// Both edges of what is hidden around `location`; the same place twice outside of it. An edge where the caret would
    /// not be seen does not count.
    func edges(around location: Int, forCaret: Bool = false) -> (before: Int, after: Int) {
        guard !store.isEmpty, !isInLongLine(location) else { return (location, location) }
        let before = store.arrowStop(from: location + 1, to: location), after = store.arrowStop(from: location, to: location)
        guard forCaret, before != after else { return (before, after) }
        if hasNoPlace(after) { return (before, before) }
        return hasNoPlace(before) ? (after, after) : (before, after)
    }

    /// The line at `location` is hidden whole, and stays so with the caret there.
    private func hasNoPlace(_ location: Int) -> Bool {
        guard let rect = textView.caretRect(at: location), rect.height < 1 else { return false }
        return !store.isRevealed(byCaretAt: location, lines: lines)
    }

    private func isInLongLine(_ location: Int) -> Bool { lines.contentRange(ofLine: lines.line(at: location)).length > ZSoftLongLine }

    // MARK: Drawing again

    private func redraw(_ ranges: [NSRange]) {
        guard !ranges.isEmpty else { return }
        outdated += ranges
        flush()
    }

    /// Brings the screen up to date. During an edit TextKit must not hear of another one, so it waits until the edit is over.
    func flush() {
        guard selectionIsNew && holds == 0 || !outdated.isEmpty else { return }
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
            outdated += store.select(selection, lines: lines)
        }
        guard !outdated.isEmpty else { return }
        let changed = Self.joined(outdated, length: lines.length)
        outdated = []
        guard let first = changed.first else { return }
        let anchor = anchor(ifChangedFrom: first.location)
        // One by one: edits reported together become one range from the first to the last.
        for r in changed { storage.edited(.editedAttributes, range: r, changeInLength: 0) }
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
    private func anchor(ifChangedFrom start: Int) -> (offset: Int, y: CGFloat)? {
        guard textView.window != nil else { return nil }
        let visible = textView.visibleRect, rows = textView.rows(in: visible)
        guard let top = rows.first else { return nil }
        let caret = textView.selectedRange().location
        let line = lines.start(ofLine: lines.line(at: min(caret, lines.length)))
        let row = rows.first { $0.range.location == line } ?? rows.first { NSLocationInRange(caret, $0.range) } ?? top
        return start < row.range.location ? (row.range.location, row.minY - visible.minY) : nil
    }

    // MARK: Blocks and rules

    /// Under the text and the selection. From the rows as they are drawn, so that blocks move together with their text.
    func drawBlocks(in dirty: NSRect) {
        let rows = textView.drawnRows
        guard rows.contains(where: { $0.look != nil }) else { return }
        let origin = textView.textContainerOrigin.x, padding = textView.textContainer?.lineFragmentPadding ?? 0
        let right = textView.bounds.maxX - origin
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
                let block = blocks[level], first = i
                while i < rows.endIndex, let other = rows[i].look?.blocks, level < other.count, other[level] == block { i += 1 }
                let y = rows[first].minY.rounded(), height = rows[i - 1].maxY.rounded() - y
                fill(NSRect(x: origin + block.x, y: y, width: right - origin - block.x, height: height), block.background)
                fill(NSRect(x: origin + padding + block.x, y: y, width: ParagraphLook.barWidth, height: height), block.bar)
            }
        }
        for row in rows {
            guard let look = row.look else { continue }
            for w in look.widgets where w.kind == .rule && NSLocationInRange(row.paragraph.location + w.at, row.range) {
                let x = origin + padding + look.indent
                NSColor.separatorColor.setFill()
                NSRect(x: x, y: (row.minY + row.height / 2).rounded(), width: right - padding - x, height: 1).fill(using: .sourceOver)
            }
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
        guard !r.isEmpty else { return nil }
        return r.offsetBy(dx: fragment.layoutFragmentFrame.minX + origin.x, dy: fragment.layoutFragmentFrame.minY + origin.y)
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
        guard !store.isEmpty || !widgetViews.isEmpty else { return }
        var shown: Set<DecorationStore.WidgetID> = [], lastParagraph = -1
        for row in textView.drawnRows where row.paragraph.location != lastParagraph {
            lastParagraph = row.paragraph.location
            for w in row.look?.widgets ?? [] where w.kind == .custom {
                shown.insert(w.id)
                guard let view = widgetViews[w.id]?.view as? NSView else { request(w.id); continue }
                guard let frame = rect(of: w, inParagraphAt: row.paragraph.location) else { continue }
                if view.superview !== textView { textView.addSubview(view) }
                if view.frame != frame { view.frame = frame }
                if view.isHidden { view.isHidden = false }
            }
        }
        for (id, widget) in widgetViews where !shown.contains(id) {
            if let view = widget.view as? NSView, !view.isHidden { view.isHidden = true }
        }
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

    private func isShown(_ id: DecorationStore.WidgetID) -> Bool {
        store.hasWidget(id) && textView.drawnRows.contains { $0.look?.widgets.contains { $0.id == id } == true }
    }

    private func release(_ widget: PluginWidgetView) {
        let remove = { (view: AnyObject) in _ = (view as? NSView)?.removeFromSuperview() }
        // Without a runtime (tests) there is nobody to tell.
        if let host = Document.widgetHost { host.releaseWidgetView(widget, remove: remove) } else if let view = widget.view { remove(view) }
    }
}
