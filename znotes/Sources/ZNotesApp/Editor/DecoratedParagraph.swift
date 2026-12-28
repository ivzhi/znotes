import AppKit
import CSoftText
import ZNotesCore
import ZNotesPlugins

/// What the decorations of plugins add to a paragraph besides the attributes of its text. Ranges are relative to its start.
struct ParagraphLook {
    struct Block: Equatable {
        /// From the left edge of the text.
        var x: CGFloat
        var background: UInt32
        var bar: UInt32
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
    }

    /// In a column of text: the paragraph takes more room than the column. nil: it is in the column.
    var wide: TextColumn.Wide?
    /// Outer ones first.
    var blocks: [Block] = []
    /// How far the bars of the blocks move the text.
    var indent: CGFloat = 0
    /// Backgrounds of styles. They are not attributes: TextKit would draw them over the matches of a search.
    var backgrounds: [(range: NSRange, color: UInt32)] = []
    /// Characters that take no place, those behind a widget too.
    var hidden: [NSRange] = []
    var widgets: [Widget] = []

    static let barStep: CGFloat = 14, barWidth: CGFloat = 3
}

/// Reserves the place of a widget. The host draws it, or puts the view of the plugin there.
final class WidgetAttachment: NSTextAttachment {
    private let decoration: Decoration
    private let font: NSFont
    /// Width of the text on the screen: without wrapping the container has none.
    private let visibleWidth: () -> CGFloat
    /// The size of a table in this much room.
    private let tableSize: ((CGFloat) -> NSSize?)?
    private let text: NSAttributedString?
    /// Left edge of the text in its container.
    private let start: CGFloat

    init(_ decoration: Decoration, font: NSFont, start: CGFloat, visibleWidth: @escaping () -> CGFloat, tableSize: ((CGFloat) -> NSSize?)? = nil,
         text: NSAttributedString? = nil) {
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
        case .checkbox: ceil(font.pointSize * 1.4)
        case .text: min(ceil(text?.size().width ?? 0), room)
        case .rule: 1 // drawn up to the edge of the text, see `drawBlocks`
        default: decoration.widgetWidth > 0 ? min(CGFloat(decoration.widgetWidth), room) : max(1, room - max(0, position.x - start))
        }
        return CGRect(x: 0, y: font.descender, width: width, height: height)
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

    /// `s` is the paragraph at `range`; `content` is the same without the line break.
    func apply(_ placed: [DecorationStore.Placed], to s: NSMutableAttributedString, at range: NSRange, content: NSRange) -> ParagraphLook {
        var look = ParagraphLook()
        func local(_ r: NSRange) -> NSRange? {
            let i = NSIntersectionRange(r, range)
            return i.length > 0 ? NSRange(location: i.location - range.location, length: i.length) : nil
        }
        for p in placed {
            guard let r = local(p.decoration.range) else { continue }
            switch p.decoration.kind {
            case .style: style(p.decoration, r, s, &look)
            case .block:
                look.blocks.append(.init(x: look.indent, background: p.decoration.background, bar: p.decoration.bar))
                if Theme.color(token: p.decoration.bar) != nil { look.indent += ParagraphLook.barStep }
            default: break
            }
        }
        let column = column()
        look.wide = column.flatMap { wide(placed, in: $0, content: content) }
        var start: CGFloat = 0
        if look.indent > 0 || look.wide != nil {
            let old = s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle ?? .default
            let shifted = old.mutableCopy() as! NSMutableParagraphStyle
            shifted.firstLineHeadIndent += look.indent + (look.wide?.shift ?? 0)
            shifted.headIndent += look.indent + (look.wide?.shift ?? 0)
            if let column, let wide = look.wide {
                let left = shifted.headIndent
                shifted.tailIndent = left + wide.width - labelWidth - column.containerWidth
                // The stops of a paragraph are counted from the edge of the container.
                if shifted.defaultTabInterval > 0, (s.string as NSString).range(of: "\t").length > 0 {
                    shifted.tabStops = (1...max(1, Int(wide.width / shifted.defaultTabInterval) + 1)).map {
                        NSTextTab(textAlignment: .natural, location: left + CGFloat($0) * shifted.defaultTabInterval)
                    }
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
                let id = DecorationStore.WidgetID(layer: p.layer, id: d.id), size = tableSize, indent = look.indent
                // Without a width of its own it goes to the end of the row.
                let isWide = d.isWide && (d.isTable || d.widgetWidth > 0)
                let room = column == nil ? visibleWidth : { [column = self.column, visibleWidth] in
                    column().map { isWide ? $0.room : $0.width - indent } ?? visibleWidth()
                }
                if start == 0, let column { start = column.reserve }
                s.addAttribute(.attachment, value: WidgetAttachment(d, font: font, start: start, visibleWidth: room,
                                                                    tableSize: d.isTable ? { size(id, $0) } : nil, text: text), range: one)
                look.widgets.append(.init(id: id, kind: d.widgetKind,
                                          isChecked: d.isChecked, at: r.location, text: text, descender: font.descender))
            default: break
            }
        }
        return look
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
            var bold = Decoration(.style, whole)
            bold.styleFlags = Decoration.Styles.bold.rawValue
            style(bold, whole, s, &look)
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
        for b in look.backgrounds { if let color = Theme.color(token: b.color) { s.addAttribute(.backgroundColor, value: color, range: b.range) } }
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
        let own = Self.font(font, mono: d.styles.contains(.mono) ? mono : nil, bold: d.styles.contains(.bold), italic: d.styles.contains(.italic), scale: 1)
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
        let bold = d.styles.contains(.bold), italic = d.styles.contains(.italic), isMono = d.styles.contains(.mono)
        let isUp = d.styles.contains(.superscript), isDown = d.styles.contains(.subscript)
        let own = d.fontScale > 0 ? CGFloat(d.fontScale) : 1
        let scale = isUp || isDown ? own * Self.scriptScale : own
        if bold || italic || isMono || scale != 1 {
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
        if d.background != 0 { look.backgrounds.append((r, d.background)) }
        if d.styles.contains(.strike) { s.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
        if d.styles.contains(.underline) { s.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
    }

    private struct FontKey: Hashable {
        let old: NSFont, mono: NSFont?
        let bold, italic: Bool
        let scale: CGFloat
    }

    /// A document has a few fonts and thousands of places with them.
    nonisolated(unsafe) private static var fonts: [FontKey: NSFont] = [:]

    private static func font(_ old: NSFont, mono: NSFont?, bold: Bool, italic: Bool, scale: CGFloat) -> NSFont {
        let key = FontKey(old: old, mono: mono, bold: bold, italic: italic, scale: scale)
        if let known = fonts[key] { return known }
        // The size of the text around, a heading for example.
        let size = old.pointSize * scale
        let base = mono ?? old
        var font = NSFont(descriptor: base.fontDescriptor, size: size) ?? base
        // Styles over each other add up.
        var traits = old.fontDescriptor.symbolicTraits.intersection([.bold, .italic])
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        if !font.fontDescriptor.symbolicTraits.isSuperset(of: traits) {
            let wanted = font.fontDescriptor.symbolicTraits.union(traits)
            font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(wanted), size: size) ?? font
        }
        if fonts.count > 500 { fonts = [:] }
        fonts[key] = font
        return font
    }
}

extension Theme {
    /// Backgrounds are transparent: the selection is under them.
    static func color(token: UInt32) -> NSColor? {
        switch Decoration.Color(rawValue: token) {
        case .text: return .textColor
        case .secondary: return .secondaryLabelColor
        case .accent: return .controlAccentColor
        case .link: return .linkColor
        case .codeBackground: return .labelColor.withAlphaComponent(0.07)
        case .quoteBar: return .tertiaryLabelColor
        case .highlight: return .systemYellow.withAlphaComponent(0.3)
        case .warning: return .systemOrange
        case .error: return .systemRed
        case .success: return .systemGreen
        case .important: return .systemPurple
        case nil: return nil
        }
    }
}
