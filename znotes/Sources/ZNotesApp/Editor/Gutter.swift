import AppKit
import ZNotesCore

/// Draws spaces, tabs, line breaks, NBSP and other invisible characters on top of a paragraph's text.
final class InvisiblesFlag {
    var on = false
    /// Rows end at the right indent of their paragraph.
    var wraps = true
    var labelFont = NSFont.systemFont(ofSize: 9)
    var labelWidth: CGFloat = 0
    /// Of the font of the text; kept also while invisibles are off.
    var spaceWidth: CGFloat = 0

    func configure(for font: NSFont) {
        labelFont = .systemFont(ofSize: font.pointSize * 0.7, weight: .semibold)
        labelWidth = ceil((LineEnding.crlf.displayName as NSString).size(withAttributes: [.font: labelFont]).width) + 4
    }
}

extension NSRange {
    /// The same characters after `edited` (in the new text) replaced `edited.length - delta` others.
    func shifted(byEdit edited: NSRange, changeInLength delta: Int) -> NSRange {
        let oldEnd = NSMaxRange(edited) - delta, end = NSMaxRange(self)
        let a = location <= edited.location ? location : location >= oldEnd ? location + delta : edited.location
        let b = end <= edited.location ? end : end >= oldEnd ? end + delta : NSMaxRange(edited)
        return NSRange(location: a, length: max(0, b - a))
    }

    func contains(_ r: NSRange) -> Bool { location <= r.location && NSMaxRange(r) <= NSMaxRange(self) }

    /// They overlap, or one ends where the other starts.
    func touches(_ r: NSRange) -> Bool { location <= NSMaxRange(r) && r.location <= NSMaxRange(self) }

    /// What is left of the range without `r`: up to two parts, before and after it.
    func parts(outside r: NSRange) -> [NSRange] {
        guard NSIntersectionRange(self, r).length > 0 else { return length > 0 ? [self] : [] }
        return [NSRange(location: location, length: max(0, r.location - location)),
                NSRange(location: NSMaxRange(r), length: max(0, NSMaxRange(self) - NSMaxRange(r)))].filter { $0.length > 0 }
    }
}

/// Matches of the find bar around the visible text, in order. The editor finds them; layout fragments only draw.
final class MatchList {
    var ranges: [NSRange] = []

    /// Moves the matches at once: until they are found again, the text must not show them in other places.
    func textEdited(_ range: NSRange, changeInLength delta: Int) {
        guard !ranges.isEmpty else { return }
        let oldEnd = NSMaxRange(range) - delta
        ranges = ranges.compactMap { m in
            if NSMaxRange(m) <= range.location { return m }
            return m.location >= oldEnd ? NSRange(location: m.location + delta, length: m.length) : nil
        }
    }

    /// Parts of the matches inside `r`, relative to its start.
    func inside(_ r: NSRange) -> [NSRange] {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(ranges[mid]) <= r.location { lo = mid + 1 } else { hi = mid }
        }
        var out: [NSRange] = []
        while lo < ranges.count, ranges[lo].location < NSMaxRange(r) {
            let m = NSIntersectionRange(ranges[lo], r)
            out.append(NSRange(location: m.location - r.location, length: m.length))
            lo += 1
        }
        return out
    }
}

final class InvisiblesLayoutFragment: NSTextLayoutFragment {
    /// Paragraphs laid out anew since the launch, in all tabs. Tests check that an action touches only the visible ones.
    nonisolated(unsafe) static var layouts = 0

    override func invalidateLayout() {
        Self.layouts += 1
        super.invalidateLayout()
    }

    var flag: InvisiblesFlag?
    var matches: MatchList?
    /// What the last drawing showed, relative to the fragment; nil before the first one.
    private(set) var shownMatches: [NSRange]?

    /// How many times it was drawn (tests).
    private(set) var drawings = 0

    /// Nothing on the screen shows the fragment any more.
    func forgetDrawing() { shownMatches = nil }

    /// Place of the fragment in the text.
    var characterRange: NSRange? {
        guard let content = textLayoutManager?.textContentManager else { return nil }
        let start = content.offset(from: content.documentRange.location, to: rangeInElement.location)
        return NSRange(location: start, length: content.offset(from: rangeInElement.location, to: rangeInElement.endLocation))
    }

    /// Backgrounds of the matches; the text, the bracket pair and the invisibles are drawn over them.
    func drawMatches(at point: CGPoint, in context: CGContext) {
        let shown = characterRange.flatMap { matches?.inside($0) } ?? []
        shownMatches = shown
        fill(shown, with: Theme.searchMatch, inset: look?.lift ?? 0, marksBreaks: true, at: point, in: context)
    }

    private func fill(_ shown: [NSRange], with color: NSColor, inset: CGFloat, marksBreaks: Bool, at point: CGPoint, in context: CGContext) {
        guard !shown.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(color.cgColor)
        places(of: shown, marksBreaks: marksBreaks) { rect, _ in context.fill(rect.insetBy(dx: 0, dy: inset).offsetBy(dx: point.x, dy: point.y)) }
    }

    /// The places of `shown` in the rows, ranges relative to the fragment in the order of the text.
    private func places(of shown: [NSRange], marksBreaks: Bool, _ body: (CGRect, NSTextLineFragment) -> Void) {
        guard !shown.isEmpty, let manager = textLayoutManager, let content = manager.textContentManager else { return }
        let edge = layoutFragmentFrame.minX
        var i = 0
        for line in textLineFragments {
            let r = line.characterRange
            while i < shown.count, NSMaxRange(shown[i]) <= r.location { i += 1 }
            guard i < shown.count, shown[i].location < NSMaxRange(r),
                  let start = content.location(rangeInElement.location, offsetBy: r.location) else { continue }
            // The places of all characters in one pass: asked for one by one, they take a pass each.
            var left = [CGFloat](repeating: .nan, count: r.length), right = left
            // They are measured from the edge of the container.
            manager.enumerateCaretOffsetsInLineFragment(at: start) { x, location, leading, _ in
                let k = content.offset(from: start, to: location)
                guard k >= 0, k < r.length else { return }
                if leading { left[k] = x - edge } else { right[k] = x - edge }
            }
            // A character of several units (an emoji, a letter with a separate accent) has its leading edge at the first
            // one and its trailing edge at the last one: all of them get both.
            var first: Int?
            for c in 0..<r.length {
                if !left[c].isNaN { first = c }
                guard !right[c].isNaN, let f = first else { continue }
                for u in f...c { (left[u], right[u]) = (left[f], right[c]) }
                first = nil
            }
            let box = line.typographicBounds
            if marksBreaks { markBreaks(of: line, left: &left, right: &right) }
            var k = i
            while k < shown.count, shown[k].location < NSMaxRange(r) {
                let m = NSIntersectionRange(shown[k], r)
                k += 1
                // Runs of one direction are one rectangle.
                var rect = CGRect.null
                for c in m.location - r.location..<NSMaxRange(m) - r.location where !left[c].isNaN && !right[c].isNaN {
                    let part = CGRect(x: min(left[c], right[c]), y: box.minY, width: abs(right[c] - left[c]), height: box.height)
                    if rect.isNull || rect.contains(part) || abs(part.minX - rect.maxX) < 0.5 || abs(part.maxX - rect.minX) < 0.5 { rect = rect.union(part) }
                    else {
                        body(rect, line)
                        rect = part
                    }
                }
                if !rect.isNull { body(rect, line) }
            }
        }
    }

    /// A break has no width of its own. Each of its characters gets the place of a space after the text of the line, so
    /// that a match with nothing but a LF, or with the CR of a CRLF, can be seen.
    private func markBreaks(of line: NSTextLineFragment, left: inout [CGFloat], right: inout [CGFloat]) {
        guard let flag, let text = (textElement as? NSTextParagraph)?.attributedString.string as NSString? else { return }
        let r = line.characterRange
        var first = NSMaxRange(r)
        while first > r.location, first <= text.length, [0x0A, 0x0D].contains(text.character(at: first - 1)) { first -= 1 }
        guard first < NSMaxRange(r) else { return }
        let width = flag.spaceWidth * CGFloat(NSMaxRange(r) - first)
        var x = line.typographicBounds.minX + line.locationForCharacter(at: first).x
        // Inside the edge when the line fills the whole width.
        if flag.wraps, let container = textLayoutManager?.textContainer {
            let style = (textElement as? NSTextParagraph)?.attributedString.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            // The room for the label of the break is the break's.
            let indent = min(0, (style?.tailIndent ?? 0) + (flag.on ? flag.labelWidth : 0))
            x = min(x, container.size.width + indent - layoutFragmentFrame.minX - width)
        }
        for c in first..<NSMaxRange(r) {
            left[c - r.location] = x
            x += flag.spaceWidth
            right[c - r.location] = x
        }
    }

    /// What decorations of plugins add to the paragraph.
    private var look: ParagraphLook? { (textElement as? ColoredParagraph)?.look }

    /// It draws colors that depend on the background of the editor.
    var hasBackgrounds: Bool { look?.backgrounds.isEmpty == false }

    override var topMargin: CGFloat { look?.above ?? super.topMargin }
    override var bottomMargin: CGFloat { look?.margin ?? super.bottomMargin }

    /// In this order: backgrounds of the plugins, matches, the text in the colors of the syntax and the plugins, check boxes
    /// and texts of widgets, invisibles.
    override func draw(at point: CGPoint, in context: CGContext) {
        drawings += 1
        let look = look, lift = look?.lift ?? 0
        for background in look?.backgrounds ?? [] {
            if let code = background.code {
                var parts: [(left: CGFloat, right: CGFloat, baseline: CGFloat)] = []
                // The left edge is that of the hidden mark: the place between it and the first letter is the middle of the padding.
                let mark = code.padsStart ? 1 : 0
                places(of: [NSRange(location: background.range.location - mark, length: background.range.length + mark)], marksBreaks: false) { rect, line in
                    parts.append((point.x + rect.minX, point.x + rect.maxX, point.y + line.typographicBounds.minY + line.glyphOrigin.y - lift))
                }
                // The code begins in the next row, and the mark was left alone.
                if mark > 0, parts.count > 1, parts[0].right - parts[0].left <= code.padding.width { parts.removeFirst() }
                if code.padsEnd, !parts.isEmpty { parts[parts.count - 1].right += code.padding.width }
                code.fill(parts, in: context)
            } else if let color = Theme.color(token: background.color) {
                fill([background.range], with: color, inset: lift, marksBreaks: false, at: point, in: context)
            }
        }
        drawMatches(at: point, in: context)
        let point = CGPoint(x: point.x, y: point.y - lift)
        super.draw(at: point, in: context)
        if let look {
            drawCheckboxes(of: look, at: point, in: context)
            drawTexts(of: look, at: point, in: context)
        }
        guard let flag, flag.on, let paragraph = textElement as? NSTextParagraph else { return }
        let str = paragraph.attributedString.string as NSString
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        struct SymbolKey: Hashable { let kind: Invisibles.Kind; let ending: LineEnding; let font: NSFont }
        var symbols: [SymbolKey: CTLine] = [:]
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1) // the view is flipped
        for line in textLineFragments {
            let r = line.characterRange
            guard r.length > 0, NSMaxRange(r) <= str.length else { continue }
            let font = (line.attributedString.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont)
                ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            let origin = line.typographicBounds.origin
            for i in r.location..<NSMaxRange(r) {
                if let look, look.hidden.contains(where: { NSLocationInRange(i, $0) }) { continue }
                let c = look?.tabs.contains(i) == true ? 0x09 : str.character(at: i)
                guard let kind = Invisibles.kind(of: c) else { continue }
                if c == 0x0A, i > 0, str.character(at: i - 1) == 0x0D { continue } // the CR has the label of the pair
                let ending: LineEnding = c != 0x0D ? .lf : i + 1 < str.length && str.character(at: i + 1) == 0x0A ? .crlf : .cr
                let p = line.locationForCharacter(at: i)
                let color = Invisibles.isSuspicious(kind) ? Theme.suspiciousInvisible : Theme.invisible
                let symbolFont = kind == .lineBreak ? flag.labelFont : font
                let x = point.x + origin.x + p.x + (kind == .lineBreak ? 2 : 0)
                // Baseline of the line: typographic origin + ascent.
                let y = point.y + origin.y + line.glyphOrigin.y - symbolFont.ascender
                if kind == .zeroWidth {
                    color.setFill()
                    NSRect(x: x - 0.75, y: point.y + origin.y, width: 1.5, height: line.typographicBounds.height).fill()
                    continue
                }
                // A paragraph has many symbols of a few kinds: each is typeset once, that takes longer than drawing it.
                let key = SymbolKey(kind: kind, ending: ending, font: symbolFont)
                let symbol = symbols[key] ?? CTLineCreateWithAttributedString(NSAttributedString(
                    string: Invisibles.symbol(for: kind, lineEnding: ending), attributes: [.font: symbolFont, .foregroundColor: color]))
                symbols[key] = symbol
                // AppKit puts the baseline of a string at the rounded ascender.
                context.textPosition = CGPoint(x: x, y: y + symbolFont.ascender.rounded())
                CTLineDraw(symbol, context)
            }
        }
    }

    /// On the baseline of the row, see `WidgetAttachment`.
    private func drawTexts(of look: ParagraphLook, at point: CGPoint, in context: CGContext) {
        guard let content = textLayoutManager?.textContentManager, look.widgets.contains(where: { $0.text != nil }) else { return }
        for w in look.widgets {
            guard let text = w.text, let at = content.location(rangeInElement.location, offsetBy: w.at) else { continue }
            let place = frameForTextAttachment(at: at).offsetBy(dx: point.x, dy: point.y)
            guard place.width > 0 else { continue }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            // In a very narrow window it does not fit.
            context.clip(to: place.insetBy(dx: -1, dy: -place.height))
            text.draw(with: NSRect(x: place.minX, y: place.maxY + w.descender, width: .greatestFiniteMagnitude, height: 0), options: [])
        }
    }

    private func drawCheckboxes(of look: ParagraphLook, at point: CGPoint, in context: CGContext) {
        guard let content = textLayoutManager?.textContentManager else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        for w in look.widgets where w.kind == .checkbox {
            guard let at = content.location(rangeInElement.location, offsetBy: w.at) else { continue }
            let place = frameForTextAttachment(at: at).offsetBy(dx: point.x, dy: point.y)
            let side = (min(place.width, place.height) - 4).rounded()
            guard side > 0 else { continue }
            let box = NSRect(x: (place.midX - side / 2).rounded() + 0.5, y: (place.midY - side / 2).rounded() + 0.5, width: side, height: side)
            let path = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
            guard w.isChecked else {
                NSColor.secondaryLabelColor.setStroke()
                path.stroke()
                continue
            }
            NSColor.controlAccentColor.setFill()
            path.fill()
            let tick = NSBezierPath()
            tick.move(to: NSPoint(x: box.minX + side * 0.24, y: box.minY + side * 0.52))
            tick.line(to: NSPoint(x: box.minX + side * 0.43, y: box.minY + side * 0.72))
            tick.line(to: NSPoint(x: box.minX + side * 0.77, y: box.minY + side * 0.28))
            tick.lineWidth = max(1.5, side / 8)
            NSColor.white.setStroke()
            tick.stroke()
        }
    }

    // Symbols and matched line breaks may stick out of a line ending; allow drawing a little beyond the text.
    override var renderingSurfaceBounds: CGRect {
        var bounds = super.renderingSurfaceBounds
        if let code = look?.backgrounds.compactMap(\.code).max(by: { $0.font.pointSize < $1.font.pointSize }) {
            // In a heading it is higher than the row.
            bounds = bounds.insetBy(dx: -code.padding.width, dy: -(code.padding.height + (look?.lift ?? 0) + 2).rounded(.up))
        }
        guard let flag else { return bounds }
        return bounds.insetBy(dx: -(flag.on ? max(flag.labelWidth, 2 * flag.spaceWidth) : 2 * flag.spaceWidth), dy: 0)
    }
}

/// Line numbers next to the editor. Numbers come from the editor's `LineIndex`, so the gutter stays cheap in
/// files with millions of lines; wrapped continuation lines get no number. A double click selects the line.
/// Next to a column of text (`TextColumn`) the ruler is hidden, and the text view draws its numbers.
final class LineNumberRuler: NSRulerView {
    var lineIndex: LineIndex?
    var font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    /// Same as the editor's background.
    var background = NSColor.textBackgroundColor { didSet { needsDisplay = true } }
    private var digits = 0

    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        ruleThickness = 40
    }

    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var requiredThickness: CGFloat { ruleThickness }

    /// The last line has more or fewer digits than the ruler has room for.
    var digitsChanged: Bool { String(lineIndex?.lineCount ?? 1).count != digits }

    func invalidateThickness() {
        digits = String(lineIndex?.lineCount ?? 1).count
        let w = ("8" as NSString).size(withAttributes: [.font: font]).width
        let t = ceil(CGFloat(max(3, digits)) * w + 14)
        if abs(t - ruleThickness) > 0.5 { ruleThickness = t }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        background.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = clientView as? ZTextView, tv.numbersWidth == 0 else { return }
        // Only what the view already drew: drawing must not start a layout. New rows ask for drawing again.
        drawLabels(tv.rows(in: tv.visibleRect).filter(startsLine), of: tv) { row, height in
            let y = convert(NSPoint(x: 0, y: row.minY), from: tv).y
            return NSRect(x: 0, y: y, width: ruleThickness - 8, height: height)
        }
    }

    /// Called by the text view when it draws its background.
    func drawInText(_ dirty: NSRect) {
        guard let tv = clientView as? ZTextView else { return }
        drawLabels(tv.rows(in: tv.visibleRect).filter(startsLine), of: tv) { row, height in place(of: row, height: height, in: tv) }
    }

    /// The place of a number left of the column, or of the wide block the row is in.
    private func place(of row: DrawnRow, height: CGFloat, in tv: ZTextView) -> NSRect {
        guard let column = tv.column else { return .zero }
        let right = column.x + (row.look?.wide?.shift ?? 0) - min(column.margin, CGFloat(AppSettings.defaultTextMargin)) - 8
        return NSRect(x: right - ruleThickness, y: row.minY, width: ruleThickness, height: height)
    }

    /// Right-aligned in the places.
    private func drawLabels(_ rows: [DrawnRow], of tv: ZTextView, at place: (DrawnRow, CGFloat) -> NSRect) {
        guard let lines = lineIndex else { return }
        // A grid has the number of its first line only.
        let caretLine = lines.line(at: tv.tableCell?.range.location ?? tv.selectedRange().location)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
        let current: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        for row in rows {
            let line = lines.line(at: row.range.location), label = "\(line + 1)" as NSString
            let a = line == caretLine ? current : attrs
            let size = label.size(withAttributes: a), place = place(row, height(of: row, in: tv))
            label.draw(at: NSPoint(x: place.maxX - size.width, y: place.minY + (place.height - size.height) / 2), withAttributes: a)
        }
    }

    // MARK: Mouse

    /// A double click selects the line, as a triple click in the text does. Other clicks do nothing here.
    override func mouseDown(with event: NSEvent) {
        let y = convert(event.locationInWindow, from: nil).y
        guard event.clickCount == 2, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
              let tv = clientView as? ZTextView, selectLine(at: tv.convert(NSPoint(x: 0, y: y), from: self).y) else { return super.mouseDown(with: event) }
    }

    /// A double click in the text view. False: there is no number at `point`.
    func selectLine(atNumber point: NSPoint) -> Bool {
        guard let tv = clientView as? ZTextView, let row = tv.visibleRows().last(where: { $0.height >= 1 && $0.minY <= point.y }),
              place(of: row, height: row.height, in: tv).minX...place(of: row, height: row.height, in: tv).maxX + 4 ~= point.x else { return false }
        return selectLine(at: point.y)
    }

    /// Both take a place in the text view.
    private func selectLine(at y: CGFloat) -> Bool {
        guard let tv = clientView as? ZTextView, line(at: y) != nil else { return false }
        // The letters an input method has not finished become text, and what is after them moves.
        tv.finishComposition()
        guard let lines = lineIndex, let line = line(at: y) else { return true }
        let start = lines.start(ofLine: line), end = line + 1 < lines.lineCount ? lines.start(ofLine: line + 1) : lines.length
        // The selection first: with the cursor in a table its cell would take the focus back.
        tv.setSelectedRange(NSRange(location: start, length: end - start))
        tv.window?.makeFirstResponder(tv)
        return true
    }

    /// The line (0-based) whose row, any of them, is there; nil under the last one.
    private func line(at y: CGFloat) -> Int? {
        guard let tv = clientView as? ZTextView, let lines = lineIndex else { return nil }
        // Rows without a height are hidden.
        let rows = tv.visibleRows().filter { $0.height >= 1 }
        guard let last = rows.last, y < last.maxY else { return nil }
        // Above the first row and between two there may be a little space.
        return (rows.last { $0.minY <= y } ?? rows.first).map { lines.line(at: $0.range.location) }
    }

    /// Lines that start on the screen (0-based), with the first row of each in the coordinates of the text view.
    func visibleLines() -> [(line: Int, row: NSRect)] {
        guard let tv = clientView as? ZTextView, let lines = lineIndex else { return [] }
        return tv.visibleRows().filter(startsLine).map { row in
            (lines.line(at: row.range.location), NSRect(x: 0, y: row.minY, width: ruleThickness, height: height(of: row, in: tv)))
        }
    }

    /// The number of a grid is next to its first row.
    private func height(of row: DrawnRow, in tv: ZTextView) -> CGFloat { tv.decorations?.headerHeight(of: row) ?? row.height }

    /// Neither a wrapped row (the empty one after the last line break counts as one) nor a further piece of a very long line.
    /// Nor a line that has no height: a plugin hides it, or it is behind a widget of several lines.
    private func startsLine(_ row: DrawnRow) -> Bool {
        guard let tv = clientView as? ZTextView else { return false }
        return row.height >= 1 && row.range.location == row.paragraph.location && row.range.location <= tv.text.length && tv.text.startsLine(at: row.range.location)
    }
}
