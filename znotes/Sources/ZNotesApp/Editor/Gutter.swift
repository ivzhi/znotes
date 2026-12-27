import AppKit
import ZNotesCore

/// Draws spaces, tabs, line breaks, NBSP and other invisible characters on top of a paragraph's text.
final class InvisiblesFlag {
    var on = false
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
        fill(shown, with: Theme.searchMatch, marksBreaks: true, at: point, in: context)
    }

    /// The place of `shown`, ranges relative to the fragment in the order of the text.
    private func fill(_ shown: [NSRange], with color: NSColor, marksBreaks: Bool, at point: CGPoint, in context: CGContext) {
        guard !shown.isEmpty, let manager = textLayoutManager, let content = manager.textContentManager else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(color.cgColor)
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
                        context.fill(rect.offsetBy(dx: point.x, dy: point.y))
                        rect = part
                    }
                }
                if !rect.isNull { context.fill(rect.offsetBy(dx: point.x, dy: point.y)) }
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
        if let container = textLayoutManager?.textContainer, container.widthTracksTextView {
            x = min(x, container.size.width - layoutFragmentFrame.minX - width)
        }
        for c in first..<NSMaxRange(r) {
            left[c - r.location] = x
            x += flag.spaceWidth
            right[c - r.location] = x
        }
    }

    /// What decorations of plugins add to the paragraph.
    private var look: ParagraphLook? { (textElement as? ColoredParagraph)?.look }

    /// In this order: backgrounds of the plugins, matches, the text in the colors of the syntax and the plugins, check boxes,
    /// invisibles.
    override func draw(at point: CGPoint, in context: CGContext) {
        let look = look
        for background in look?.backgrounds ?? [] {
            if let color = Theme.color(token: background.color) {
                fill([background.range], with: color, marksBreaks: false, at: point, in: context)
            }
        }
        drawMatches(at: point, in: context)
        super.draw(at: point, in: context)
        if let look { drawCheckboxes(of: look, at: point, in: context) }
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
                let c = str.character(at: i)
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
        guard let flag else { return super.renderingSurfaceBounds }
        return super.renderingSurfaceBounds.insetBy(dx: -(flag.on ? max(flag.labelWidth, 2 * flag.spaceWidth) : 2 * flag.spaceWidth), dy: 0)
    }
}

/// Line numbers next to the editor. Numbers come from the editor's `LineIndex`, so the gutter stays cheap in
/// files with millions of lines; wrapped continuation lines get no number. A double click selects the line.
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
        // A grid has the number of its first line only.
        let caretLine = (clientView as? ZTextView).flatMap { tv in lineIndex?.line(at: tv.tableCell?.range.location ?? tv.selectedRange().location) }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
        let current: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        // Only what the view already drew: drawing must not start a layout. New rows ask for drawing again.
        let rows = (clientView as? ZTextView).map { $0.rows(in: $0.visibleRect) } ?? []
        for (line, row) in lines(in: rows) {
            let label = "\(line + 1)" as NSString
            let a = line == caretLine ? current : attrs
            let size = label.size(withAttributes: a)
            label.draw(at: NSPoint(x: ruleThickness - 8 - size.width, y: row.minY + (row.height - size.height) / 2), withAttributes: a)
        }
    }

    // MARK: Mouse

    /// A double click selects the line, as a triple click in the text does. Other clicks do nothing here.
    override func mouseDown(with event: NSEvent) {
        let y = convert(event.locationInWindow, from: nil).y
        guard event.clickCount == 2, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
              let tv = clientView as? ZTextView, line(at: y) != nil else { return super.mouseDown(with: event) }
        // The letters an input method has not finished become text, and what is after them moves.
        tv.finishComposition()
        guard let lines = lineIndex, let line = line(at: y) else { return }
        let start = lines.start(ofLine: line), end = line + 1 < lines.lineCount ? lines.start(ofLine: line + 1) : lines.length
        // The selection first: with the cursor in a table its cell would take the focus back.
        tv.setSelectedRange(NSRange(location: start, length: end - start))
        window?.makeFirstResponder(tv)
    }

    /// The line (0-based) whose row, any of them, is at `y` of the ruler; nil under the last one.
    private func line(at y: CGFloat) -> Int? {
        guard let tv = clientView as? ZTextView, let lines = lineIndex else { return nil }
        let y = tv.convert(NSPoint(x: 0, y: y), from: self).y
        // Rows without a height are hidden.
        let rows = tv.visibleRows().filter { $0.height >= 1 }
        guard let last = rows.last, y < last.maxY else { return nil }
        // Above the first row and between two there may be a little space.
        return (rows.last { $0.minY <= y } ?? rows.first).map { lines.line(at: $0.range.location) }
    }

    /// Lines that start on the screen (0-based), with the first row of each in the ruler's coordinates.
    func visibleLines() -> [(line: Int, row: NSRect)] {
        lines(in: (clientView as? ZTextView)?.visibleRows() ?? [])
    }

    private func lines(in rows: ArraySlice<DrawnRow>) -> [(line: Int, row: NSRect)] {
        guard let tv = clientView as? ZTextView, let lines = lineIndex else { return [] }
        return rows.compactMap { row in
            // Neither a wrapped row (the empty one after the last line break counts as one) nor a further piece of a very
            // long line.
            // Nor a line that has no height: a plugin hides it, or it is behind a widget of several lines.
            guard row.height >= 1, row.range.location == row.paragraph.location, row.range.location <= tv.text.length, tv.text.startsLine(at: row.range.location) else { return nil }
            let p = convert(NSPoint(x: 0, y: row.minY), from: tv)
            // The number of a grid is next to its first row.
            let height = tv.decorations?.headerHeight(of: row) ?? row.height
            return (lines.line(at: row.range.location), NSRect(x: 0, y: p.y, width: ruleThickness, height: height))
        }
    }
}
