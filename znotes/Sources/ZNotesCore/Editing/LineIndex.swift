import Foundation

/// Start offsets (UTF-16) of every line of a LF-normalized text. Lookups are O(log n); an edit costs one scan of
/// the edited range plus a shift of the following offsets, so line numbers stay cheap in very large files.
public final class LineIndex {
    public private(set) var starts: [Int] = [0]
    public private(set) var length = 0

    public init(_ s: NSString = "") { rebuild(s) }

    public func rebuild(_ s: NSString) {
        var out: [Int] = [0]
        out.reserveCapacity(max(16, s.length / 40))
        Self.scanNewlines(s, NSRange(location: 0, length: s.length)) { out.append($0 + 1) }
        starts = out
        length = s.length
    }

    public var lineCount: Int { starts.count }

    /// 0-based line containing `location` (a location right after "\n" belongs to the next line).
    public func line(at location: Int) -> Int {
        // last index with starts[i] <= location
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= location { lo = mid + 1 } else { hi = mid }
        }
        return max(0, lo - 1)
    }

    public func start(ofLine line: Int) -> Int { starts[min(max(0, line), starts.count - 1)] }

    /// End of the line's text, before its "\n".
    public func contentEnd(ofLine line: Int) -> Int {
        let l = min(max(0, line), starts.count - 1)
        return l + 1 < starts.count ? starts[l + 1] - 1 : length
    }

    public func contentRange(ofLine line: Int) -> NSRange {
        let s = start(ofLine: line)
        return NSRange(location: s, length: contentEnd(ofLine: line) - s)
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
        let loc = editedRange.location
        let oldEnd = NSMaxRange(editedRange) - delta
        let i = upperBound(loc)
        let j = upperBound(oldEnd)
        var inserted: [Int] = []
        Self.scanNewlines(s, editedRange) { inserted.append($0 + 1) }
        starts.replaceSubrange(i..<j, with: inserted)
        if delta != 0 {
            starts.withUnsafeMutableBufferPointer { buf in
                var k = i + inserted.count
                while k < buf.count { buf[k] += delta; k += 1 }
            }
        }
        length = s.length
    }

    /// First index with starts[i] > value.
    private func upperBound(_ value: Int) -> Int {
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= value { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    static func scanNewlines(_ s: NSString, _ range: NSRange, _ found: (Int) -> Void) {
        let chunk = 1 << 16
        var buffer = [unichar](repeating: 0, count: chunk)
        var pos = range.location
        let end = NSMaxRange(range)
        while pos < end {
            let n = min(chunk, end - pos)
            buffer.withUnsafeMutableBufferPointer { buf in
                s.getCharacters(buf.baseAddress!, range: NSRange(location: pos, length: n))
                for k in 0..<n where buf[k] == 0x0A { found(pos + k) }
            }
            pos += n
        }
    }
}

public extension NSString {
    /// A real line starts at `location`. TextKit gets a very long line in several paragraphs, so the start of a
    /// paragraph does not have to be the start of a line: line numbers and replaced paragraphs check it here.
    func startsLine(at location: Int) -> Bool { location == 0 || character(at: location - 1) == 0x0A }
}
