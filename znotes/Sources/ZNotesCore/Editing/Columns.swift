import Foundation

/// Visual columns of a line: a tab advances to the next multiple of `tabWidth`, a surrogate pair counts once.
public struct Columns: Sendable {
    public var tabWidth: Int

    public init(tabWidth: Int = 4) { self.tabWidth = max(1, tabWidth) }

    /// Visual column of `location` in the line that starts at `lineStart`.
    public func column(of location: Int, lineStart: Int, in s: NSString) -> Int {
        var col = 0
        var i = lineStart
        while i < location {
            let c = s.character(at: i)
            if c == 0x09 { col += tabWidth - col % tabWidth }
            else if !(0xDC00...0xDFFF).contains(c) { col += 1 }
            i += 1
        }
        return col
    }

    /// Location for visual column `column` in the line `[lineStart, lineEnd)`.
    /// Past the line end it returns the end and how many virtual spaces are missing; a column inside a tab snaps
    /// to the tab's start.
    public func location(forColumn column: Int, lineStart: Int, lineEnd: Int, in s: NSString) -> (location: Int, virtual: Int) {
        var col = 0
        var i = lineStart
        while i < lineEnd {
            if col >= column { return (i, 0) }
            let c = s.character(at: i)
            var next = col
            if c == 0x09 { next += tabWidth - col % tabWidth } else if !(0xDC00...0xDFFF).contains(c) { next += 1 }
            if next > column { return (i, 0) }
            col = next
            i += 1
            // keep surrogate pairs together
            if i < lineEnd, (0xDC00...0xDFFF).contains(s.character(at: i)) { i += 1 }
        }
        return (lineEnd, max(0, column - col))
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
