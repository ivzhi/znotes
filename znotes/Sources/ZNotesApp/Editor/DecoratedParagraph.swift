import AppKit
import CSoftText
import ZNotesCore
import ZNotesPlugins

/// What the decorations of plugins add to a paragraph besides the attributes of its text. Ranges are relative to its start.
struct ParagraphLook {
    struct Block: Equatable {
        /// From the left edge of the text.
        var x: CGFloat
        /// From the right edge of the text.
        var right: CGFloat = 0
        var background: UInt32
        var bar: UInt32
        /// It has a layout: the background is exactly as wide as the text around it, with corners of this radius.
        var radius: CGFloat?
    }

    /// Of a block in this paragraph.
    struct Reach {
        /// The paragraph is its first or last one.
        var starts: Bool, ends: Bool
        /// How far it goes beyond the rows of the paragraph.
        var above: CGFloat = 0, below: CGFloat = 0
    }

    /// A line under the last row.
    struct Rule {
        var x: CGFloat, right: CGFloat
        /// From the last row.
        var below: CGFloat
        var width: CGFloat
        var color: UInt32
    }

    struct Widget {
        var id: DecorationStore.WidgetID
        var kind: Decoration.WidgetKind
        var isChecked: Bool
        /// Its first character stands for the whole widget on the screen.
        var at: Int
        /// Of a text widget, as it is drawn.
        var text: NSAttributedString?
        /// Of the font of the line: from the lower edge of the widget to the baseline.
        var descender: CGFloat = 0
        /// Drawn that much above its place in the layout, together with the text around it.
        var lift: CGFloat = 0
    }

    /// The view of a widget that stands under its source (`Decoration.isBelow`). The paragraph is the last line of it.
    struct Under {
        var id: DecorationStore.WidgetID
        /// From the last row to the view, and its height.
        var below: CGFloat, height: CGFloat
        /// 0: as much as there is room for.
        var width: CGFloat
        /// From the left and the right edge of the text.
        var x: CGFloat, right: CGFloat
        var isWide: Bool
    }
    var under: [Under] = []

    /// In a column of text: the paragraph takes more room than the column. nil: it is in the column.
    var wide: TextColumn.Wide?
    /// Outer ones first.
    var blocks: [Block] = []
    /// One for every block.
    var reaches: [Reach] = []
    /// How far the blocks move the text from the left and from the right.
    var indent: CGFloat = 0, tail: CGFloat = 0
    /// Room above the first row and below the last one. The selection fills it, a row does not have it.
    var above: CGFloat = 0, below: CGFloat = 0
    /// The part of `below` that TextKit does not know from the style of the paragraph.
    var margin: CGFloat = 0
    /// TextKit puts what a row is higher than its text above the text. Drawn this much higher, the text is in the middle.
    var lift: CGFloat = 0
    var rules: [Rule] = []
    /// Thickness of a `rule` widget.
    var ruleWidth: CGFloat = 1
    /// The background of a style.
    struct Background {
        var range: NSRange
        var color: UInt32
        /// It has the background of code. `range` is then without the marks that are hidden.
        var code: PageLook.Code?
    }

    /// They are not attributes: TextKit would draw them over the matches of a search.
    var backgrounds: [Background] = []
    /// Characters that take no place, those behind a widget too.
    var hidden: [NSRange] = []
    /// Tabs to the left of the text of a list item. A tab goes to the next stop of the row, wherever that is, so the layout
    /// has spaces there.
    var tabs: Set<Int> = []
    var widgets: [Widget] = []

    func reach(_ level: Int) -> Reach? { reaches.indices.contains(level) ? reaches[level] : nil }

    static let barStep: CGFloat = 14, barWidth: CGFloat = 3
}

/// Reserves the place of a widget. The host draws it, or puts the view of the plugin there.
final class WidgetAttachment: NSTextAttachment {
    private let decoration: Decoration
    /// Of the text it stands for.
    let font: NSFont
    /// Width of the text on the screen: without wrapping the container has none.
    private let visibleWidth: () -> CGFloat
    /// The size of a table in this much room.
    private let tableSize: ((CGFloat) -> NSSize?)?
    private let text: NSAttributedString?
    /// Left edge of the text in its container.
    private let start: CGFloat
    /// The marks of an item are beside the view: they stand at its top.
    private let isBesideMarks: Bool

    init(_ decoration: Decoration, font: NSFont, start: CGFloat, visibleWidth: @escaping () -> CGFloat, tableSize: ((CGFloat) -> NSSize?)? = nil,
         text: NSAttributedString? = nil, isBesideMarks: Bool = false) {
        self.isBesideMarks = isBesideMarks
        self.start = start
        self.decoration = decoration
        self.font = font
        self.visibleWidth = visibleWidth
        self.tableSize = tableSize
        self.text = text
        super.init(data: nil, ofType: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: NSTextLocation, textContainer: NSTextContainer?,
                                   proposedLineFragment line: CGRect, position: CGPoint) -> CGRect {
        let height = decoration.widgetHeight > 0 ? CGFloat(decoration.widgetHeight) : font.ascender - font.descender
        let room = max(1, min(line.width, visibleWidth()))
        if let size = tableSize?(room) { return CGRect(x: 0, y: 0, width: min(size.width, room), height: size.height) }
        let width: CGFloat = switch decoration.widgetKind {
        case .checkbox, .text: min(Self.width(decoration, font: font, text: text), room)
        case .rule: 1 // drawn up to the edge of the text, see `drawBlocks`
        default: decoration.widgetWidth > 0 ? min(CGFloat(decoration.widgetWidth), room) : max(1, room - max(0, position.x - start))
        }
        return CGRect(x: 0, y: isBesideMarks ? font.ascender - height : font.descender, width: width, height: height)
    }

    /// Of a check box or a text: they do not depend on the room.
    static func width(_ d: Decoration, font: NSFont, text: NSAttributedString?) -> CGFloat {
        switch d.widgetKind {
        case .checkbox: ceil(font.pointSize * 1.4)
        case .text: ceil(text?.size().width ?? 0)
        default: 0
        }
    }

    override func image(for bounds: CGRect, attributes: [NSAttributedString.Key: Any], location: NSTextLocation,
                        textContainer: NSTextContainer?) -> NSImage? { nil }
}

/// Turns decorations into the attributes of a paragraph. The paragraph keeps its length, so every place in it is the same
/// place in the text; the text storage does not change.
struct DecorationStyler {
    /// The monospaced font of the settings (`ZN_STYLE_MONO`).
    let mono: NSFont
    let visibleWidth: () -> CGFloat
    var tableSize: (DecorationStore.WidgetID, CGFloat) -> NSSize? = { _, _ in nil }
    /// The text stands in a column, and blocks may be wider. As it is now.
    var column: () -> TextColumn? = { nil }
    /// The width the longest line of this block needs.
    var blockWidth: (NSRange) -> CGFloat = { _ in 0 }
    /// Room at the end of every row for the label of a line break.
    var labelWidth: CGFloat = 0

    /// The size of an index next to the text around it. Moved by what it is smaller, it reaches exactly as high or as low as
    /// that text: the line does not grow.
    private static let scriptScale: CGFloat = 0.7

    private static let hiddenFont = NSFont.systemFont(ofSize: 0.01)

    /// `s` is the paragraph at `range`; `content` is the same without the line break. `isLast`: there is nothing after it.
    /// `code`: the tokens of every decoration with code, relative to the paragraph.
    func apply(_ placed: [DecorationStore.Placed], to s: NSMutableAttributedString, at range: NSRange, content: NSRange, isLast: Bool = false,
               code: [[Token]] = []) -> ParagraphLook {
        var look = ParagraphLook(), code = code.makeIterator()
        guard s.length > 0 else { return look }
        let em = (s.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? mono).pointSize
        func local(_ r: NSRange) -> NSRange? {
            let i = NSIntersectionRange(r, range)
            return i.length > 0 ? NSRange(location: i.location - range.location, length: i.length) : nil
        }
        /// Of what is around every block, from both edges of the text.
        var insets: [(left: CGFloat, right: CGFloat)] = []
        /// What stands to the left of the text in this line: up to which character, and the edge of the text there.
        var hangs: [HangingMarks.Hang] = []
        /// So many blocks are around the text of the last of them.
        var outer = 0
        for p in placed {
            let tokens = p.decoration.syntax == nil ? nil : code.next()
            guard let r = local(p.decoration.range) else {
                if p.decoration.kind == .block { insets.append((look.indent, look.tail)) }
                continue
            }
            switch p.decoration.kind {
            case .style:
                style(p.decoration, r, s, &look)
                // Over the color of a quote around it.
                for t in tokens ?? [] { s.addAttribute(.foregroundColor, value: Theme.color(for: t.kind), range: t.range) }
            case .block:
                let d = p.decoration, hasBar = Theme.color(token: d.bar) != nil
                look.indent += CGFloat(d.layout?.indent ?? 0) * em
                insets.append((look.indent, look.tail))
                if let hang = d.layout?.hang, hang > 0, d.range.location >= range.location {
                    hangs.append(.init(end: min(hang, content.length), edge: look.indent))
                    outer = look.blocks.count
                }
                if d.isSeenBlock {
                    look.blocks.append(.init(x: look.indent, right: look.tail, background: d.background, bar: d.bar, radius: d.layout.map { CGFloat($0.cornerRadius) }))
                }
                if let layout = d.layout {
                    look.indent += (hasBar ? ParagraphLook.barWidth : 0) + CGFloat(layout.padX) * em
                    look.tail += CGFloat(layout.padX) * em
                } else if hasBar { look.indent += ParagraphLook.barStep }
            default: break
            }
        }
        let first = hangs.isEmpty ? nil : hang(hangs, outer, placed, s, range, em, &look)
        let column = column()
        look.wide = column.flatMap { wide(placed, in: $0, content: content) }
        var start: CGFloat = 0
        if look.indent > 0 || look.tail > 0 || look.wide != nil || first != nil {
            let old = s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle ?? .default
            let shifted = old.mutableCopy() as! NSMutableParagraphStyle
            shifted.firstLineHeadIndent += (first ?? look.indent) + (look.wide?.shift ?? 0)
            shifted.headIndent += look.indent + (look.wide?.shift ?? 0)
            let left = shifted.headIndent
            if let column, let wide = look.wide { shifted.tailIndent = left - look.indent + wide.width - labelWidth - column.containerWidth }
            shifted.tailIndent -= look.tail
            // The stops of a paragraph are counted from the edge of the container.
            if look.wide != nil || look.tail > 0, shifted.defaultTabInterval > 0, (s.string as NSString).range(of: "\t").length > 0 {
                let width = look.wide?.width ?? visibleWidth()
                shifted.tabStops = (1...max(1, Int(width / shifted.defaultTabInterval) + 1)).map {
                    NSTextTab(textAlignment: .natural, location: left + CGFloat($0) * shifted.defaultTabInterval)
                }
            }
            if column != nil { start = shifted.headIndent }
            s.addAttribute(.paragraphStyle, value: shifted, range: NSRange(location: 0, length: s.length))
        }
        // Last: nothing is left of the style of what is hidden.
        for p in placed where !p.isRevealed {
            guard var r = local(p.decoration.range) else { continue }
            switch p.decoration.kind {
            case .hide: hide(r, s, &look)
            case .widget:
                let d = p.decoration, whole = d.range
                let coversLine = r.location == 0 && r.length >= content.length
                let isLarger = whole.location < range.location || NSMaxRange(whole) > NSMaxRange(content)
                // The break has a height, too. It goes when nothing else is left of the line.
                if coversLine, isLarger || d.widgetHeight > 0 || d.isTable { r.length = range.length }
                let isStart = whole.location >= range.location && !look.hidden.contains { NSIntersectionRange($0, r).length > 0 }
                let font = s.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont ?? mono
                // Without the rest: the indents of the paragraph are not those of the widget.
                let color = s.attribute(.foregroundColor, at: r.location, effectiveRange: nil) as? NSColor ?? .textColor
                let text = d.text.map { widgetText($0, d, [.font: font, .foregroundColor: color]) }
                hide(r, s, &look)
                guard isStart else { continue }
                let first = (s.string as NSString).rangeOfComposedCharacterSequence(at: r.location)
                let pair = first.length > 1 && UTF16.isLeadSurrogate((s.string as NSString).character(at: r.location))
                let one = NSRange(location: r.location, length: 1)
                s.replaceCharacters(in: NSRange(location: r.location, length: pair ? 2 : 1), with: pair ? "\u{FFFC}\u{200B}" : "\u{FFFC}")
                let id = DecorationStore.WidgetID(layer: p.layer, id: d.id), size = tableSize, indent = look.indent + look.tail
                // Without a width of its own it goes to the end of the row.
                let isWide = d.isWide && (d.isTable || d.widgetWidth > 0)
                let room = column == nil ? visibleWidth : { [column = self.column, visibleWidth] in
                    column().map { isWide ? $0.room : $0.width - indent } ?? visibleWidth()
                }
                if start == 0, let column { start = column.reserve }
                let isBesideMarks = d.widgetKind == .custom && placed.contains {
                    let block = $0.decoration
                    return (block.layout?.hang ?? 0) > 0 && block.range.location >= range.location && block.range.location < d.range.location
                }
                s.addAttribute(.attachment, value: WidgetAttachment(d, font: font, start: start, visibleWidth: room,
                                                                    tableSize: d.isTable ? { size(id, $0) } : nil, text: text, isBesideMarks: isBesideMarks), range: one)
                look.widgets.append(.init(id: id, kind: d.widgetKind,
                                          isChecked: d.isChecked, at: r.location, text: text, descender: font.descender))
            default: break
            }
        }
        padCode(placed, s, range, &look)
        if placed.contains(where: { $0.decoration.layout != nil }) { layOut(placed, s, range, content, em, insets, &look) }
        // The backgrounds of the blocks end above it.
        putUnder(placed, range, em, insets, &look)
        // The empty row after the last line break belongs to the same paragraph: the room is above that row, not below it.
        if isLast, look.below > 0, range.length > content.length {
            let style = (s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle ?? .default).mutableCopy() as! NSMutableParagraphStyle
            style.paragraphSpacing = look.below
            s.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: s.length))
            look.margin = 0
        } else { look.margin = look.below }
        return look
    }

    /// Makes room for the views under their sources that end in this paragraph. `insets`: of what is around every block.
    private func putUnder(_ placed: [DecorationStore.Placed], _ range: NSRange, _ em: CGFloat, _ insets: [(left: CGFloat, right: CGFloat)], _ look: inout ParagraphLook) {
        for p in placed where p.isRevealed && p.decoration.isBelow && NSLocationInRange(NSMaxRange(p.decoration.range) - 1, range) {
            let d = p.decoration, height = d.widgetHeight > 0 ? CGFloat(d.widgetHeight) : (mono.ascender - mono.descender).rounded(.up)
            // The view stands beside the blocks of its source, not in them. Those around the source are around the view, too.
            func isOwn(_ block: DecorationStore.Placed) -> Bool { NSUnionRange(block.decoration.range, d.range) == d.range }
            let blocks = placed.filter { $0.decoration.kind == .block }
            let own = zip(blocks, insets).first { isOwn($0.0) }
            let (left, right) = own?.1 ?? (look.indent, look.tail)
            look.below += (em / 2).rounded()
            look.under.append(.init(id: .init(layer: p.layer, id: d.id), below: look.below, height: height, width: CGFloat(d.widgetWidth), x: left, right: right, isWide: d.isWide))
            look.below += height
            let seen = blocks.filter { $0.decoration.isSeenBlock && NSIntersectionRange($0.decoration.range, range).length > 0 }
            for (level, block) in seen.enumerated() where look.reaches.indices.contains(level) && !isOwn(block) { look.reaches[level].below = look.below }
        }
    }

    /// The marks of code are hidden, and take the room of its paddings.
    private func padCode(_ placed: [DecorationStore.Placed], _ s: NSMutableAttributedString, _ range: NSRange, _ look: inout ParagraphLook) {
        for p in placed where p.decoration.kind == .style && p.decoration.background == Decoration.Color.codeBackground.rawValue {
            let all = p.decoration.range, own = NSIntersectionRange(all, range)
            let place = NSRange(location: own.location - range.location, length: own.length)
            guard let i = look.backgrounds.firstIndex(where: { $0.code == nil && $0.color == p.decoration.background && $0.range == place }) else { continue }
            let (code, inner) = Self.code(look.backgrounds[i].range, starts: all.location >= range.location, ends: NSMaxRange(all) <= NSMaxRange(range), hidden: look.hidden, in: s, mono)
            if code.padsStart { s.addAttribute(.kern, value: code.padding.width, range: NSRange(location: inner.location - 1, length: 1)) }
            if code.padsEnd { s.addAttribute(.kern, value: code.padding.width, range: NSRange(location: NSMaxRange(inner), length: 1)) }
            look.backgrounds[i].range = inner
            look.backgrounds[i].code = code
        }
    }

    /// Code at `r` of the text, and its part between the hidden marks.
    private static func code(_ r: NSRange, starts: Bool, ends: Bool, hidden: [NSRange], in s: NSAttributedString, _ mono: NSFont) -> (PageLook.Code, inner: NSRange) {
        let before = starts ? hidden.first { $0.location == r.location } : nil, after = ends ? hidden.first { NSMaxRange($0) == NSMaxRange(r) } : nil
        let from = before.map(NSMaxRange) ?? r.location, to = after?.location ?? NSMaxRange(r)
        // Nothing is left of it, as behind a widget.
        let isSeen = from < to, inner = isSeen ? NSRange(location: from, length: to - from) : r
        let font = s.attribute(.font, at: inner.location, effectiveRange: nil) as? NSFont ?? mono
        let raise = s.attribute(.baselineOffset, at: inner.location, effectiveRange: nil) as? CGFloat ?? 0
        return (.init(font: font, raise: raise, padsStart: isSeen && before != nil, padsEnd: isSeen && after != nil, starts: starts, ends: ends), inner)
    }

    /// Heights of the rows, and the room above and below them (`ZnLayout`).
    private func layOut(_ placed: [DecorationStore.Placed], _ s: NSMutableAttributedString, _ range: NSRange, _ content: NSRange, _ em: CGFloat,
                        _ insets: [(left: CGFloat, right: CGFloat)], _ look: inout ParagraphLook) {
        let string = s.string as NSString
        /// Something but spaces in `r` is in none of `ranges`, which are relative to the paragraph.
        func isSeen(in r: NSRange, without ranges: [NSRange]) -> Bool {
            var i = r.location - range.location
            let end = NSMaxRange(r) - range.location
            while i < end {
                if let over = ranges.first(where: { NSLocationInRange(i, $0) }) { i = NSMaxRange(over); continue }
                if ![0x20, 0x09].contains(string.character(at: i)) { return true }
                i += 1
            }
            return false
        }
        // All of the line is behind a view of its own size.
        let isBehindView = placed.contains { p in
            p.decoration.isView && !p.isRevealed && NSUnionRange(p.decoration.range, content) == p.decoration.range
        }
        let marks = placed.filter { $0.decoration.kind == .hide }.map { p in
            NSRange(location: p.decoration.range.location - range.location, length: p.decoration.range.length)
        }
        let widgets = placed.filter { $0.decoration.kind == .widget }.map(\.decoration.range), hasWidget = !widgets.isEmpty
        let isLineSeen = !look.widgets.isEmpty || isSeen(in: content, without: look.hidden)

        look.reaches = look.blocks.map { _ in .init(starts: false, ends: false) }
        var level = look.blocks.count, standsForLine = false
        // Inner ones first: the outer ones are around them.
        for (p, inset) in zip(placed.filter { $0.decoration.kind == .block }, insets).reversed() where NSIntersectionRange(p.decoration.range, range).length > 0 {
            let d = p.decoration, layout = d.layout ?? .init()
            let starts = d.range.location >= range.location, ends = NSMaxRange(d.range) <= NSMaxRange(range)
            if layout.padY > 0, starts || ends, !isBehindView {
                let own = NSIntersectionRange(d.range, content)
                let isMark = own.length > 0 && !widgets.contains { NSIntersectionRange($0, own).length > 0 } && !isSeen(in: own, without: marks)
                if !isMark || !isLineSeen {
                    if starts { look.above += CGFloat(layout.padY) * em }
                    if ends { look.below += CGFloat(layout.padY) * em }
                    standsForLine = standsForLine || isMark
                }
            }
            if d.isSeenBlock {
                level -= 1
                look.reaches[level] = .init(starts: starts, ends: ends, above: look.above, below: look.below)
            }
            if starts { look.above += CGFloat(layout.spaceBefore) * em }
            if layout.ruleWidth > 0, look.ruleWidth == 1 { look.ruleWidth = CGFloat(layout.ruleWidth) }
            if ends, layout.rule != 0, !isBehindView {
                let width = layout.ruleWidth > 0 ? CGFloat(layout.ruleWidth) : 1
                look.below += CGFloat(layout.ruleGap) * em
                look.rules.append(.init(x: inset.left, right: inset.right, below: look.below, width: width, color: layout.rule))
                look.below += width
            }
        }
        guard !isBehindView else { return }

        func innermost(_ height: KeyPath<Decoration.Layout, Float>) -> CGFloat {
            let heights = placed.compactMap { $0.decoration.layout?[keyPath: height] }
            return CGFloat(heights.last { $0 > 0 } ?? 0) * em
        }
        let whole = NSRange(location: 0, length: s.length)
        func set(_ least: CGFloat, _ most: CGFloat) {
            let style = (s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle ?? .default).mutableCopy() as! NSMutableParagraphStyle
            style.minimumLineHeight = least
            style.maximumLineHeight = most
            s.addAttribute(.paragraphStyle, value: style, range: whole)
        }
        let empty = innermost(\.emptyHeight)
        if !standsForLine, empty > 0, !hasWidget, !isSeen(in: content, without: marks) { return set(empty, empty) }
        // Nothing is left of the line but spaces: it takes no place.
        if !isLineSeen, !marks.isEmpty {
            return s.addAttribute(.font, value: Self.hiddenFont, range: NSRange(location: 0, length: content.length))
        }
        let height = innermost(\.lineHeight)
        guard height > 0 else { return }
        // Not more than that: a picture in the line is higher.
        set(height, 0)
        // TextKit makes a row as high as asked from its fonts, and adds what a widget has below them.
        for w in look.widgets {
            guard let widget = s.attribute(.attachment, at: w.at, effectiveRange: nil) as? WidgetAttachment else { continue }
            s.addAttribute(.font, value: widget.font, range: NSRange(location: w.at, length: 1))
        }
        // The highest of the fonts that are seen: a raised letter at the start of the line is small, but the line is not.
        var tallest: CGFloat = 0
        s.enumerateAttribute(.font, in: content.length > 0 ? NSRange(location: 0, length: content.length) : whole) { value, _, _ in
            guard let font = value as? NSFont, font != Self.hiddenFont else { return }
            tallest = max(tallest, font.ascender - font.descender + font.leading)
        }
        guard tallest > 0 else { return }
        look.lift = max(0, ((height - tallest) / 2).rounded())
        for i in look.widgets.indices where [.checkbox, .text].contains(look.widgets[i].kind) { look.widgets[i].lift = look.lift }
    }

    /// Puts what `hangs` name to the left of the text. Returns where the first row starts; `look.indent` is where its text does.
    private func hang(_ hangs: [HangingMarks.Hang], _ outer: Int, _ placed: [DecorationStore.Placed], _ s: NSMutableAttributedString, _ range: NSRange,
                      _ em: CGFloat, _ look: inout ParagraphLook) -> CGFloat {
        let string = s.string as NSString, end = hangs.map(\.end).max() ?? 0
        for i in 0..<end where string.character(at: i) == 0x09 {
            s.replaceCharacters(in: NSRange(location: i, length: 1), with: " ")
            look.tabs.insert(i)
        }
        func covers(_ isRevealed: Bool) -> [HangingMarks.Cover] {
            placed.compactMap { p in
                let d = p.decoration, r = NSIntersectionRange(d.range, NSRange(location: range.location, length: end))
                guard d.kind == .hide || d.kind == .widget, r.length > 0, isRevealed || !p.isRevealed else { return nil }
                let at = NSRange(location: r.location - range.location, length: r.length)
                guard d.kind == .widget else { return .init(range: at, width: 0) }
                let around = s.attributes(at: at.location, effectiveRange: nil), font = around[.font] as? NSFont ?? mono
                return .init(range: at, width: WidgetAttachment.width(d, font: font, text: d.text.map { widgetText($0, d, [.font: font]) }))
            }
        }
        let marks = HangingMarks(s, hangs: hangs, inner: look.indent - hangs[hangs.count - 1].edge, atRest: covers(true), now: covers(false), em: em)
        look.indent = marks.edge
        for i in look.blocks.indices.dropFirst(outer) { look.blocks[i].x += marks.shift }
        for (at, kern) in marks.kerns {
            let old = s.attribute(.kern, at: at.location, effectiveRange: nil) as? CGFloat ?? 0
            s.addAttribute(.kern, value: old + kern, range: at)
        }
        return marks.start
    }

    /// The place of a paragraph with a block that is wider than the column. The source of a widget is in the column.
    private func wide(_ placed: [DecorationStore.Placed], in column: TextColumn, content: NSRange) -> TextColumn.Wide? {
        for p in placed where p.decoration.isWide && !p.isRevealed {
            let d = p.decoration
            if d.kind == .block { return column.place(ofBlock: blockWidth(d.range)) }
            // Together with other text it is a part of the row.
            guard d.kind == .widget, NSIntersectionRange(d.range, content) == content else { continue }
            let wanted = d.isTable ? tableSize(.init(layer: p.layer, id: d.id), column.room)?.width : d.widgetWidth > 0 ? CGFloat(d.widgetWidth) : nil
            return wanted.flatMap(column.place)
        }
        return nil
    }

    /// `s` is the text of one cell of a table, and the ranges of `marks` are in it. With `showsSource` nothing is hidden;
    /// without it `s` is what is read: no markup, and a line break for every `<br>`.
    func applyToCell(_ marks: [Decoration], isHeader: Bool, showsSource: Bool, to s: NSMutableAttributedString) {
        let whole = NSRange(location: 0, length: s.length)
        guard whole.length > 0 else { return }
        var look = ParagraphLook()
        if isHeader {
            var header = Decoration(.style, whole)
            header.styleFlags = Decoration.Styles.semibold.rawValue
            style(header, whole, s, &look)
        }
        var gone: [(range: NSRange, new: NSAttributedString)] = [], texts: [(range: NSRange, mark: Decoration)] = [], code: [NSRange] = []
        for d in marks {
            let r = NSIntersectionRange(d.range, whole)
            guard r.length > 0 else { continue }
            if d.kind == .style {
                style(d, r, s, &look)
                if d.styles.contains(.mono) { code.append(r) }
            } else if d.kind == .hide { gone.append((r, NSAttributedString())) }
            else if d.text != nil { texts.append((r, d)) }
        }
        let hidden = showsSource ? [] : gone.map(\.range)
        for b in look.backgrounds {
            guard b.color == Decoration.Color.codeBackground.rawValue else {
                s.addAttribute(.backgroundInCell, value: b.color, range: b.range)
                continue
            }
            let (code, inner) = Self.code(b.range, starts: true, ends: true, hidden: hidden, in: s, mono)
            s.addAttribute(.codeInCell, value: CodeInCell(code, at: b.range.location), range: inner)
            // Not all of the marks goes: a letter without a width of its own holds the room of a padding.
            let paragraph = s.attribute(.paragraphStyle, at: b.range.location, effectiveRange: nil) ?? NSParagraphStyle.default
            let edge = NSMutableAttributedString(string: "`", attributes: [.font: Self.hiddenFont, .foregroundColor: NSColor.clear, .kern: code.padding.width, .codeEdge: true, .paragraphStyle: paragraph])
            // Code in a highlight: the highlight goes on under the padding.
            if let around = s.attribute(.backgroundInCell, at: b.range.location, effectiveRange: nil) { edge.addAttribute(.backgroundInCell, value: around, range: NSRange(location: 0, length: 1)) }
            for i in gone.indices where code.padsStart && gone[i].range.location == b.range.location || code.padsEnd && NSMaxRange(gone[i].range) == NSMaxRange(b.range) { gone[i].new = edge }
        }
        guard !showsSource else { return }
        for (r, d) in texts {
            // One that began in another cell is shown there.
            let text = r.location == d.range.location ? d.text ?? "" : ""
            gone.append((r, widgetText(text, d, s.attributes(at: r.location, effectiveRange: nil))))
        }
        if s.string.contains("<") {
            for m in Self.lineBreak.matches(in: s.string, range: whole) where !code.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) {
                gone.append((m.range, NSAttributedString(string: "\n", attributes: s.attributes(at: m.range.location, effectiveRange: nil))))
            }
        }
        var end = Int.max
        for g in gone.sorted(by: { $0.range.location > $1.range.location }) where NSMaxRange(g.range) <= end {
            s.replaceCharacters(in: g.range, with: g.new)
            end = g.range.location
        }
    }

    /// The text of a widget with the look of the text it stands for, and its own on top.
    private func widgetText(_ text: String, _ d: Decoration, _ around: [NSAttributedString.Key: Any]) -> NSAttributedString {
        var look = around
        let font = around[.font] as? NSFont ?? mono
        let own = Self.font(font, mono: d.styles.contains(.mono) ? mono : nil, bold: Weight(d.styles), italic: d.styles.contains(.italic), scale: 1)
        look[.font] = own
        if d.styles.contains(.italic), !own.fontDescriptor.symbolicTraits.contains(.italic) { look[.obliqueness] = 0.2 }
        if let color = Theme.color(token: d.foreground) { look[.foregroundColor] = color }
        if d.styles.contains(.strike) { look[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if d.styles.contains(.underline) { look[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        return NSAttributedString(string: text, attributes: look)
    }

    private static let lineBreak = try! NSRegularExpression(pattern: "<br\\s*/?>", options: .caseInsensitive)

    private func hide(_ r: NSRange, _ s: NSMutableAttributedString, _ look: inout ParagraphLook) {
        // A widget there keeps its place.
        s.addAttributes([.font: Self.hiddenFont, .foregroundColor: NSColor.clear], range: r)
        for key in [NSAttributedString.Key.underlineStyle, .strikethroughStyle, .obliqueness, .baselineOffset] { s.removeAttribute(key, range: r) }
        look.hidden.append(r)
    }

    private func style(_ d: Decoration, _ r: NSRange, _ s: NSMutableAttributedString, _ look: inout ParagraphLook) {
        let bold = Weight(d.styles), italic = d.styles.contains(.italic), isMono = d.styles.contains(.mono)
        let isUp = d.styles.contains(.superscript), isDown = d.styles.contains(.subscript)
        let own = d.fontScale > 0 ? CGFloat(d.fontScale) : 1
        let scale = isUp || isDown ? own * Self.scriptScale : own
        if bold != .regular || italic || isMono || scale != 1 {
            var fonts: [(NSRange, NSFont)] = []
            s.enumerateAttribute(.font, in: r) { value, part, _ in
                if let font = value as? NSFont { fonts.append((part, font)) }
            }
            for (part, old) in fonts {
                let font = Self.font(old, mono: isMono ? mono : nil, bold: bold, italic: italic, scale: scale)
                s.addAttribute(.font, value: font, range: part)
                if isUp != isDown {
                    // An index of an index starts from the place of the outer one.
                    s.enumerateAttribute(.baselineOffset, in: part) { value, piece, _ in
                        let shift = (isUp ? old.ascender : old.descender) * own * (1 - Self.scriptScale)
                        s.addAttribute(.baselineOffset, value: (value as? CGFloat ?? 0) + shift, range: piece)
                    }
                }
                // A family without an italic.
                if italic, !font.fontDescriptor.symbolicTraits.contains(.italic) { s.addAttribute(.obliqueness, value: 0.2, range: part) }
            }
        }
        if let color = Theme.color(token: d.foreground) { s.addAttribute(.foregroundColor, value: color, range: r) }
        if d.background != 0 { look.backgrounds.append(.init(range: r, color: d.background)) }
        if d.styles.contains(.strike) { s.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
        if d.styles.contains(.underline) { s.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
    }

    private enum Weight: Int, Comparable {
        case regular, semibold, bold

        init(_ styles: Decoration.Styles) { self = styles.contains(.bold) ? .bold : styles.contains(.semibold) ? .semibold : .regular }

        init(_ font: NSFont) {
            let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
            let weight = traits?[.weight] as? CGFloat ?? 0
            self = weight > NSFont.Weight.semibold.rawValue + 0.01 ? .bold : weight > NSFont.Weight.medium.rawValue + 0.01 ? .semibold
                : font.fontDescriptor.symbolicTraits.contains(.bold) ? .bold : .regular
        }

        static func < (a: Weight, b: Weight) -> Bool { a.rawValue < b.rawValue }
    }

    private struct FontKey: Hashable {
        let old: NSFont, mono: NSFont?
        let bold: Weight, italic: Bool
        let scale: CGFloat
    }

    /// A document has a few fonts and thousands of places with them.
    nonisolated(unsafe) private static var fonts: [FontKey: NSFont] = [:]

    /// nil: the family has nothing of this weight.
    private static func weighted(_ font: NSFont, _ weight: Weight) -> NSFont? {
        let value = (weight == .bold ? NSFont.Weight.bold : .semibold).rawValue
        let traits = [NSFontDescriptor.TraitKey.weight: value], slanted = font.fontDescriptor.symbolicTraits.intersection(.italic)
        // The descriptor of a font with a name keeps the name whatever weight it is asked for.
        let named = font.familyName.map { NSFontDescriptor(fontAttributes: [.family: $0, .traits: [.weight: value, .symbolic: slanted.rawValue] as [NSFontDescriptor.TraitKey: Any]]) }
        return [font.fontDescriptor.addingAttributes([.traits: traits]), named].lazy.compactMap { $0.flatMap { NSFont(descriptor: $0, size: font.pointSize) } }
            .first { $0.familyName == font.familyName && Weight($0) == weight }
    }

    private static func font(_ old: NSFont, mono: NSFont?, bold: Weight, italic: Bool, scale: CGFloat) -> NSFont {
        let key = FontKey(old: old, mono: mono, bold: bold, italic: italic, scale: scale)
        if let known = fonts[key] { return known }
        // The size of the text around, a heading for example.
        let size = old.pointSize * scale
        let base = mono ?? old
        var font = NSFont(descriptor: base.fontDescriptor, size: size) ?? base
        // Styles over each other add up.
        var traits = old.fontDescriptor.symbolicTraits.intersection(.italic)
        let weight = max(bold, Weight(old))
        if weight == .semibold, let semibold = weighted(font, .semibold) { font = semibold } else if weight != .regular { traits.insert(.bold) }
        // To the system a semibold font is a bold one already.
        if weight == .bold, mono == nil, Weight(old) == .semibold, !font.isFixedPitch { font = weighted(font, .bold) ?? font }
        if italic { traits.insert(.italic) }
        if !font.fontDescriptor.symbolicTraits.isSuperset(of: traits) {
            let wanted = font.fontDescriptor.symbolicTraits.union(traits)
            font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(wanted), size: size) ?? font
        }
        // A slanted font of another weight may be a different one again.
        if weight == .semibold, traits.contains(.italic), Weight(font) != .semibold { font = weighted(font, .semibold) ?? font }
        if fonts.count > 500 { fonts = [:] }
        fonts[key] = font
        return font
    }
}

extension Theme {
    /// For the background of the editor in the settings, which are the same for all the tabs.
    nonisolated(unsafe) private static var onPage = pageColors(AppSettings().colors)
    nonisolated(unsafe) private static var backgrounds = [ThemeColors.light, .dark].map(\.editorBackground)

    private static func pageColors(_ c: ColorSettings) -> (soft: NSColor, line: NSColor, mark: NSColor) {
        func color(_ key: KeyPath<PageLook.Colors, HexColor>) -> NSColor {
            dynamic(light: PageLook.color(key, on: c.light.editorBackground), dark: PageLook.color(key, on: c.dark.editorBackground))
        }
        return (color(\.soft), color(\.line), color(\.mark))
    }

    /// Everything drawn from now on stands on these backgrounds.
    static func setBackgrounds(_ c: ColorSettings) {
        let new = [c.light.editorBackground, c.dark.editorBackground]
        guard new != backgrounds else { return }
        backgrounds = new
        onPage = pageColors(c)
    }

    /// Backgrounds are transparent: the selection is under them.
    static func color(token: UInt32) -> NSColor? {
        switch Decoration.Color(rawValue: token) {
        case .text: return .textColor
        case .secondary: return .secondaryLabelColor
        case .accent: return .controlAccentColor
        case .link: return .linkColor
        case .codeBackground: return onPage.soft
        case .quoteBar: return onPage.line
        case .highlight: return onPage.mark
        case .warning: return .systemOrange
        case .error: return .systemRed
        case .success: return .systemGreen
        case .important: return .systemPurple
        case nil: return nil
        }
    }
}
