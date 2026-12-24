import Foundation

/// Editing rules of the indent: Enter, Backspace, closing brackets, and conversion between tabs and spaces.
public struct AutoIndent {
    public let text: NSString
    public let lines: LineIndex
    public let style: IndentStyle
    public let tabWidth: Int
    /// Language of the tab is known: Enter after `{ [ (` adds a level (Python: after `:` too).
    public let smart: Bool
    public let colonOpensBlock: Bool
    /// The break that Enter inserts.
    public let lineEnding: LineEnding

    public init(text: NSString, lines: LineIndex, style: IndentStyle, tabWidth: Int, language: SyntaxLanguage?,
                lineEnding: LineEnding = .lf) {
        self.text = text
        self.lines = lines
        self.style = style
        self.tabWidth = max(1, tabWidth)
        self.smart = language != nil
        self.colonOpensBlock = language?.name == "Python"
        self.lineEnding = lineEnding
    }

    private static let pairs: [unichar: unichar] = [0x7B: 0x7D, 0x5B: 0x5D, 0x28: 0x29] // { } [ ] ( )

    private func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 }

    /// Leading blanks of the line containing `loc`: its start and the end of the blanks.
    public func leadingBlanks(at loc: Int) -> NSRange {
        let line = lines.line(at: loc)
        let start = lines.start(ofLine: line)
        let end = lines.contentEnd(ofLine: line)
        var j = start
        while j < end, isSpace(text.character(at: j)) { j += 1 }
        return NSRange(location: start, length: j - start)
    }

    public struct Insertion: Equatable {
        public var edit: TextEdit
        /// Caret position relative to the start of the replacement.
        public var caretOffset: Int
    }

    /// Enter: new line with the indent of the current one (FR-5), one level deeper after an opening bracket (FR-6).
    public func newline(replacing sel: NSRange) -> Insertion {
        let blanks = leadingBlanks(at: sel.location)
        let indentEnd = min(NSMaxRange(blanks), sel.location)
        var indent = text.substring(with: NSRange(location: blanks.location, length: indentEnd - blanks.location))
        let inIndent = sel.location <= NSMaxRange(blanks)
        var opener: unichar?
        if smart, !inIndent {
            var k = sel.location - 1
            while k >= blanks.location, isSpace(text.character(at: k)) { k -= 1 }
            if k >= blanks.location {
                let c = text.character(at: k)
                if IndentStyle.openers.contains(c) || (colonOpensBlock && c == 0x3A) { opener = c }
            }
        }
        if opener != nil { indent += style.unit }
        // Between a bracket pair `{|}`: the closing bracket goes to its own line.
        if let o = opener, let close = AutoIndent.pairs[o], sel.location > 0, NSMaxRange(sel) < text.length,
           text.character(at: sel.location - 1) == o, text.character(at: NSMaxRange(sel)) == close {
            let base = text.substring(with: NSRange(location: blanks.location, length: indentEnd - blanks.location))
            let br = lineEnding.sequence
            let body = br + indent + br + base
            return Insertion(edit: TextEdit(sel, body), caretOffset: ((br + indent) as NSString).length)
        }
        let body = lineEnding.sequence + indent
        return Insertion(edit: TextEdit(sel, body), caretOffset: (body as NSString).length)
    }

    /// Backspace inside the spaces at the start of a line removes back to the previous level (FR-7).
    /// Nil when the normal Backspace should run.
    public func backspace(caret: Int) -> TextEdit? {
        guard caret > 0 else { return nil }
        let line = lines.line(at: caret)
        let start = lines.start(ofLine: line)
        let col = caret - start
        guard col > 0, let width = style.spaceCount.map({ max(1, $0) }) else { return nil }
        for k in start..<caret where text.character(at: k) != 0x20 { return nil }
        let remove = min(col, col % width == 0 ? width : col % width)
        return TextEdit(NSRange(location: caret - remove, length: remove), "")
    }

    /// A closing bracket typed first on a line takes one level off the indent (FR-8). Returns the range of blanks
    /// to drop, directly before the caret; nil when nothing changes.
    public func dedentForClosingBracket(_ typed: String, caret: Int) -> NSRange? {
        guard smart, typed.utf16.count == 1, let c = typed.utf16.first, c == 0x7D || c == 0x5D || c == 0x29 else { return nil }
        let start = lines.start(ofLine: lines.line(at: caret))
        guard caret > start else { return nil }
        for k in start..<caret where !isSpace(text.character(at: k)) { return nil }
        if text.character(at: caret - 1) == 0x09 { return NSRange(location: caret - 1, length: 1) }
        let width = max(1, style.spaceCount ?? tabWidth)
        var run = 0
        var k = caret - 1
        while k >= start, text.character(at: k) == 0x20 { run += 1; k -= 1 }
        guard run > 0 else { return nil }
        let remove = min(run, run % width == 0 ? width : run % width)
        return NSRange(location: caret - remove, length: remove)
    }

    /// Rewrites the blanks at the start of every line in the style `target` (FR-10). Tabs count as `tabWidth`
    /// columns; `unitWidth` is the number of columns of one level in the target.
    public func convertLeadingBlanks(to target: IndentStyle, unitWidth: Int) -> [TextEdit] {
        var edits: [TextEdit] = []
        let unitW = max(1, unitWidth)
        for line in 0..<lines.lineCount {
            let blanks = leadingBlanks(at: lines.start(ofLine: line))
            guard blanks.length > 0 else { continue }
            var col = 0
            for k in blanks.location..<NSMaxRange(blanks) {
                col += text.character(at: k) == 0x09 ? tabWidth - col % tabWidth : 1
            }
            // Blank-only lines keep nothing to indent: leave them alone.
            if blanks.location + blanks.length >= lines.contentEnd(ofLine: line) { continue }
            let replacement: String
            switch target {
            case .spaces: replacement = String(repeating: " ", count: col)
            case .tabs: replacement = String(repeating: "\t", count: col / unitW) + String(repeating: " ", count: col % unitW)
            }
            if replacement != text.substring(with: blanks) { edits.append(TextEdit(blanks, replacement)) }
        }
        return edits
    }
}

extension IndentStyle {
    static let openers: Set<unichar> = [0x7B, 0x5B, 0x28]
}
