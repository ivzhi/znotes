import Foundation

/// Where the cells of a table are in the text, and what an edit of one cell does to the source.
///
/// Positions are relative to the start of the table: an edit above it changes nothing here.
public struct TableGrid: Equatable, Sendable {
    public enum Alignment: UInt32, Sendable { case none, left, center, right }

    /// The row is too short and has no such cell: what the first typed text needs around it.
    public struct Missing: Equatable, Sendable {
        /// `before` is `start`, so many empty cells, and `end`. The empty cells are only counted.
        private let start: String, empty: Int, end: String
        public let after: String

        public var before: String { start + String(repeating: "  |", count: empty) + end }

        public init(before: String, after: String) {
            var rest = Substring(before), count = 0
            if rest.last == " " {
                rest.removeLast()
                while rest.hasSuffix("  |") { rest.removeLast(3); count += 1 }
                (start, empty, end) = (String(rest), count, " ")
            } else {
                (start, empty, end) = (before, 0, "")
            }
            self.after = after
        }

        init(start: String, empty: Int, after: String) {
            (self.start, self.empty, end, self.after) = (start, empty, " ", after)
        }
    }

    public struct Cell: Equatable, Sendable {
        /// Everything between the separators, with the spaces around the text.
        public var place: NSRange
        /// The text without spaces around it, or where to type it.
        public var range: NSRange
        public var missing: Missing?

        public init(place: NSRange, range: NSRange, missing: Missing? = nil) {
            self.place = place
            self.range = range
            self.missing = missing
        }

        /// A cell with this `text` between the separators at `start`. An empty one is typed into after its first space.
        init(place text: NSString, at start: Int) {
            place = NSRange(location: start, length: text.length)
            var a = 0, b = text.length
            while b > 0, isSpace(text.character(at: b - 1)) { b -= 1 }
            while a < b, isSpace(text.character(at: a)) { a += 1 }
            range = b == 0 ? NSRange(location: start + min(text.length, 1), length: 0) : NSRange(location: start + a, length: b - a)
        }

        func moved(by delta: Int) -> Cell {
            var c = self
            c.place.location += delta
            c.range.location += delta
            return c
        }
    }

    public var alignments: [Alignment]
    /// Row by row, the header first. Every row has a cell for every column.
    public var cells: [Cell]

    /// nil: not a grid.
    public init?(alignments: [Alignment], cells: [Cell]) {
        guard !alignments.isEmpty, !cells.isEmpty, cells.count % alignments.count == 0 else { return nil }
        self.alignments = alignments
        self.cells = cells
    }

    public var columns: Int { alignments.count }
    public var rows: Int { cells.count / columns }

    // MARK: Which cell

    /// The cell of a selection: the one all of it is in, and for a cursor between the cells the one before it. Missing cells
    /// of a row are all in one place, so `known`, the cell the cursor went to, counts while the cursor is there.
    /// The spaces at the end of a line are in the place of no cell. With the `text` of the document and the table at `base` a
    /// selection that ends among them is in the cell they follow, and the next word goes after them.
    public func cell(at selection: NSRange, known: Int? = nil, in text: NSString? = nil, at base: Int = 0) -> Int? {
        func has(_ c: Cell) -> Bool { c.place.location <= selection.location && NSMaxRange(selection) <= NSMaxRange(c.place) }
        func endsInSpaces(after i: Int) -> Bool { text.map { self.endsInSpaces(selection, after: i, in: $0, at: base) } ?? false }
        if let known, cells.indices.contains(known), has(cells[known]) || endsInSpaces(after: known) { return known }
        if let i = cells.firstIndex(where: { $0.missing == nil && has($0) }) { return i }
        if let i = cells.lastIndex(where: { $0.missing == nil && $0.place.location <= selection.location }), endsInSpaces(after: i) { return i }
        if let i = cells.firstIndex(where: has) { return i }
        guard selection.length == 0 else { return nil }
        return cells.lastIndex { $0.place.location <= selection.location } ?? 0
    }

    /// From the cell `i` on, with nothing but spaces between its place and the end of the selection. In a missing cell there is
    /// nothing to select.
    private func endsInSpaces(_ selection: NSRange, after i: Int, in text: NSString, at base: Int) -> Bool {
        guard cells[i].place.location <= selection.location, cells[i].missing == nil || selection.length == 0 else { return false }
        let end = base + NSMaxRange(cells[i].place), last = base + NSMaxRange(selection)
        return end < last && last <= text.length && (end..<last).allSatisfy { isSpace(text.character(at: $0)) }
    }

    /// What is shown and edited of a cell: its text, and the spaces after it up to the end of `selection`. They have just been
    /// typed, and the next word goes after them.
    public func shown(_ i: Int, selection: NSRange?, in text: NSString, at base: Int) -> NSRange {
        let r = NSRange(location: base + cells[i].range.location, length: cells[i].range.length)
        guard cells[i].missing == nil, let end = selection.map(NSMaxRange), end > NSMaxRange(r), end <= text.length else { return r }
        for k in NSMaxRange(r)..<end where !isSpace(text.character(at: k)) { return r }
        return NSRange(location: r.location, length: end - r.location)
    }

    // MARK: Editing

    public struct Change: Equatable, Sendable {
        /// Of the document, in the order of the text; they do not touch each other.
        public var edits: [TextEdit]
        /// The cursor after the edits.
        public var caret: Int
        /// The table after the edits; its start stays.
        public var grid: TableGrid
        public var cell: Int
    }

    /// Puts `new` in place of `range` of the document in the cell `i` of the table at `base`. The whole cell follows the rules
    /// of `CellText` after that, and the row gets the `|` at its edges without which it would not be a row any more.
    /// nil: nothing to change.
    public func change(_ i: Int, shown: NSRange, replacing range: NSRange, with new: String, in text: NSString, at base: Int) -> Change? {
        guard cells[i].missing == nil else { return addMissing(i, new, at: base) }
        let old = text.substring(with: shown) as NSString
        var r = NSIntersectionRange(range, shown)
        if r.length == 0 { r.location = min(max(range.location, shown.location), NSMaxRange(shown)) }
        r = CellText.wholePairs(NSRange(location: r.location - shown.location, length: r.length), in: old)
        guard r.length > 0 || !new.isEmpty else { return nil }

        let place = NSRange(location: base + cells[i].place.location, length: cells[i].place.length)
        let placeEnd = max(NSMaxRange(place), NSMaxRange(shown))
        let spaceFollows = NSMaxRange(shown) < placeEnd && isSpace(text.character(at: NSMaxRange(shown)))
        let raw = old.replacingCharacters(in: r, with: new)
        let result = CellText.normalized(raw, caret: r.location + new.utf16.count, spaceFollows: spaceFollows)
        var edit = result.text == raw ? TextEdit(r, new) : CellText.difference(old, result.text as NSString)
        edit.range.location += shown.location

        let row = i / columns, column = i % columns
        let cell = CellText.trimmed(result.text)
        let hasLeft = place.location > 0 && text.character(at: place.location - 1) == bar
        let hasRight = placeEnd < text.length && text.character(at: placeEnd) == bar
        // The line would begin something else than a row, or would be empty.
        let addsLeft = column == 0 && !hasLeft && CellText.beginsBlock(cell)
        // Without its last `|` the header would have one column less, and the only cell of a row no row at all.
        let isLast = isLastInItsRow(i)
        let addsRight = isLast && !hasRight && cell.isEmpty && (row == 0 || column == 0)
        var edits = [edit]
        if addsLeft { Self.add(TextEdit(NSRange(location: place.location, length: 0), "| "), to: &edits) }
        if addsRight { Self.add(TextEdit(NSRange(location: placeEnd, length: 0), " |"), to: &edits) }

        let head = text.substring(with: NSRange(location: place.location, length: max(0, shown.location - place.location)))
        let tail = text.substring(with: NSRange(location: NSMaxRange(shown), length: placeEnd - NSMaxRange(shown)))
        var inside = (addsLeft ? " " : "") + head + result.text + tail + (addsRight ? " " : "")
        if isLast, !hasRight, !cell.isEmpty { inside = CellText.withoutTail(inside) }
        var grid = self
        grid.cells[i] = Cell(place: inside as NSString, at: cells[i].place.location + (addsLeft ? 1 : 0))
        let delta = edits.reduce(0) { $0 + $1.delta }
        for k in cells.indices where k != i && cells[k].place.location >= NSMaxRange(cells[i].place) && k > i {
            grid.cells[k] = cells[k].moved(by: delta)
            // The row has a `|` at its end now, and what is typed after it gets one, too.
            if addsRight, k / columns == row {
                let next = NSRange(location: NSMaxRange(grid.cells[i].place) + 1, length: 0)
                grid.cells[k] = Cell(place: next, range: next, missing: .init(start: "", empty: k - i - 1, after: " |"))
            }
        }
        if isLast, !hasRight, !cell.isEmpty { grid.putMissing(after: i) }
        return Change(edits: edits, caret: shown.location + (addsLeft ? 2 : 0) + result.caret, grid: grid, cell: i)
    }

    /// No cell of the row is after it in the text.
    private func isLastInItsRow(_ i: Int) -> Bool { i % columns == columns - 1 || cells[i + 1].missing != nil }

    /// The missing cells of an open row are right after the text of its last cell `i`: the spaces at the end of a line belong to
    /// no cell. A caret after those spaces would be in the cell `i` with the next layer.
    private mutating func putMissing(after i: Int) {
        let place = NSRange(location: NSMaxRange(cells[i].place), length: 0)
        for k in i + 1..<(i / columns + 1) * columns { (cells[k].place, cells[k].range) = (place, place) }
    }

    /// The first text of a missing cell. The empty ones before it get into the row, too.
    private func addMissing(_ i: Int, _ new: String, at base: Int) -> Change? {
        let result = CellText.normalized(new, caret: new.utf16.count, spaceFollows: cells[i].missing?.after.isEmpty == false)
        guard !result.text.isEmpty, let missing = cells[i].missing else { return nil }
        let before = missing.before
        let first = i - i % columns, end = first + columns
        let empty = i - (cells[first..<end].firstIndex { $0.missing != nil } ?? i)
        // "[ |]  |  | " + text + "[ |]"
        let lead = max(0, before.utf16.count - 3 * empty - 1), prefix = String(before.prefix(lead))
        let at = cells[i].range.location
        let whole = before + result.text + missing.after
        var grid = self
        for k in 0..<empty { grid.cells[i - empty + k] = Cell(place: "  ", at: at + lead + 3 * k) }
        grid.cells[i] = Cell(place: " \(result.text)\(missing.after.isEmpty ? "" : " ")" as NSString, at: at + lead + 3 * empty)
        let next = NSRange(location: at + whole.utf16.count, length: 0)
        for k in i + 1..<cells.count {
            if k < end {
                grid.cells[k] = Cell(place: next, range: next, missing: .init(start: prefix, empty: k - i - 1, after: missing.after))
            } else {
                grid.cells[k] = cells[k].moved(by: whole.utf16.count)
            }
        }
        if missing.after.isEmpty, !CellText.trimmed(result.text).isEmpty {
            grid.cells[i] = Cell(place: CellText.withoutTail(" " + result.text) as NSString, at: grid.cells[i].place.location)
            grid.putMissing(after: i)
        }
        return Change(edits: [TextEdit(NSRange(location: base + at, length: 0), whole)],
                      caret: base + at + before.utf16.count + result.caret, grid: grid, cell: i)
    }

    /// Edits that touch become one: two of them at one place have no order.
    private static func add(_ e: TextEdit, to edits: inout [TextEdit]) {
        if e.range.location == edits[0].range.location, edits[0].range.length > 0 || e.replacement.hasSuffix(" ") {
            edits[0].replacement = e.replacement + edits[0].replacement
        } else if let last = edits.last, NSMaxRange(last.range) == e.range.location {
            edits[edits.count - 1].replacement += e.replacement
        } else if e.range.location < edits[0].range.location {
            edits.insert(e, at: 0)
        } else {
            edits.append(e)
        }
    }

    /// The table after an edit made elsewhere, by Undo or a plugin: `parts` became `lengths[n]` characters each. They are in
    /// the order of the text and relative to the table; `text` is the new text of the document. nil: not inside of one cell.
    public func edited(_ parts: [NSRange], lengths: [Int], in text: NSString, at base: Int) -> TableGrid? {
        guard let first = parts.first, let last = parts.last else { return self }
        let whole = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        guard let i = cells.firstIndex(where: { c in
            c.missing == nil && c.place.location <= whole.location && NSMaxRange(whole) <= NSMaxRange(c.place)
        }) else { return nil }
        let delta = zip(parts, lengths).reduce(0) { $0 + $1.1 - $1.0.length }
        let place = NSRange(location: base + cells[i].place.location, length: cells[i].place.length + delta)
        guard place.length >= 0, NSMaxRange(place) <= text.length else { return nil }
        let new = text.substring(with: place)
        guard CellText.normalized(new, caret: 0, spaceFollows: false).text == new else { return nil }
        // Typing would have added a `|` at the edge.
        let cell = CellText.trimmed(new), hasLeft = place.location > 0 && text.character(at: place.location - 1) == bar
        let hasRight = NSMaxRange(place) < text.length && text.character(at: NSMaxRange(place)) == bar
        if i % columns == 0, !hasLeft, CellText.beginsBlock(cell) { return nil }
        if isLastInItsRow(i), !hasRight, cell.isEmpty { return nil }
        var grid = self
        grid.cells[i] = Cell(place: (hasRight ? new : CellText.withoutTail(new)) as NSString, at: cells[i].place.location)
        for k in cells.indices where k > i { grid.cells[k] = cells[k].moved(by: delta) }
        if isLastInItsRow(i), !hasRight { grid.putMissing(after: i) }
        return grid
    }
}

private let bar: unichar = 0x7C, backslash: unichar = 0x5C

private func isSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 }

/// The source of one cell. A `|` in it has a backslash before it, and the two are one character for the user.
public enum CellText {
    /// Without line breaks, with every `|` escaped, and without a backslash that would escape the `|` after the cell.
    /// `caret` is a place in `s`; the result has the same place.
    static func normalized(_ s: String, caret: Int, spaceFollows: Bool) -> (text: String, caret: Int) {
        let units = Array(s.utf16)
        var out: [unichar] = [], place = 0, slashes = 0, i = 0
        out.reserveCapacity(units.count + 2)
        while i < units.count {
            let c = units[i]
            if i == caret { place = out.count }
            if c == bar, slashes % 2 == 0 { out.append(backslash) }
            slashes = c == backslash ? slashes + 1 : 0
            if c == 0x0D, i + 1 < units.count, units[i + 1] == 0x0A {
                if caret == i + 1 { place = out.count }
                i += 1
            }
            out.append(c == 0x0A || c == 0x0D ? 0x20 : c)
            i += 1
        }
        if caret >= units.count { place = out.count }
        if slashes % 2 == 1, !spaceFollows { out.append(0x20) }
        return (String(decoding: out, as: UTF16.self), place)
    }

    /// The caret is between a backslash and the `|` it escapes.
    public static func isInsidePair(_ at: Int, in s: NSString) -> Bool {
        guard at > 0, at < s.length, s.character(at: at) == bar else { return false }
        var k = at
        while k > 0, s.character(at: k - 1) == backslash { k -= 1 }
        return (at - k) % 2 == 1
    }

    /// A deletion takes a pair whole; an insertion goes before it.
    static func wholePairs(_ r: NSRange, in s: NSString) -> NSRange {
        let a = isInsidePair(r.location, in: s) ? r.location - 1 : r.location
        guard r.length > 0 else { return NSRange(location: a, length: 0) }
        let b = isInsidePair(NSMaxRange(r), in: s) ? NSMaxRange(r) + 1 : NSMaxRange(r)
        return NSRange(location: a, length: b - a)
    }

    /// The only part where the texts are different.
    public static func difference(_ old: NSString, _ new: NSString) -> TextEdit {
        let most = min(old.length, new.length)
        var a = 0, b = 0
        while a < most, old.character(at: a) == new.character(at: a) { a += 1 }
        if a > 0, UTF16.isLeadSurrogate(old.character(at: a - 1)) { a -= 1 }
        while b < most - a, old.character(at: old.length - 1 - b) == new.character(at: new.length - 1 - b) { b += 1 }
        if b > 0, UTF16.isTrailSurrogate(old.character(at: old.length - b)) { b -= 1 }
        return TextEdit(NSRange(location: a, length: old.length - a - b), new.substring(with: NSRange(location: a, length: new.length - a - b)))
    }

    /// Spaces at the end of a line belong to no cell.
    static func withoutTail(_ s: String) -> String { String(s.reversed().drop { $0 == " " || $0 == "\t" }.reversed()) }

    static func trimmed(_ s: String) -> String { s.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) }

    /// Whether a line that starts with this cell may be something else than a row: a list, a heading, a quote.
    static func beginsBlock(_ cell: String) -> Bool {
        let after = cell.unicodeScalars.drop { ("0"..."9").contains($0) }
        if after.count < cell.unicodeScalars.count, let c = after.first, c == "." || c == ")" { return true }
        guard let first = cell.unicodeScalars.first?.properties else { return true }
        return !first.isAlphabetic && ![.decimalNumber, .letterNumber, .otherNumber].contains(first.generalCategory)
    }
}
