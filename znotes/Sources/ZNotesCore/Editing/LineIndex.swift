import Foundation

/// Start offsets (UTF-16) of every line of a text and the kind of break that ends it: LF, CR and CRLF all end a
/// line, also mixed in one text. Lookups are O(log n); an edit costs one scan of
/// the edited range plus a shift of the following offsets, so line numbers stay cheap in very large files.
public final class LineIndex {
    /// One number per line: `start << 2 | kind`, where kind is the break that ends the previous line.
    private var packed: [Int] = [0]
    /// How many breaks of each kind there are, indexed by kind (0 is unused).
    private var counts = [0, 0, 0, 0]
    private static let lf = 1, crlf = 2, cr = 3
    public var starts: [Int] { packed.map { $0 >> 2 } }
    public private(set) var length = 0

    public init(_ s: NSString = "") { rebuild(s) }

    public func rebuild(_ s: NSString) {
        var out: [Int] = [0]
        out.reserveCapacity(max(16, s.length / 40))
        var found = [0, 0, 0, 0]
        Self.scanBreaks(s, NSRange(location: 0, length: s.length)) { end, kind in
            out.append(end << 2 | kind)
            found[kind] += 1
        }
        packed = out
        counts = found
        length = s.length
    }

    public var lineCount: Int { packed.count }

    /// Number of line breaks of the kind `ending` in the text.
    public func count(of ending: LineEnding) -> Int {
        switch ending {
        case .lf: return counts[Self.lf]
        case .crlf: return counts[Self.crlf]
        case .cr: return counts[Self.cr]
        }
    }

    /// The break that ends the line; nil for the last one.
    public func ending(ofLine line: Int) -> LineEnding? {
        let l = min(max(0, line), packed.count - 1)
        guard l + 1 < packed.count else { return nil }
        switch packed[l + 1] & 3 {
        case Self.crlf: return .crlf
        case Self.cr: return .cr
        default: return .lf
        }
    }

    /// 0-based line containing `location` (a location right after a line break belongs to the next line).
    public func line(at location: Int) -> Int {
        max(0, upperBound(location) - 1)
    }

    public func start(ofLine line: Int) -> Int { packed[min(max(0, line), packed.count - 1)] >> 2 }

    /// End of the line's text, before its break.
    public func contentEnd(ofLine line: Int) -> Int {
        let l = min(max(0, line), packed.count - 1)
        guard l + 1 < packed.count else { return length }
        let next = packed[l + 1]
        return (next >> 2) - (next & 3 == Self.crlf ? 2 : 1)
    }

    public func contentRange(ofLine line: Int) -> NSRange {
        let s = start(ofLine: line)
        return NSRange(location: s, length: contentEnd(ofLine: line) - s)
    }

    /// There are breaks of another kind than `ending`.
    public func hasBreaks(otherThan ending: LineEnding) -> Bool { count(of: ending) < lineCount - 1 }

    /// Where `location` is after every break became `ending`: on the same line, at the same distance from its start.
    /// A place between the CR and the LF of a pair goes to the end of the line.
    public func location(_ location: Int, afterConvertingTo ending: LineEnding) -> Int {
        let line = self.line(at: location), size = ending == .crlf ? 2 : 1
        var pairs = 0
        for l in 0..<line where packed[l + 1] & 3 == Self.crlf { pairs += 1 }
        let moved = line * size - (line + pairs)
        return min(location, contentEnd(ofLine: line)) + moved
    }

    /// From the first to the last break of another kind than `ending`; nil when there is none.
    public func rangeOfBreaks(otherThan ending: LineEnding) -> NSRange? {
        guard hasBreaks(otherThan: ending) else { return nil }
        let own = ending == .lf ? Self.lf : ending == .crlf ? Self.crlf : Self.cr
        guard let first = packed.dropFirst().firstIndex(where: { $0 & 3 != own }),
              let last = packed.lastIndex(where: { $0 & 3 != own && $0 & 3 != 0 }) else { return nil }
        let start = contentEnd(ofLine: first - 1)
        return NSRange(location: start, length: (packed[last] >> 2) - start)
    }

    /// Parts of `range` outside the lines longer than `limit`, in order; neighboring short lines stay together.
    public func ranges(in range: NSRange, withoutLinesLongerThan limit: Int) -> [NSRange] {
        var out: [NSRange] = []
        var from = range.location
        let end = NSMaxRange(range)
        func add(_ to: Int) { if to > from { out.append(NSRange(location: from, length: to - from)) } }
        for l in line(at: range.location)...line(at: end) where contentRange(ofLine: l).length > limit {
            add(min(end, start(ofLine: l)))
            from = min(end, contentEnd(ofLine: l))
        }
        add(end)
        return out
    }

    /// Keeps the index in sync after `s` was edited: `editedRange` is in the new text.
    public func update(_ s: NSString, editedRange: NSRange, changeInLength delta: Int) {
        // One character more on both sides: the edit may join or cut a CRLF there.
        let from = max(0, editedRange.location - 1)
        let to = min(s.length, NSMaxRange(editedRange) + 1)
        let i = upperBound(from)
        let j = upperBound(to - delta)
        for k in i..<j { counts[packed[k] & 3] -= 1 }
        var inserted: [Int] = []
        Self.scanBreaks(s, NSRange(location: from, length: to - from)) { end, kind in
            inserted.append(end << 2 | kind)
            counts[kind] += 1
        }
        packed.replaceSubrange(i..<j, with: inserted)
        if delta != 0 {
            packed.withUnsafeMutableBufferPointer { buf in
                var k = i + inserted.count
                while k < buf.count { buf[k] += delta << 2; k += 1 }
            }
        }
        length = s.length
    }

    /// First index of a line that starts after `value`.
    private func upperBound(_ value: Int) -> Int {
        var lo = 0, hi = packed.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if packed[mid] >> 2 <= value { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Reports the end and the kind of every break that ends in (range.location, NSMaxRange(range)]. The characters
    /// around the range are read too: a CR before a LF is not a break of its own.
    private static func scanBreaks(_ s: NSString, _ range: NSRange, _ found: (_ end: Int, _ kind: Int) -> Void) {
        let chunk = 1 << 16
        var buffer = [unichar](repeating: 0, count: chunk)
        var pos = range.location
        let end = NSMaxRange(range), length = s.length
        var afterCR = pos > 0 && pos < end && s.character(at: pos - 1) == 0x0D
        while pos < end {
            let n = min(chunk, end - pos)
            let next: unichar = pos + n < length ? s.character(at: pos + n) : 0
            buffer.withUnsafeMutableBufferPointer { buf in
                s.getCharacters(buf.baseAddress!, range: NSRange(location: pos, length: n))
                // `while`, not `for`: the tests run a debug build, where the iterator of a range is not inlined, and this
                // loop goes over the whole file.
                var i = 0
                while i < n {
                    let k = i
                    i += 1
                    let c = buf[k]
                    if c > 0x0D {
                        afterCR = false
                        continue
                    }
                    if c == 0x0A {
                        found(pos + k + 1, afterCR ? crlf : lf)
                    } else if c == 0x0D, (k + 1 < n ? buf[k + 1] : next) != 0x0A {
                        found(pos + k + 1, cr)
                    }
                    afterCR = c == 0x0D
                }
            }
            pos += n
        }
    }
}

public extension NSString {
    /// A real line starts at `location`. TextKit gets a very long line in several paragraphs, so the start of a
    /// paragraph does not have to be the start of a line: line numbers and replaced paragraphs check it here.
    func startsLine(at location: Int) -> Bool {
        guard location > 0 else { return true }
        let before = character(at: location - 1)
        return before == 0x0A || (before == 0x0D && (location == length || character(at: location) != 0x0A))
    }
}
