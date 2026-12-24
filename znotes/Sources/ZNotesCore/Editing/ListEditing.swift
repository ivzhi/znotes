import Foundation

public enum ListKind: Sendable, Equatable { case checklist, bulleted, numbered }

public enum ListCommand: Sendable, Equatable {
    /// Turns the lines into a list of this kind; when they all are of it already, removes the markers.
    case toggle(ListKind)
    /// Checks the checklist items among the lines, or unchecks them when all are checked.
    case toggleDone
}

/// The start of a line read as a list item: "indent, marker, space, text". Only the start of the line is read.
public struct ListLine: Equatable, Sendable {
    /// Offset of the first non-blank character in the line.
    public var indentLength = 0
    /// Columns of the indent; a tab goes to the next multiple of 4, as in GFM.
    public var indentColumns = 0
    public var isBlank = false
    /// Nil when the line is not a list item.
    public var kind: ListKind?
    /// Characters of the marker with the space after it.
    public var markerLength = 0
    public var number: Int?
    /// "." or ")" of a numbered item.
    public var delimiter = "."
    public var isDone = false

    /// Columns from the indent to the text of the item: a nested item starts at least there. The text of a checklist
    /// item starts right after "- ".
    var contentWidth: Int { kind == .numbered ? markerLength : 2 }

    public init(text: NSString, range: NSRange) {
        let start = range.location, end = NSMaxRange(range)
        var i = start
        while i < end {
            let c = text.character(at: i)
            if c == 0x20 { indentColumns += 1 } else if c == 0x09 { indentColumns += 4 - indentColumns % 4 } else { break }
            i += 1
        }
        indentLength = i - start
        if i == end { isBlank = true; return }
        func at(_ k: Int) -> unichar { k < end ? text.character(at: k) : 0 }
        func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 }
        let c = at(i)
        if c == 0x2D || c == 0x2A || c == 0x2B { // - * +
            guard isSpace(at(i + 1)), !ListLine.isThematicBreak(text, from: i, to: end) else { return }
            if at(i + 2) == 0x5B, [0x20, 0x78, 0x58].contains(at(i + 3)), at(i + 4) == 0x5D, // [ ] [x] [X]
               i + 5 == end || isSpace(at(i + 5)) {
                kind = .checklist
                isDone = at(i + 3) != 0x20
                markerLength = min(6, end - i)
            } else {
                kind = .bulleted
                markerLength = 2
            }
            return
        }
        var j = i
        var value = 0
        while j < end, j - i < 9, (0x30...0x39).contains(at(j)) {
            value = value * 10 + Int(at(j) - 0x30)
            j += 1
        }
        guard j > i, at(j) == 0x2E || at(j) == 0x29, isSpace(at(j + 1)) else { return } // . )
        kind = .numbered
        number = value
        delimiter = at(j) == 0x2E ? "." : ")"
        markerLength = j + 2 - i
    }

    /// `* * *` and `- - -` are rules, not items.
    private static func isThematicBreak(_ text: NSString, from: Int, to: Int) -> Bool {
        let mark = text.character(at: from)
        guard mark != 0x2B else { return false }
        var count = 0
        for k in from..<to {
            let c = text.character(at: k)
            if c == mark { count += 1 } else if c != 0x20, c != 0x09 { return false }
        }
        return count >= 3
    }
}

/// The result of a list command: one edit for the text, and where the lines went.
public struct ListChange: Sendable {
    /// The single replacement to apply; nil when nothing changes.
    public let edit: TextEdit?
    /// The changed markers, one per line at most, in order. All ranges refer to the old text.
    public let markers: [TextEdit]

    /// A location of the old text in the new one.
    public func map(_ location: Int) -> Int { location + shift(before: location) + inside(location) }

    /// The new start of a line that started at `location`: a marker inserted right there does not move it.
    public func lineStart(_ location: Int) -> Int { location + shift(before: location) }

    /// Total length change of the markers that end at or before `location` and start before it.
    private func shift(before location: Int) -> Int {
        var total = 0
        for e in markers {
            guard e.range.location < location, NSMaxRange(e.range) <= location else { break }
            total += e.delta
        }
        return total
    }

    /// Extra move of a location at a new marker or inside a replaced one: it goes after the new marker.
    private func inside(_ location: Int) -> Int {
        for e in markers {
            if e.range.location > location { break }
            if e.range.length == 0, e.range.location == location { return e.delta }
            if e.range.location < location, location < NSMaxRange(e.range) {
                return e.range.location + (e.replacement as NSString).length - location
            }
        }
        return 0
    }
}

/// List commands on whole lines: parse, change a copy of the markers, renumber, and return one replacement.
/// Pure and without AppKit; safe to run off the main thread on a snapshot of the text.
public struct ListEditing {
    public let text: NSString
    public let lines: LineIndex

    public init(text: NSString, lines: LineIndex) {
        self.text = text
        self.lines = lines
    }

    public func line(_ number: Int) -> ListLine { ListLine(text: text, range: lines.contentRange(ofLine: number)) }

    /// Lines the command may change: the targets and, when numbers are involved, the rest of their lists. A list ends
    /// at an empty line and at a line without a marker and without an indent.
    public func extent(of command: ListCommand, targets: [Int]) -> ClosedRange<Int> {
        let first = targets.min() ?? 0, last = targets.max() ?? 0
        guard case .toggle(let kind) = command else { return first...last }
        var numbered = kind == .numbered || targets.contains { line($0).kind == .numbered }
        func belongs(_ n: Int) -> Bool {
            let l = line(n)
            if l.isBlank || (l.kind == nil && l.indentColumns == 0) { return false }
            if l.kind == .numbered { numbered = true }
            return true
        }
        var lo = first, hi = last
        while lo > 0, belongs(lo - 1) { lo -= 1 }
        while hi + 1 < lines.lineCount, belongs(hi + 1) { hi += 1 }
        return numbered ? lo...hi : first...last
    }

    /// Applies `command` to the lines `targets` (ascending, without repeats). Throws only when the task is cancelled.
    public func apply(_ command: ListCommand, targets: [Int]) throws -> ListChange {
        let markers: [TextEdit]
        switch command {
        case .toggle(let kind): markers = try toggle(kind, targets: targets)
        case .toggleDone: markers = try toggleDone(targets)
        }
        return ListChange(edit: try combine(markers), markers: markers)
    }

    private func toggleDone(_ targets: [Int]) throws -> [TextEdit] {
        var items: [(mark: Int, done: Bool)] = []
        for (i, n) in targets.enumerated() {
            if i % 4096 == 0 { try Task.checkCancellation() }
            let l = line(n)
            if l.kind == .checklist { items.append((lines.start(ofLine: n) + l.indentLength + 3, l.isDone)) }
        }
        let check = items.contains { !$0.done }
        return items.filter { $0.done != check }.map { TextEdit(NSRange(location: $0.mark, length: 1), check ? "x" : " ") }
    }

    /// One list: the items of one nesting level.
    private struct Level {
        var indent: Int
        var content: Int
        /// The command changed a line of this list: its numbers are recounted.
        var touched = false
        /// Numbered items: line and the number it had, if it was numbered.
        var numbered: [(line: Int, old: Int?)] = []
    }

    private func toggle(_ kind: ListKind, targets: [Int]) throws -> [TextEdit] {
        guard let firstTarget = targets.first else { return [] }
        let filled = targets.filter { !line($0).isBlank }
        // Without a line with text the marker goes into the current one (FR-19).
        let changed = Set(filled.isEmpty ? [firstTarget] : filled)
        let remove = !filled.isEmpty && filled.allSatisfy { line($0).kind == kind }

        let span = extent(of: .toggle(kind), targets: targets)
        var parsed: [ListLine] = []
        parsed.reserveCapacity(span.count)
        /// New markers of the lines; a line without an entry keeps its own.
        var marker: [Int: String] = [:]
        var levels: [Level] = []
        var open: [Int] = [] // indices into `levels`, outermost first

        for n in span {
            if n % 4096 == 0 { try Task.checkCancellation() }
            let old = line(n)
            parsed.append(old)
            let target = changed.contains(n)
            var new = old.kind
            if target {
                new = remove ? nil : kind
                if remove {
                    marker[n] = ""
                } else if old.kind != kind {
                    switch kind {
                    case .checklist: marker[n] = "- [ ] "
                    case .bulleted: marker[n] = "- "
                    case .numbered: marker[n] = "1. "
                    }
                }
            }
            if old.isBlank && !target { open = []; continue }
            let column = old.indentColumns
            guard let newKind = new else {
                // A line without a marker ends the lists at its indent and deeper.
                while let top = open.last, levels[top].indent >= column {
                    if target { levels[top].touched = true }
                    open.removeLast()
                }
                if target, let top = open.last { levels[top].touched = true }
                continue
            }
            // Nesting follows the text as it was: the narrower of the old and the new marker.
            var width = newKind == .numbered ? 3 : 2
            if old.kind != nil { width = old.kind == newKind ? old.contentWidth : min(width, old.contentWidth) }
            while open.count > 1, column < levels[open[open.count - 1]].indent, column < levels[open[open.count - 2]].content {
                open.removeLast()
            }
            if let top = open.last, column < levels[top].content {
                levels[top].indent = column
                levels[top].content = column + width
            } else {
                open.append(levels.count)
                levels.append(Level(indent: column, content: column + width))
            }
            let level = open[open.count - 1]
            if target { levels[level].touched = true }
            if newKind == .numbered { levels[level].numbered.append((n, old.number)) }
        }

        for level in levels where level.touched && !level.numbered.isEmpty {
            let before = level.numbered.compactMap(\.old)
            // "1. 1. 1." stays as it is (FR-31).
            let same = before.count >= 2 && before.allSatisfy { $0 == before[0] }
            var next = same ? before[0] : level.numbered[0].old ?? 1
            for item in level.numbered {
                let old = parsed[item.line - span.lowerBound]
                marker[item.line] = "\(next)\(old.kind == .numbered ? old.delimiter : ".") "
                if !same { next += 1 }
            }
        }

        var edits: [TextEdit] = []
        for n in marker.keys.sorted() {
            let old = parsed[n - span.lowerBound], new = marker[n]!
            let range = NSRange(location: lines.start(ofLine: n) + old.indentLength, length: old.markerLength)
            if new != text.substring(with: range) { edits.append(TextEdit(range, new)) }
        }
        return edits
    }

    /// One replacement from the first changed marker to the last one.
    private func combine(_ markers: [TextEdit]) throws -> TextEdit? {
        guard let first = markers.first, let last = markers.last else { return nil }
        let range = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        var out: [unichar] = []
        out.reserveCapacity(range.length + markers.count * 4)
        func copy(_ from: Int, _ to: Int) {
            guard to > from else { return }
            let count = out.count
            out.append(contentsOf: repeatElement(0, count: to - from))
            out.withUnsafeMutableBufferPointer {
                text.getCharacters($0.baseAddress! + count, range: NSRange(location: from, length: to - from))
            }
        }
        var position = range.location
        for (i, e) in markers.enumerated() {
            if i % 4096 == 0 { try Task.checkCancellation() }
            copy(position, e.range.location)
            out.append(contentsOf: e.replacement.utf16)
            position = NSMaxRange(e.range)
        }
        return TextEdit(range, String(utf16CodeUnits: out, count: out.count))
    }
}
