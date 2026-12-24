import Foundation

/// Rectangular (column) selection: lines `anchorLine…headLine` × visual columns `anchorColumn…headColumn`.
/// Columns may lie past a line's end ("virtual spaces"); edits pad such lines with real spaces.
public struct BlockSelection: Equatable, Sendable {
    public var anchorLine: Int
    public var anchorColumn: Int
    public var headLine: Int
    public var headColumn: Int

    public init(anchorLine: Int, anchorColumn: Int, headLine: Int, headColumn: Int) {
        self.anchorLine = anchorLine
        self.anchorColumn = max(0, anchorColumn)
        self.headLine = headLine
        self.headColumn = max(0, headColumn)
    }

    /// A zero-width block: a caret on each of `lines` at `column`.
    public init(lines: ClosedRange<Int>, column: Int) {
        self.init(anchorLine: lines.lowerBound, anchorColumn: column, headLine: lines.upperBound, headColumn: column)
    }

    public var lines: ClosedRange<Int> { min(anchorLine, headLine)...max(anchorLine, headLine) }
    public var startColumn: Int { min(anchorColumn, headColumn) }
    public var endColumn: Int { max(anchorColumn, headColumn) }
    public var width: Int { endColumn - startColumn }
    public var lineCount: Int { lines.count }
}

/// The part of one line covered by a block.
public struct BlockSegment: Equatable, Sendable {
    public var line: Int
    /// Real characters covered (empty when the block lies beyond the line end).
    public var range: NSRange
    /// Spaces missing between the line end and the block's start column.
    public var virtualBefore: Int
}

/// Editing operations on a block selection. All functions are pure: they return edits for the caller to apply as
/// one undoable change, plus the selection to show afterwards.
public struct BlockEditor {
    public let text: NSString
    public let lines: LineIndex
    public let columns: Columns
    /// The break for the rows the editor puts together itself: the copied ones and the lines it adds.
    public let lineEnding: LineEnding

    public init(text: NSString, lines: LineIndex, columns: Columns, lineEnding: LineEnding = .lf) {
        self.text = text
        self.lines = lines
        self.columns = columns
        self.lineEnding = lineEnding
    }

    public func segments(_ b: BlockSelection) -> [BlockSegment] {
        b.lines.compactMap { line in
            guard line < lines.lineCount else { return nil }
            let r = lines.contentRange(ofLine: line)
            let s = columns.location(forColumn: b.startColumn, lineStart: r.location, lineEnd: NSMaxRange(r), in: text)
            let e = columns.location(forColumn: b.endColumn, lineStart: r.location, lineEnd: NSMaxRange(r), in: text)
            return BlockSegment(line: line, range: NSRange(location: s.location, length: e.location - s.location),
                                virtualBefore: s.virtual)
        }
    }

    /// Text of the block: one line per block row, without padding past line ends.
    public func copyText(_ b: BlockSelection) -> String {
        segments(b).map { text.substring(with: $0.range) }.joined(separator: lineEnding.sequence)
    }

    /// Types `string` (no line breaks) into every row, replacing the covered text.
    public func type(_ string: String, into b: BlockSelection) -> (edits: [TextEdit], selection: BlockSelection) {
        replace(b, rows: Array(repeating: string, count: b.lineCount))
    }

    /// Pastes `clipboard`: N lines into an N-row block go one per row; a single line goes into every row; any
    /// other count is laid out as a new block starting at the block's top-left corner, adding lines if needed.
    public func paste(_ clipboard: String, into b: BlockSelection) -> (edits: [TextEdit], selection: BlockSelection) {
        var pieces = clipboard.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        if pieces.count > 1, pieces.last == "" { pieces.removeLast() }
        if pieces.count == 1 { return replace(b, rows: Array(repeating: pieces[0], count: b.lineCount)) }
        if pieces.count == b.lineCount { return replace(b, rows: pieces) }
        let top = b.lines.lowerBound
        var rows = pieces
        var segs = segments(b)
        if pieces.count < b.lineCount {
            // Rows of the old block that the paste does not reach are cleared.
            rows += Array(repeating: "", count: b.lineCount - pieces.count)
        } else {
            // Lines below the block were not selected: insert at the block's start column there, replace nothing.
            let below = BlockSelection(lines: (b.lines.upperBound + 1)...(top + pieces.count - 1), column: b.startColumn)
            segs += segments(below)
        }
        var r = replace(segs, startColumn: b.startColumn, top: top, rows: rows)
        r.selection = BlockSelection(lines: top...(top + pieces.count - 1),
                                     column: b.startColumn + (pieces.map { columns.width(of: $0) }.max() ?? 0))
        return r
    }

    /// Replaces each row of the block with the matching entry of `rows`; rows past the end of the text are appended.
    public func replace(_ b: BlockSelection, rows: [String]) -> (edits: [TextEdit], selection: BlockSelection) {
        replace(segments(b), startColumn: b.startColumn, top: b.lines.lowerBound, rows: rows)
    }

    /// Replaces `segs[i]` with `rows[i]`; rows without a segment (past the end of the text) are appended as new lines
    /// indented to `startColumn`.
    private func replace(_ segs: [BlockSegment], startColumn: Int, top: Int,
                         rows: [String]) -> (edits: [TextEdit], selection: BlockSelection) {
        var edits: [TextEdit] = []
        for (i, seg) in segs.enumerated() where i < rows.count {
            let piece = rows[i]
            if piece.isEmpty && seg.range.length == 0 { continue }
            edits.append(TextEdit(seg.range, (piece.isEmpty ? "" : .spaces(seg.virtualBefore)) + piece))
        }
        if rows.count > segs.count {
            var tail = ""
            for piece in rows[segs.count...] { tail += lineEnding.sequence + .spaces(startColumn) + piece }
            if let last = edits.last, NSMaxRange(last.range) == text.length, segs.last?.line == lines.lineCount - 1 {
                edits[edits.count - 1].replacement += tail
            } else {
                edits.append(TextEdit(NSRange(location: text.length, length: 0), tail))
            }
        }
        let widths = rows.map { columns.width(of: $0, startingAt: startColumn) }
        let col = startColumn + (widths.max() ?? 0)
        let last = top + max(rows.count, 1) - 1
        return (edits, BlockSelection(lines: top...max(last, top), column: col))
    }

    /// ⌫: a block with width deletes its contents; a zero-width block deletes one column to the left on every row.
    public func deleteBackward(_ b: BlockSelection) -> (edits: [TextEdit], selection: BlockSelection) {
        if b.width > 0 { return replace(b, rows: Array(repeating: "", count: b.lineCount)) }
        guard b.startColumn > 0 else { return ([], b) }
        let wider = BlockSelection(anchorLine: b.anchorLine, anchorColumn: b.startColumn - 1,
                                   headLine: b.headLine, headColumn: b.startColumn)
        var edits: [TextEdit] = []
        for seg in segments(wider) where seg.range.length > 0 { edits.append(TextEdit(seg.range, "")) }
        return (edits, BlockSelection(lines: b.lines, column: b.startColumn - 1))
    }

    /// ⌦: deletes the block's contents, or one column to the right on every row of a zero-width block.
    public func deleteForward(_ b: BlockSelection) -> (edits: [TextEdit], selection: BlockSelection) {
        if b.width > 0 { return replace(b, rows: Array(repeating: "", count: b.lineCount)) }
        let wider = BlockSelection(anchorLine: b.anchorLine, anchorColumn: b.startColumn,
                                   headLine: b.headLine, headColumn: b.startColumn + 1)
        var edits: [TextEdit] = []
        for seg in segments(wider) where seg.range.length > 0 { edits.append(TextEdit(seg.range, "")) }
        return (edits, BlockSelection(lines: b.lines, column: b.startColumn))
    }
}

/// Several independent carets/selections (⌘+click). Typing replaces every range.
public enum MultiCursor {
    /// Ranges sorted, overlapping ones merged.
    public static func normalize(_ ranges: [NSRange]) -> [NSRange] {
        var out: [NSRange] = []
        for r in ranges.sorted(by: { $0.location < $1.location }) {
            if let last = out.last, r.location <= NSMaxRange(last) {
                out[out.count - 1] = NSUnionRange(last, r)
            } else {
                out.append(r)
            }
        }
        return out
    }

    public static func type(_ string: String, ranges: [NSRange]) -> (edits: [TextEdit], carets: [Int]) {
        let rs = normalize(ranges)
        let edits = rs.map { TextEdit($0, string) }
        let n = (string as NSString).length
        var shift = 0
        var carets: [Int] = []
        for r in rs {
            carets.append(r.location + shift + n)
            shift += n - r.length
        }
        return (edits, carets)
    }

    public static func deleteBackward(ranges: [NSRange], in s: NSString) -> (edits: [TextEdit], carets: [Int]) {
        delete(ranges: ranges, in: s, forward: false)
    }

    public static func deleteForward(ranges: [NSRange], in s: NSString) -> (edits: [TextEdit], carets: [Int]) {
        delete(ranges: ranges, in: s, forward: true)
    }

    /// The character that a Delete key removes at `i`; a CRLF is one.
    private static func character(at i: Int, in s: NSString) -> NSRange {
        let c = s.character(at: i)
        if c == 0x0D, i + 1 < s.length, s.character(at: i + 1) == 0x0A { return NSRange(location: i, length: 2) }
        if c == 0x0A, i > 0, s.character(at: i - 1) == 0x0D { return NSRange(location: i - 1, length: 2) }
        return s.rangeOfComposedCharacterSequence(at: i)
    }

    private static func delete(ranges: [NSRange], in s: NSString, forward: Bool) -> (edits: [TextEdit], carets: [Int]) {
        let rs = normalize(ranges.map { r -> NSRange in
            if r.length > 0 { return r }
            if forward {
                guard r.location < s.length else { return r }
                return character(at: r.location, in: s)
            }
            guard r.location > 0 else { return r }
            return character(at: r.location - 1, in: s)
        })
        var edits: [TextEdit] = []
        var carets: [Int] = []
        var shift = 0
        for r in rs {
            if r.length > 0 { edits.append(TextEdit(r, "")) }
            carets.append(r.location + shift)
            shift -= r.length
        }
        return (edits, carets)
    }
}
