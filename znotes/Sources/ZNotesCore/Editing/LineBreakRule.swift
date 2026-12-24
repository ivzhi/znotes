import Foundation

/// A CR right before a LF reads as one CRLF, so an edit that brings a lone CR and a lone LF together would lose a
/// line. The rule: in such a run of breaks (no text between them) the lone LFs go first and the lone CRs after them;
/// CRLF pairs stay where they are. The kinds and their number, and the number of lines, do not change.
///
/// Only the order of one-character breaks changes, so the length of the result and the place of every line start are
/// those of the edits as given: a caret or selection computed for them stays right. (Do not compute it with `map` of
/// the returned edits, which may be joined into one.)
///
/// Not for edits that must be literal: search and replace, converting the whole file, undo and redo.
public enum LineBreakRule {
    private static let cr: unichar = 0x0D, lf: unichar = 0x0A

    private static func isBreak(_ c: unichar) -> Bool { c == cr || c == lf }

    /// Collects pieces that will stand next to each other. A CRLF inside one piece is a pair; a CR that ends a piece
    /// and a LF that starts a later one are two breaks.
    private struct Assembly {
        var out: [unichar] = []
        /// Places in `out` of the lone breaks of the current run.
        private var lone: [Int] = []
        private var afterLoneCR = false
        private var collides = false
        private(set) var reordered = false

        mutating func add<C: RandomAccessCollection>(_ piece: C) where C.Element == unichar {
            var i = piece.startIndex
            while i < piece.endIndex {
                let c = piece[i]
                let next = piece.index(after: i)
                if c == cr, next < piece.endIndex, piece[next] == lf {
                    out.append(cr)
                    out.append(lf)
                    afterLoneCR = false
                    i = piece.index(after: next)
                    continue
                }
                if isBreak(c) {
                    if c == lf, afterLoneCR { collides = true }
                    lone.append(out.count)
                    afterLoneCR = c == cr
                } else {
                    endRun()
                }
                out.append(c)
                i = next
            }
        }

        mutating func endRun() {
            if collides {
                let feeds = lone.reduce(0) { $0 + (out[$1] == lf ? 1 : 0) }
                for (k, place) in lone.enumerated() { out[place] = k < feeds ? lf : cr }
                reordered = true
            }
            lone.removeAll(keepingCapacity: true)
            afterLoneCR = false
            collides = false
        }

        var string: String { String(decoding: out, as: UTF16.self) }
    }

    /// The pieces put together with the breaks in order, for a command that builds its replacement from lines.
    public static func join(_ pieces: [String]) -> String {
        // Only a piece that ends with a CR can collide with what follows it.
        guard pieces.contains(where: { $0.utf16.last == cr }) else { return pieces.joined() }
        var assembly = Assembly()
        for piece in pieces { assembly.add(Array(piece.utf16)) }
        assembly.endRun()
        return assembly.string
    }

    /// The edits of one action (non-overlapping, in `text`), changed where the result would lose a line. Edits that
    /// meet the same run of breaks become one. Returns `edits` themselves when nothing has to change.
    public static func adjust(_ edits: [TextEdit], in text: NSString) -> [TextEdit] {
        // A collision needs a CR before an edit or at the end of a replacement.
        guard edits.contains(where: {
            $0.replacement.utf16.last == cr || ($0.range.location > 0 && text.character(at: $0.range.location - 1) == cr)
        }) else { return edits }

        let sorted = edits.sorted {
            ($0.range.location, $0.range.length) < ($1.range.location, $1.range.length)
        }
        func unchanged(_ from: Int, _ to: Int) -> [unichar] {
            guard to > from else { return [] }
            var units = [unichar](repeating: 0, count: to - from)
            text.getCharacters(&units, range: NSRange(location: from, length: to - from))
            return units
        }
        func breaksEnd(after location: Int) -> Int {
            var end = location
            while end < text.length, isBreak(text.character(at: end)) { end += 1 }
            return end
        }

        var out: [TextEdit] = []
        var changed = false
        var first = 0
        while first < sorted.count {
            // The breaks around the edit, and the following edits that reach into them.
            var start = sorted[first].range.location
            while start > 0, isBreak(text.character(at: start - 1)) { start -= 1 }
            var end = breaksEnd(after: NSMaxRange(sorted[first].range))
            var next = first + 1
            while next < sorted.count, sorted[next].range.location <= end {
                if NSMaxRange(sorted[next].range) > end { end = breaksEnd(after: NSMaxRange(sorted[next].range)) }
                next += 1
            }

            var assembly = Assembly()
            var position = start
            for edit in sorted[first..<next] {
                assembly.add(unchanged(position, edit.range.location))
                assembly.add(Array(edit.replacement.utf16))
                position = NSMaxRange(edit.range)
            }
            assembly.add(unchanged(position, end))
            assembly.endRun()
            if assembly.reordered {
                out.append(TextEdit(NSRange(location: start, length: end - start), assembly.string))
                changed = true
            } else {
                out.append(contentsOf: sorted[first..<next])
            }
            first = next
        }
        return changed ? out : edits
    }
}
