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

    /// `shifts[k]` is the total length change of the first k markers.
    private let shifts: [Int]

    init(edit: TextEdit?, markers: [TextEdit]) {
        self.edit = edit
        self.markers = markers
        var shifts = [0]
        shifts.reserveCapacity(markers.count + 1)
        for e in markers { shifts.append(shifts[shifts.count - 1] + e.delta) }
        self.shifts = shifts
    }

    /// A location of the old text in the new one. O(log n) in the number of markers.
    public func map(_ location: Int) -> Int {
        let k = passed(location)
        return location + shifts[k] + inside(location, markerAt: k)
    }

    /// The new start of a line that started at `location`: a marker inserted right there does not move it.
    public func lineStart(_ location: Int) -> Int { location + shifts[passed(location)] }

    /// How many markers end at or before `location` and start before it. The markers are in order, so these come first.
    private func passed(_ location: Int) -> Int {
        var lo = 0, hi = markers.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let range = markers[mid].range
            if range.location < location, NSMaxRange(range) <= location { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Extra move of a location at a new marker or inside a replaced one: it goes after the new marker. Only the first
    /// marker that `location` has not passed can be there.
    private func inside(_ location: Int, markerAt k: Int) -> Int {
        guard k < markers.count else { return 0 }
        let e = markers[k]
        if e.range.length == 0, e.range.location == location { return e.delta }
        if e.range.location < location, location < NSMaxRange(e.range) {
            return e.range.location + (e.replacement as NSString).length - location
        }
        return 0
    }
}

/// Follows the nesting of list items line by line, from the top of a list down. Every nesting level under one parent
/// is a list of its own and gets its own id: 0, 1, 2…
struct ListNesting {
    private struct Open {
        var id: Int
        var indent: Int
        var content: Int
    }

    /// The open lists, outermost first.
    private var open: [Open] = []
    /// The list around each list, by id.
    private(set) var parents: [Int?] = []

    var innermost: Int? { open.last?.id }

    /// An empty line ends all lists.
    mutating func blank() { open.removeAll(keepingCapacity: true) }

    /// A line without a marker ends the lists at its indent and deeper. Returns their ids.
    mutating func plain(column: Int) -> [Int] {
        var ended: [Int] = []
        while let top = open.last, top.indent >= column {
            ended.append(top.id)
            open.removeLast()
        }
        return ended
    }

    /// The list of an item whose marker starts at `column` and whose text starts `width` columns later.
    mutating func item(column: Int, width: Int) -> Int {
        while open.count > 1, column < open[open.count - 1].indent, column < open[open.count - 2].content {
            open.removeLast()
        }
        if let top = open.last, column < top.content {
            open[open.count - 1].indent = column
            open[open.count - 1].content = column + width
            return top.id
        }
        let id = parents.count
        parents.append(innermost)
        open.append(Open(id: id, indent: column, content: column + width))
        return id
    }

    /// Takes a line as it is and returns the list it is an item of.
    mutating func add(_ line: ListLine) -> Int? {
        if line.isBlank { blank(); return nil }
        guard line.kind != nil else { _ = plain(column: line.indentColumns); return nil }
        return item(column: line.indentColumns, width: line.contentWidth)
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
        /// The command changed a line of this list: its numbers are recounted.
        var touched = false
        /// Numbered items: line, the number it had, if it was numbered, and the list it was in.
        var numbered: [(line: Int, old: Int?, list: Int?)] = []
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
        /// Lists after the command (ids are indices into `levels`) and before it.
        var nesting = ListNesting(), before = ListNesting()

        for n in span {
            if n % 4096 == 0 { try Task.checkCancellation() }
            let old = line(n)
            parsed.append(old)
            let oldList = before.add(old)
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
            if old.isBlank && !target { nesting.blank(); continue }
            let column = old.indentColumns
            guard let newKind = new else {
                // A line without a marker ends the lists at its indent and deeper.
                let ended = nesting.plain(column: column)
                if target {
                    for level in ended { levels[level].touched = true }
                    if let level = nesting.innermost { levels[level].touched = true }
                }
                continue
            }
            // Nesting follows the text as it was: the narrower of the old and the new marker.
            var width = newKind == .numbered ? 3 : 2
            if old.kind != nil { width = old.kind == newKind ? old.contentWidth : min(width, old.contentWidth) }
            let level = nesting.item(column: column, width: width)
            if level == levels.count { levels.append(Level()) }
            if target { levels[level].touched = true }
            if newKind == .numbered { levels[level].numbered.append((n, old.number, oldList)) }
        }

        for level in levels where level.touched && !level.numbered.isEmpty {
            let had = level.numbered.filter { $0.old != nil }
            // "1. 1. 1." stays as it is (FR-31), but only when it was one list: several lists that start with 1 and
            // are joined now are counted.
            let same = had.count >= 2 && had.allSatisfy { $0.old == had[0].old && $0.list == had[0].list }
            var next = same ? had[0].old! : level.numbered[0].old ?? 1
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
    func combine(_ markers: [TextEdit]) throws -> TextEdit? {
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
