import Foundation

public enum CaseChange: Sendable { case upper, lower, title, invert }

/// Line-oriented commands (duplicate, delete, move, indent, case). Each returns one edit and the new selection,
/// so the caller applies it as a single undo step.
public struct LineOperations {
    public let text: NSString
    public let lines: LineIndex
    /// The break for a line that had none. Lines that have one keep it.
    public let lineEnding: LineEnding

    public init(text: NSString, lines: LineIndex, lineEnding: LineEnding = .lf) {
        self.text = text
        self.lines = lines
        self.lineEnding = lineEnding
    }

    public typealias Result = (edit: TextEdit, selection: NSRange)

    /// Lines touched by `sel`. A selection ending right at a line start does not include that line.
    public func lineSpan(_ sel: NSRange) -> ClosedRange<Int> {
        let first = lines.line(at: sel.location)
        var last = lines.line(at: NSMaxRange(sel))
        if sel.length > 0, last > first, lines.start(ofLine: last) == NSMaxRange(sel) { last -= 1 }
        return first...last
    }

    /// The selection starts at a line start and reaches the end of its last line: Tab shifts these lines, even one.
    public func coversWholeLines(_ sel: NSRange) -> Bool {
        guard sel.length > 0 else { return false }
        let span = lineSpan(sel)
        return sel.location == lines.start(ofLine: span.lowerBound) && NSMaxRange(sel) >= lines.contentEnd(ofLine: span.upperBound)
    }

    /// Characters of `span` including the final line break when there is one.
    private func fullRange(_ span: ClosedRange<Int>) -> NSRange {
        let s = lines.start(ofLine: span.lowerBound)
        let e = span.upperBound + 1 < lines.lineCount ? lines.start(ofLine: span.upperBound + 1) : text.length
        return NSRange(location: s, length: e - s)
    }

    private func contentRange(_ span: ClosedRange<Int>) -> NSRange {
        let s = lines.start(ofLine: span.lowerBound)
        return NSRange(location: s, length: lines.contentEnd(ofLine: span.upperBound) - s)
    }

    /// The text of the line without its break.
    private func content(_ line: Int) -> String { text.substring(with: lines.contentRange(ofLine: line)) }

    /// The break of the line as it is in the text; empty for the last line.
    private func ending(_ line: Int) -> String { lines.ending(ofLine: line)?.sequence ?? "" }

    public func duplicate(_ sel: NSRange) -> Result {
        let span = lineSpan(sel)
        let full = fullRange(span)
        let copy: String
        if lines.ending(ofLine: span.upperBound) != nil {
            copy = text.substring(with: full)
        } else {
            // The last line has no break: the copy is set apart with the current one.
            copy = LineBreakRule.join([lineEnding.sequence, text.substring(with: full)])
        }
        return (TextEdit(NSRange(location: NSMaxRange(full), length: 0), copy),
                NSRange(location: sel.location + (copy as NSString).length, length: sel.length))
    }

    public func delete(_ sel: NSRange) -> Result {
        let span = lineSpan(sel)
        var r = fullRange(span)
        var caret = r.location
        if span.upperBound == lines.lineCount - 1, span.lowerBound > 0 {
            // The last line has no break of its own: the one before it goes, a CRLF as a whole.
            let previousEnd = lines.contentEnd(ofLine: span.lowerBound - 1)
            r = NSRange(location: previousEnd, length: NSMaxRange(r) - previousEnd)
            caret = lines.start(ofLine: span.lowerBound - 1)
        }
        return (TextEdit(r, ""), NSRange(location: caret, length: 0))
    }

    /// The lines of `second` put before those of `first`, which stand right above them. Every line takes its break
    /// with it; when the text ends after `second`, the break between the two stays between them.
    private func swap(_ first: ClosedRange<Int>, _ second: ClosedRange<Int>) -> (edit: TextEdit, moved: Int) {
        let r = fullRange(first.lowerBound...second.upperBound)
        let upper = text.substring(with: fullRange(first))
        let pieces: [String]
        if lines.ending(ofLine: second.upperBound) != nil {
            pieces = [text.substring(with: fullRange(second)), upper]
        } else {
            pieces = [text.substring(with: contentRange(second)), ending(first.upperBound),
                      text.substring(with: contentRange(first))]
        }
        let out = LineBreakRule.join(pieces)
        // How far the start of the lines that went down moved.
        let moved = r.length - (pieces.last! as NSString).length
        return (TextEdit(r, out), moved)
    }

    /// Moves the selected lines one line up. Nil at the top of the text.
    public func moveUp(_ sel: NSRange) -> Result? {
        let span = lineSpan(sel)
        guard span.lowerBound > 0 else { return nil }
        let above = span.lowerBound - 1
        let edit = swap(above...above, span).edit
        let shift = lines.start(ofLine: span.lowerBound) - lines.start(ofLine: above)
        return (edit, NSRange(location: sel.location - shift, length: sel.length))
    }

    public func moveDown(_ sel: NSRange) -> Result? {
        let span = lineSpan(sel)
        guard span.upperBound + 1 < lines.lineCount else { return nil }
        let below = span.upperBound + 1
        let swapped = swap(span, below...below)
        // At the end of a text that has no break there, the selected break does not come along with its line.
        let end = text.length - swapped.edit.range.length + (swapped.edit.replacement as NSString).length
        let location = min(sel.location + swapped.moved, end)
        return (swapped.edit, NSRange(location: location, length: min(sel.length, end - location)))
    }

    /// The lines of `span` changed by `change`, each with its own break; the last one without it.
    private func rewrite(_ span: ClosedRange<Int>, _ change: (Int, String) -> String) -> String {
        var pieces: [String] = []
        pieces.reserveCapacity(span.count * 2)
        for line in span {
            pieces.append(change(line - span.lowerBound, content(line)))
            if line < span.upperBound { pieces.append(ending(line)) }
        }
        return LineBreakRule.join(pieces)
    }

    /// Tab on a multi-line selection: one indent level at the start of every non-empty line.
    public func indent(_ sel: NSRange, unit: String) -> Result {
        let span = lineSpan(sel)
        let r = contentRange(span)
        let out = rewrite(span) { _, row in row.isEmpty ? row : unit + row }
        return (TextEdit(r, out), NSRange(location: r.location, length: (out as NSString).length))
    }

    /// ⇧Tab: removes one leading tab or up to `tabWidth` leading spaces from every selected line.
    public func outdent(_ sel: NSRange, tabWidth: Int) -> Result {
        let span = lineSpan(sel)
        let r = contentRange(span)
        var removedOnFirst = 0
        let out = rewrite(span) { i, row in
            var n = 0
            if row.hasPrefix("\t") { n = 1 } else {
                for ch in row.prefix(tabWidth) { if ch == " " { n += 1 } else { break } }
            }
            if i == 0 { removedOnFirst = n }
            return String(row.dropFirst(n))
        }
        let newSel: NSRange
        if sel.length == 0 {
            newSel = NSRange(location: max(r.location, sel.location - removedOnFirst), length: 0)
        } else {
            newSel = NSRange(location: r.location, length: (out as NSString).length)
        }
        return (TextEdit(r, out), newSel)
    }

    /// Changes the case of the selection, or of the word at the caret when nothing is selected.
    public func changeCase(_ sel: NSRange, to mode: CaseChange) -> Result? {
        let r = sel.length > 0 ? sel : wordRange(at: sel.location)
        guard r.length > 0 else { return nil }
        let s = text.substring(with: r)
        let out: String
        switch mode {
        case .upper: out = s.uppercased()
        case .lower: out = s.lowercased()
        case .title: out = s.capitalized
        case .invert: out = String(s.map { c -> String in
            let str = String(c)
            return str == str.uppercased() ? str.lowercased() : str.uppercased()
        }.joined())
        }
        let newSel = sel.length > 0 ? NSRange(location: r.location, length: (out as NSString).length) : sel
        return (TextEdit(r, out), newSel)
    }

    public func wordRange(at loc: Int) -> NSRange {
        func isWord(_ i: Int) -> Bool {
            guard i >= 0, i < text.length else { return false }
            let c = text.character(at: i)
            return c == 0x5F || (Unicode.Scalar(c).map { CharacterSet.alphanumerics.contains($0) } ?? false)
        }
        var s = loc, e = loc
        while isWord(s - 1) { s -= 1 }
        while isWord(e) { e += 1 }
        return NSRange(location: s, length: e - s)
    }
}
