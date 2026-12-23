import Foundation

public enum CaseChange: Sendable { case upper, lower, title, invert }

/// Line-oriented commands (duplicate, delete, move, indent, case). Each returns one edit and the new selection,
/// so the caller applies it as a single undo step.
public struct LineOperations {
    public let text: NSString
    public let lines: LineIndex

    public init(text: NSString, lines: LineIndex) {
        self.text = text
        self.lines = lines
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

    /// Characters of `span` including the final "\n" when there is one.
    private func fullRange(_ span: ClosedRange<Int>) -> NSRange {
        let s = lines.start(ofLine: span.lowerBound)
        let e = span.upperBound + 1 < lines.lineCount ? lines.start(ofLine: span.upperBound + 1) : text.length
        return NSRange(location: s, length: e - s)
    }

    private func contentRange(_ span: ClosedRange<Int>) -> NSRange {
        let s = lines.start(ofLine: span.lowerBound)
        return NSRange(location: s, length: lines.contentEnd(ofLine: span.upperBound) - s)
    }

    public func duplicate(_ sel: NSRange) -> Result {
        let span = lineSpan(sel)
        let body = contentRange(span)
        let copy = text.substring(with: body)
        let insertAt = NSMaxRange(body)
        let shift = (copy as NSString).length + 1
        return (TextEdit(NSRange(location: insertAt, length: 0), "\n" + copy),
                NSRange(location: sel.location + shift, length: sel.length))
    }

    public func delete(_ sel: NSRange) -> Result {
        let span = lineSpan(sel)
        var r = fullRange(span)
        let isLast = span.upperBound == lines.lineCount - 1
        if isLast, span.lowerBound > 0 { r = NSRange(location: r.location - 1, length: r.length + 1) }
        let caretLine = isLast && span.lowerBound > 0 ? span.lowerBound - 1 : span.lowerBound
        let caret = isLast && span.lowerBound > 0 ? lines.start(ofLine: caretLine) : r.location
        return (TextEdit(r, ""), NSRange(location: caret, length: 0))
    }

    /// Moves the selected lines one line up. Nil at the top of the text.
    public func moveUp(_ sel: NSRange) -> Result? {
        let span = lineSpan(sel)
        guard span.lowerBound > 0 else { return nil }
        let above = span.lowerBound - 1
        let block = text.substring(with: contentRange(span))
        let prev = text.substring(with: lines.contentRange(ofLine: above))
        let r = NSRange(location: lines.start(ofLine: above), length: lines.contentEnd(ofLine: span.upperBound) - lines.start(ofLine: above))
        let shift = (prev as NSString).length + 1
        return (TextEdit(r, block + "\n" + prev), NSRange(location: sel.location - shift, length: sel.length))
    }

    public func moveDown(_ sel: NSRange) -> Result? {
        let span = lineSpan(sel)
        guard span.upperBound + 1 < lines.lineCount else { return nil }
        let below = span.upperBound + 1
        let block = text.substring(with: contentRange(span))
        let next = text.substring(with: lines.contentRange(ofLine: below))
        let r = NSRange(location: lines.start(ofLine: span.lowerBound),
                        length: lines.contentEnd(ofLine: below) - lines.start(ofLine: span.lowerBound))
        let shift = (next as NSString).length + 1
        return (TextEdit(r, next + "\n" + block), NSRange(location: sel.location + shift, length: sel.length))
    }

    /// Tab on a multi-line selection: one indent level at the start of every non-empty line.
    public func indent(_ sel: NSRange, unit: String) -> Result {
        let span = lineSpan(sel)
        let r = contentRange(span)
        let rows = text.substring(with: r).components(separatedBy: "\n")
        let out = rows.map { $0.isEmpty ? $0 : unit + $0 }.joined(separator: "\n")
        return (TextEdit(r, out), NSRange(location: r.location, length: (out as NSString).length))
    }

    /// ⇧Tab: removes one leading tab or up to `tabWidth` leading spaces from every selected line.
    public func outdent(_ sel: NSRange, tabWidth: Int) -> Result {
        let span = lineSpan(sel)
        let r = contentRange(span)
        let rows = text.substring(with: r).components(separatedBy: "\n")
        var removedOnFirst = 0
        let out = rows.enumerated().map { i, row -> String in
            var n = 0
            if row.hasPrefix("\t") { n = 1 } else {
                for ch in row.prefix(tabWidth) { if ch == " " { n += 1 } else { break } }
            }
            if i == 0 { removedOnFirst = n }
            return String(row.dropFirst(n))
        }.joined(separator: "\n")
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
