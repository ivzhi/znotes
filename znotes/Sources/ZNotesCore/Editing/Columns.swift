import Foundation

/// Visual columns of a line: a tab advances to the next multiple of `tabWidth`, a surrogate pair counts once.
public struct Columns: Sendable {
    public var tabWidth: Int

    public init(tabWidth: Int = 4) { self.tabWidth = max(1, tabWidth) }

    /// Visual column of `location` in the line that starts at `lineStart`.
    public func column(of location: Int, lineStart: Int, in s: NSString) -> Int {
        var col = 0
        Self.forEachBlock(of: s, from: lineStart, to: location) { block, _ in
            if let width = Self.widthWithoutTabs(block) { col += width; return true }
            for c in block {
                if c == 0x09 { col += tabWidth - col % tabWidth }
                else if c & 0xFC00 != 0xDC00 { col += 1 }
            }
            return true
        }
        return col
    }

    /// Location for visual column `column` in the line `[lineStart, lineEnd)`.
    /// Past the line end it returns the end and how many virtual spaces are missing; a column inside a tab snaps
    /// to the tab's start.
    public func location(forColumn column: Int, lineStart: Int, lineEnd: Int, in s: NSString) -> (location: Int, virtual: Int) {
        var col = 0
        var found: Int?
        Self.forEachBlock(of: s, from: lineStart, to: lineEnd) { block, start in
            if let width = Self.widthWithoutTabs(block), col + width < column { col += width; return true }
            for (k, c) in block.enumerated() {
                if c & 0xFC00 == 0xDC00, start + k > lineStart { continue } // stays with the first half of the pair
                let next = c == 0x09 ? col + tabWidth - col % tabWidth : c & 0xFC00 == 0xDC00 ? col : col + 1
                if col >= column || next > column { found = start + k; return false }
                col = next
            }
            return true
        }
        return found.map { ($0, 0) } ?? (lineEnd, max(0, column - col))
    }

    /// Columns of a block, or nil when it has tabs. Explicit vectors: the compiler leaves a plain loop several times
    /// slower, and Tab at the end of a line of 50 million characters would take longer than 50 ms.
    private static func widthWithoutTabs(_ block: UnsafeBufferPointer<unichar>) -> Int? {
        typealias Vector = SIMD16<UInt16>
        let bytes = UnsafeRawBufferPointer(block), whole = block.count / Vector.scalarCount * Vector.scalarCount
        let tab = Vector(repeating: 0x09), mask = Vector(repeating: 0xFC00), low = Vector(repeating: 0xDC00)
        let one = Vector(repeating: 1)
        var tabs = Vector.zero, halves = Vector.zero // a block is shorter than 65 536
        for i in stride(from: 0, to: whole, by: Vector.scalarCount) {
            let v = bytes.loadUnaligned(fromByteOffset: i * 2, as: Vector.self)
            tabs.replace(with: one, where: v .== tab)
            halves = halves.replacing(with: halves &+ one, where: v & mask .== low)
        }
        guard tabs == .zero else { return nil }
        var second = (0..<Vector.scalarCount).reduce(0) { $0 + Int(halves[$1]) }
        for c in block[whole...] {
            if c == 0x09 { return nil }
            if c & 0xFC00 == 0xDC00 { second += 1 }
        }
        return block.count - second
    }

    /// Reads `[from, to)` in blocks: a call per character would take seconds in a line of tens of millions.
    /// `body` gets the characters and the location of the first one; false stops.
    private static func forEachBlock(of s: NSString, from: Int, to: Int,
                                     _ body: (UnsafeBufferPointer<unichar>, Int) -> Bool) {
        guard from < to else { return }
        withUnsafeTemporaryAllocation(of: unichar.self, capacity: min(to - from, 1 << 14)) { buffer in
            var pos = from
            while pos < to {
                let n = min(buffer.count, to - pos)
                s.getCharacters(buffer.baseAddress!, range: NSRange(location: pos, length: n))
                guard body(UnsafeBufferPointer(rebasing: buffer[..<n]), pos) else { return }
                pos += n
            }
        }
    }

    /// Visual width of a string without line breaks.
    public func width(of text: String, startingAt startColumn: Int = 0) -> Int {
        var col = startColumn
        for u in text.utf16 {
            if u == 0x09 { col += tabWidth - col % tabWidth } else if !(0xDC00...0xDFFF).contains(u) { col += 1 }
        }
        return col - startColumn
    }
}
