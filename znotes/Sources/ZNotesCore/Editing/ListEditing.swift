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

    /// The blanks between the marker and the text.
    var gap = Gap()

    /// Characters of the number: the marker without the delimiter and the space.
    var digits: Int { kind == .numbered ? markerLength - 2 : 0 }

    /// The column where Markdown sees the text of the item: a nested item starts at least there. `column` is where the
    /// marker starts, `digits` the length of the number. The text of a checklist item starts right after "- ".
    func textColumn(at column: Int, digits: Int) -> Int { gap.textColumn(after: column + (kind == .numbered ? digits + 1 : 1)) }

    /// Where the text starts in the line as it is.
    var textColumn: Int { textColumn(at: indentColumns, digits: digits) }

    /// Up to five blanks after a marker, packed: a tab is as wide as its place makes it, so the width depends on the
    /// column. More blanks than that never matter.
    struct Gap: Equatable, Sendable {
        private(set) var count = 0
        private var tabs: UInt8 = 0
        /// Something follows the blanks.
        private(set) var hasText = false

        init() {}

        /// The blanks from `start`; `spaces` of a new marker come before them.
        init(_ text: NSString, from start: Int, to end: Int, spaces: Int = 0) {
            count = spaces
            var i = start
            while i < end, count < 5 {
                let c = text.character(at: i)
                guard c == 0x20 || c == 0x09 else { break }
                if c == 0x09 { tabs |= 1 << UInt8(count) }
                count += 1
                i += 1
            }
            hasText = i < end
        }

        /// The text starts after one to four columns of blanks. More of them, or no text, count as one.
        func textColumn(after from: Int) -> Int {
            guard hasText else { return from + 1 }
            var column = from
            for k in 0..<count { column += tabs & (1 << UInt8(k)) == 0 ? 1 : 4 - column % 4 }
            return column - from <= 4 ? column : from + 1
        }
    }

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
            gap = Gap(text, from: i + 1, to: end)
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
        gap = Gap(text, from: j + 1, to: end)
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
    /// The changed markers and the blanks put before them, in order. All ranges refer to the old text.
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

/// A line of the lists around a change, as it is after the change.
struct ListRow {
    /// The item a line stood under before the change, when the line reached its text.
    struct Parent {
        /// The list of that item, the column of its marker and its row.
        var list: Int
        var column: Int
        var row: Int
        /// The line stays under the item of `row` wherever either of them starts, and under no other one instead.
        var isExact = false
    }

    var line: ListLine
    /// The list the item was in before the change.
    var list: Int?
    var parent: Parent?
    /// Index of the line before the change; nil for a new line.
    var source: Int?
    /// Where the indent ends: in the old text or, when `isInserted`, in the replacement.
    var place = 0
    var isInserted = false
    /// The change is about this very item: it is new or goes to another place or level.
    var isMoved = false
    /// The line got another indent: the lines it stood above are read as they stand.
    var isShifted = false
    /// No padding: the item was under no other one before a move, and it stays where it is when one takes it in.
    var staysPut = false
}

/// Follows the nesting of list items line by line, from the top of a list down. Every nesting level under one parent
/// is a list of its own and gets its own id: 0, 1, 2…
struct ListNesting {
    private struct Open {
        var id: Int
        /// The last item of the list: the column of its marker and of its text, and its row.
        var indent: Int
        var content: Int
        var row: Int
        /// The list this item was in before the change; nil when it got another indent.
        var oldList: Int?
    }

    /// The open lists, outermost first.
    private var open: [Open] = []
    /// The list around each list, by id.
    private(set) var parents: [Int?] = []

    var innermost: Int? { open.last?.id }

    /// How deep the last item of an open list is, by the row of that item.
    func depth(ofRow row: Int) -> Int? { open.firstIndex { $0.row == row } }

    /// The row of the open item at this depth, or of the deepest one when there are fewer.
    func row(atDepth depth: Int) -> Int? { open.isEmpty ? nil : open[min(depth, open.count - 1)].row }

    /// An empty line ends all lists.
    mutating func blank() { open.removeAll(keepingCapacity: true) }

    /// A line without a marker ends the lists at its indent and deeper. Returns their ids.
    mutating func plain(column: Int, parent: ListRow.Parent? = nil) -> [Int] {
        var ended: [Int] = []
        while let top = open.last,
              top.indent >= column && !(parent?.isExact == true && parent?.row == top.row) || isOutside(parent, column: column) {
            ended.append(top.id)
            open.removeLast()
        }
        return ended
    }

    /// Does the line stay under the last item of the open list `k`, although it may not reach the text of it any more?
    /// So it does when it stood under an item of that list or under one in the same column.
    private func keeps(_ k: Int, _ parent: ListRow.Parent?, column: Int) -> Bool {
        guard let parent else { return false }
        if parent.isExact { return open[k].row == parent.row }
        guard column > open[k].indent else { return false }
        return open[k].oldList == parent.list || open[k].indent == parent.column
    }

    /// Where the text of the last item of the open list `k` starts for a line at `column`.
    private func content(_ k: Int, _ parent: ListRow.Parent?, column: Int) -> Int {
        keeps(k, parent, column: column) ? min(open[k].content, column) : open[k].content
    }

    /// The line does not reach the text around the innermost list. The indent of that list does not tell it: its items may
    /// be held under a text that they do not reach themselves and that moves them later. A line that one of these items
    /// holds moves with it.
    private func isOutside(_ parent: ListRow.Parent?, column: Int) -> Bool {
        open.count > 1 && column < content(open.count - 2, parent, column: column) && !keeps(open.count - 1, parent, column: column)
    }

    /// The list of an item whose marker starts at `column` and whose text starts at `content`.
    mutating func item(column: Int, content end: Int, row: Int = 0, oldList: Int? = nil, parent: ListRow.Parent? = nil) -> Int {
        while isOutside(parent, column: column) { open.removeLast() }
        if let top = open.last, column < content(open.count - 1, parent, column: column) {
            open[open.count - 1] = Open(id: top.id, indent: column, content: end, row: row, oldList: oldList)
            return top.id
        }
        let id = parents.count
        parents.append(innermost)
        open.append(Open(id: id, indent: column, content: end, row: row, oldList: oldList))
        return id
    }

    /// The text of the item just added starts at another column: its number has another length now.
    mutating func moveText(to column: Int) { open[open.count - 1].content = column }

    /// Takes a line as it is and returns the list it is an item of.
    mutating func add(_ line: ListLine, row: Int = 0) -> Int? {
        if line.isBlank { blank(); return nil }
        guard line.kind != nil else { _ = plain(column: line.indentColumns); return nil }
        return item(column: line.indentColumns, content: line.textColumn, row: row)
    }

    /// Takes a line of a change, which may stay under the item it stood under. Returns its list and, for a line without
    /// a marker, the lists it ends. `digits` is the length of its number.
    mutating func add(_ row: ListRow, at i: Int, digits: Int) -> (list: Int?, ended: [Int]) {
        let line = row.line, column = line.indentColumns
        if line.isBlank { blank(); return (nil, []) }
        guard line.kind != nil else { return (nil, plain(column: column, parent: row.parent)) }
        return (item(column: column, content: line.textColumn(at: column, digits: digits), row: i,
                     oldList: row.isShifted ? nil : row.list, parent: row.parent), [])
    }

    /// The item the line just added stands under. A line without a marker has to reach the text of it.
    func parent(of line: ListLine) -> ListRow.Parent? {
        if line.kind != nil {
            return open.count > 1 ? Self.parent(open[open.count - 2]) : nil
        }
        return open.last.flatMap { line.indentColumns >= $0.content ? Self.parent($0) : nil }
    }

    private static func parent(_ item: Open) -> ListRow.Parent { .init(list: item.id, column: item.indent, row: item.row) }

    /// The same as rows: the item a row stands under, and whether it has to reach the text of that item.
    func rowAbove(_ row: ListRow) -> (row: Int, isHeld: Bool)? {
        if row.line.kind != nil { return open.count > 1 ? (open[open.count - 2].row, true) : nil }
        guard let top = open.last else { return nil }
        return (top.row, keeps(open.count - 1, row.parent, column: row.line.indentColumns))
    }
}

/// The lists that the rows make after a change. A line that stood under an item stays under it, or under the one that
/// is above it now; when the marker of that item is too wide for it, `padding` moves the line to the right.
struct ListLayout {
    /// The list of every row; nil for a row without a marker.
    private(set) var lists: [Int?] = []
    /// The list around each list.
    private(set) var parents: [Int?] = []
    /// The row of the item each row stands under, or -1.
    private(set) var above: [Int] = []
    /// The lists that a watched row without a marker ends or is in.
    private(set) var cut = Set<Int>()
    /// By row: the leftmost column among the lines that have to reach the text of the item.
    private var leftmost: [Int] = []

    /// `digits` are the lengths of the numbers. Throws only when the task is cancelled.
    init(_ rows: [ListRow], digits: [Int], watch: (Int) -> Bool = { _ in false }) throws {
        lists.reserveCapacity(rows.count)
        above.reserveCapacity(rows.count)
        leftmost = [Int](repeating: .max, count: rows.count)
        var nesting = ListNesting()
        for i in rows.indices {
            if i % 4096 == 0 { try Task.checkCancellation() }
            let column = rows[i].line.indentColumns
            let (list, ended) = nesting.add(rows[i], at: i, digits: digits[i])
            lists.append(list)
            if rows[i].line.isBlank {
                above.append(-1)
                continue
            }
            if rows[i].line.kind == nil, watch(i) {
                cut.formUnion(ended)
                if let list = nesting.innermost { cut.insert(list) }
            }
            let item = nesting.rowAbove(rows[i])
            above.append(item?.row ?? -1)
            if let item, item.isHeld { leftmost[item.row] = min(leftmost[item.row], column) }
        }
        parents = nesting.parents
    }

    /// How many columns every row goes to the right, so that no line drops out of the item it stands under: all lines of
    /// an item move together, by what is missing (and by what the items around it move).
    func padding(_ rows: [ListRow], digits: [Int]) -> [Int] {
        var padding = [Int](repeating: 0, count: rows.count)
        /// What is missing under the item of each row.
        var missing = padding
        for i in rows.indices {
            if above[i] >= 0, !rows[i].staysPut { padding[i] = padding[above[i]] + missing[above[i]] }
            guard leftmost[i] != .max else { continue }
            let text = rows[i].line.textColumn(at: rows[i].line.indentColumns + padding[i], digits: digits[i])
            missing[i] = max(0, text - leftmost[i] - padding[i])
        }
        return padding
    }

    /// Numbers may change the nesting (a shorter marker lets a line in) and the nesting the numbers, so both are
    /// repeated until the lengths of the numbers stay. `count` returns the numbers that change, by row.
    static func solve(_ rows: [ListRow], digits start: [Int], watch: (Int) -> Bool = { _ in false },
                      count: (ListLayout) -> [Int: Int]) throws -> (numbers: [Int: Int], padding: [Int]) {
        var digits = start
        var layout = try ListLayout(rows, digits: digits, watch: watch)
        var numbers = count(layout)
        // Two or three rounds in practice; the limit is for a text where they would go on for ever.
        var isSettled = false
        for _ in 0..<10 {
            var new = start
            for (i, number) in numbers { new[i] = decimalLength(number) }
            if new == digits {
                isSettled = true
                break
            }
            digits = new
            layout = try ListLayout(rows, digits: digits, watch: watch)
            numbers = count(layout)
        }
        var padding: [Int] = []
        // The result is read again as it will stand: the columns added to the lines, or numbers that did not settle, may
        // put into one list items that were counted apart.
        for _ in 0..<10 {
            digits = start
            for (i, number) in numbers { digits[i] = decimalLength(number) }
            padding = layout.padding(rows, digits: digits)
            var shifted = rows
            for i in shifted.indices {
                shifted[i].line.indentColumns += padding[i]
                shifted[i].parent = nil
            }
            if !(try close(&numbers, shifted, digits: digits, isSettled: isSettled, stoodUnder: { rows[$0].parent?.row })) { break }
        }
        return (numbers, padding)
    }

    /// Numbers one after another the items of every list that the change made or renumbered. A list of equal numbers
    /// stays so. True when a number changed.
    private static func close(_ numbers: inout [Int: Int], _ rows: [ListRow], digits: [Int], isSettled: Bool,
                              stoodUnder: (Int) -> Int?) throws -> Bool {
        let layout = try ListLayout(rows, digits: digits)
        var lists = [[Int]](repeating: [], count: layout.parents.count)
        for (i, list) in layout.lists.enumerated() {
            if let list, rows[i].line.kind == .numbered { lists[list].append(i) }
        }
        var had: [Int: Int] = [:]
        for row in rows where row.line.kind == .numbered {
            if let list = row.list { had[list, default: 0] += 1 }
        }
        var isChanged = false
        for list in lists where !list.isEmpty {
            // A list that was under a shifted item and still is keeps its numbers, though it was counted with another one.
            // So does any untouched list when the numbers did not settle: they were counted for another nesting.
            let above = layout.above[list[0]], old = rows[list[0]].list
            let wasUnder = above >= 0 && rows[above].isShifted && stoodUnder(list[0]) == above
            if wasUnder || !isSettled, let old, had[old] == list.count,
               list.allSatisfy({ rows[$0].list == old && !rows[$0].isMoved }), list.contains(where: { numbers[$0] != nil }) {
                for i in list { numbers[i] = nil }
                isChanged = true
                continue
            }
            guard list.count > 1 else { continue }
            // A list that was one before and has no new number is as the user left it.
            let first = rows[list[0]]
            let isOneList = list.allSatisfy { rows[$0].list == first.list }
            guard !isOneList || list.contains(where: { numbers[$0] != nil }) else { continue }
            let current = list.map { numbers[$0] ?? rows[$0].line.number ?? 1 }
            // "1. 1. 1." of the user; two items that only got the same number here are counted.
            if current.allSatisfy({ $0 == current[0] }) {
                var seen = Set<Int?>()
                if list.contains(where: { rows[$0].line.number == current[0] && !seen.insert(rows[$0].list).inserted }) { continue }
            }
            for (k, i) in list.enumerated() where current[k] != current[0] + k {
                numbers[i] = current[0] + k == rows[i].line.number ? nil : current[0] + k
                isChanged = true
            }
        }
        return isChanged
    }

    private static func decimalLength(_ number: Int) -> Int {
        var n = number, length = 1
        while n >= 10 { n /= 10; length += 1 }
        return length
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
        // With more than one blank after it a marker of the same width may move the text, and the lines under it.
        var numbered = kind == .numbered || targets.contains {
            let l = line($0)
            return l.kind == .numbered || (l.kind != nil && hasBlank(afterMarkerOf: l, line: $0))
        }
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

    private func hasBlank(afterMarkerOf l: ListLine, line n: Int) -> Bool {
        let i = lines.start(ofLine: n) + l.indentLength + l.markerLength
        return i < lines.contentEnd(ofLine: n) && [0x20, 0x09].contains(text.character(at: i))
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
        /// Numbered items: row, the number it had, if it was numbered, and the list it was in.
        var numbered: [(row: Int, old: Int?, list: Int?)] = []
    }

    private func toggle(_ kind: ListKind, targets: [Int]) throws -> [TextEdit] {
        guard let firstTarget = targets.first else { return [] }
        let filled = targets.filter { !line($0).isBlank }
        // Without a line with text the marker goes into the current one (FR-19).
        let changed = Set(filled.isEmpty ? [firstTarget] : filled)
        let remove = !filled.isEmpty && filled.allSatisfy { line($0).kind == kind }

        let span = extent(of: .toggle(kind), targets: targets)
        /// The lines before the command, and after it with the new kinds.
        var parsed: [ListLine] = []
        var rows: [ListRow] = []
        parsed.reserveCapacity(span.count)
        rows.reserveCapacity(span.count)
        /// New markers by row; a row without an entry keeps its own.
        var marker: [Int: String] = [:]
        var before = ListNesting()
        var isTarget = [Bool](repeating: false, count: span.count)

        for n in span {
            if n % 4096 == 0 { try Task.checkCancellation() }
            let old = line(n), i = rows.count
            parsed.append(old)
            let list = before.add(old, row: i)
            var row = ListRow(line: old, list: list, parent: before.parent(of: old))
            if changed.contains(n) {
                isTarget[i] = true
                row.line.isBlank = false
                if remove {
                    marker[i] = ""
                    row.line.kind = nil
                } else if old.kind != kind {
                    switch kind {
                    case .checklist: marker[i] = "- [ ] "
                    case .bulleted: marker[i] = "- "
                    case .numbered: marker[i] = "1. "
                    }
                    row.line.kind = kind
                    row.line.markerLength = marker[i]!.utf16.count
                    row.line.gap = kind == .checklist ? ListLine.Gap("[", from: 0, to: 1, spaces: 1)
                        : ListLine.Gap(text, from: lines.start(ofLine: n) + old.indentLength + old.markerLength,
                                       to: lines.contentEnd(ofLine: n), spaces: 1)
                }
            }
            rows.append(row)
        }

        // A line that lost its marker ends the lists at its indent and deeper: they are recounted, too.
        let solved = try ListLayout.solve(rows, digits: rows.map(\.line.digits), watch: { isTarget[$0] }, count: { layout in
            var levels = [Level](repeating: Level(), count: layout.parents.count)
            for list in layout.cut { levels[list].touched = true }
            for (i, list) in layout.lists.enumerated() {
                guard let list else { continue }
                if isTarget[i] { levels[list].touched = true }
                if rows[i].line.kind == .numbered { levels[list].numbered.append((i, parsed[i].number, rows[i].list)) }
            }
            var numbers: [Int: Int] = [:]
            for level in levels where level.touched && !level.numbered.isEmpty {
                let had = level.numbered.filter { $0.old != nil }
                // "1. 1. 1." stays as it is (FR-31), but only when it was one list: several lists that start with 1 and
                // are joined now are counted.
                let same = had.count >= 2 && had.allSatisfy { $0.old == had[0].old && $0.list == had[0].list }
                var next = same ? had[0].old! : level.numbered[0].old ?? 1
                for item in level.numbered {
                    numbers[item.row] = next
                    if !same { next += 1 }
                }
            }
            return numbers
        })
        for (i, number) in solved.numbers { marker[i] = "\(number)\(parsed[i].kind == .numbered ? parsed[i].delimiter : ".") " }

        var edits: [TextEdit] = []
        for (i, old) in parsed.enumerated() {
            let padding = solved.padding[i], new = marker[i]
            guard padding > 0 || new != nil else { continue }
            var range = NSRange(location: lines.start(ofLine: span.lowerBound + i) + old.indentLength, length: 0)
            let blanks = String(repeating: " ", count: padding)
            guard let new else { edits.append(TextEdit(range, blanks)); continue }
            if old.markerLength == 0 {
                if padding > 0 || !new.isEmpty { edits.append(TextEdit(range, blanks + new)) }
                continue
            }
            // Apart from the marker: a caret before the marker stays before it.
            if padding > 0 { edits.append(TextEdit(range, blanks)) }
            range.length = old.markerLength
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
