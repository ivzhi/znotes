import Foundation

/// What a key does in a list: one replacement and the selection after it.
public struct ListTyping: Equatable, Sendable {
    /// Nil when the key is handled but nothing changes, like Tab on an item that cannot go deeper.
    public let edit: TextEdit?
    public let selection: NSRange
}

/// Commands on whole lines that may leave gaps in the numbers of a list.
public enum ListLineCommand: Equatable, Sendable {
    case delete, moveUp, moveDown
    /// Tab and ⇧Tab on several lines, with the parameters of `LineOperations`.
    case indent(unit: String), outdent(tabWidth: Int)
}

/// Typing rules of lists: Enter, ⇧Enter, Tab, ⇧Tab, Backspace, and the numbers after commands on lines.
/// Nil means that no list rule applies and the editor does what it does outside of lists.
extension ListEditing {
    /// In a list with more lines than this, only the new or shifted item gets a number; the others keep theirs.
    public static let recountLimit = 10_000

    // MARK: Keys

    /// Enter: the next item with the text right of the caret (FR-22); an item without text goes one level up or, at the
    /// top level, loses its marker (FR-23).
    public func newline(replacing sel: NSRange, lineEnding: LineEnding) -> ListTyping? {
        guard let item = item(at: sel), sel.location >= item.textStart else { return nil }
        if isBlank(from: item.textStart, to: item.end) {
            return unnest(sel) ?? removeMarker(item)
        }
        var marker = text.substring(with: NSRange(location: item.start, length: item.textStart - item.start))
        let line = item.line
        switch line.kind {
        case .checklist:
            let box = line.indentLength + 2
            marker = (marker as NSString).replacingCharacters(in: NSRange(location: box, length: 3), with: "[ ]")
        case .numbered:
            marker = (marker as NSString).replacingCharacters(in: NSRange(location: line.indentLength, length: line.digits),
                                                              with: String((line.number ?? 0) + 1))
        default: break
        }
        let br = lineEnding.sequence
        let raw = TextEdit(sel, br + marker)
        let caret = NSRange(location: sel.location + (raw.replacement as NSString).length, length: 0)
        guard line.kind == .numbered else { return ListTyping(edit: raw, selection: caret) }

        let region = region(around: item.number...item.number)
        let index = item.number - region.first
        var added = ListRow(line: line, place: (br as NSString).length + line.indentLength, isInserted: true, isMoved: true)
        added.line.number = (line.number ?? 0) + 1
        added.line.markerLength += String(added.line.number!).utf16.count - line.digits
        var rows = region.rows
        rows.insert(added, at: index + 1)
        return finish(raw, rows: rows, renumber(rows, of: region, .lines), selection: caret)
    }

    /// ⇧Enter: a line without a marker, aligned with the text of the item (FR-27).
    public func softNewline(replacing sel: NSRange, lineEnding: LineEnding) -> ListTyping? {
        guard let item = item(at: sel), sel.location >= item.textStart else { return nil }
        // Blanks after the marker belong to the indent of the text as far as they are left of the caret.
        var end = item.textStart
        if item.line.kind != .checklist, item.line.textColumn > item.line.indentColumns + item.line.markerLength {
            while end < sel.location, isSpace(end) { end += 1 }
        }
        let start = text.substring(with: NSRange(location: item.start, length: end - item.start))
        let body = lineEnding.sequence + String(start.map { $0 == "\t" ? "\t" : " " })
        return ListTyping(edit: TextEdit(sel, body),
                          selection: NSRange(location: sel.location + (body as NSString).length, length: 0))
    }

    /// Tab with the caret not after the start of the text: the item goes one level deeper (FR-24). The first item of a
    /// level stays where it is: it is one level deeper than the item above already.
    public func nest(_ sel: NSRange, style: IndentStyle) -> ListTyping? {
        guard sel.length == 0, let item = item(at: sel), isBlank(from: item.textStart, to: sel.location) else { return nil }
        let region = region(around: item.number...item.number)
        let index = item.number - region.first
        guard let above = region.rows[..<index].lastIndex(where: { $0.list != nil && $0.list == region.rows[index].list }) else {
            return ListTyping(edit: nil, selection: sel)
        }
        let column = item.line.indentColumns
        let parent = region.rows[above].line.textColumn
        let old = text.substring(with: NSRange(location: item.start, length: item.line.indentLength))
        // One step of the tab when Markdown reads the result as nested (FR-25), otherwise right under the parent's text.
        let step = style.spaceCount.map { column + max(1, $0) } ?? (column / 4 + 1) * 4
        let indent: String
        let target: Int
        if (parent...parent + 3).contains(step) {
            target = step
            indent = old + style.unit
        } else {
            target = parent
            indent = style.spaceCount == nil
                ? String(repeating: "\t", count: target / 4) + .spaces(target % 4)
                : old + .spaces(target - column)
        }
        return shift(item, in: region, to: indent, column: target, selection: sel)
    }

    /// ⇧Tab anywhere in an item: it goes one level up (FR-24). Nil at the top level: there is only the indent to remove.
    public func unnest(_ sel: NSRange) -> ListTyping? {
        guard let item = item(at: sel) else { return nil }
        let region = region(around: item.number...item.number)
        let index = item.number - region.first
        guard let list = region.rows[index].list, let outer = region.parents[list],
              let parent = region.rows[..<index].lastIndex(where: { $0.list == outer }) else { return nil }
        let line = region.rows[parent].line
        let indent = text.substring(with: NSRange(location: lines.start(ofLine: region.first + parent), length: line.indentLength))
        return shift(item, in: region, to: indent, column: line.indentColumns, selection: sel)
    }

    /// Backspace right after the marker removes the marker; the indent and the text stay (FR-26).
    public func backspace(caret: Int) -> ListTyping? {
        guard let item = item(at: NSRange(location: caret, length: 0)), caret == item.textStart else { return nil }
        return removeMarker(item)
    }

    /// The `[ ]` or `[x]` of a checklist item when `location` is one of its three characters.
    public func checkbox(at location: Int) -> NSRange? {
        guard (0..<text.length).contains(location) else { return nil }
        let number = lines.line(at: location)
        let line = line(number)
        guard line.kind == .checklist else { return nil }
        let box = NSRange(location: lines.start(ofLine: number) + line.indentLength + 2, length: 3)
        return NSLocationInRange(location, box) ? box : nil
    }

    // MARK: Commands on lines

    /// The command together with the new numbers and indents of the lists it touches (FR-30). Nil when there are none:
    /// the plain command is enough then. In a list that is too long to recount only lines that Tab and ⇧Tab shift get
    /// new numbers.
    public func perform(_ command: ListLineCommand, on sel: NSRange, lineEnding: LineEnding) -> ListTyping? {
        let operations = LineOperations(text: text, lines: lines, lineEnding: lineEnding)
        let span = operations.lineSpan(sel)
        guard hasList(around: span) else { return nil }
        let result: LineOperations.Result
        var touched = span
        switch command {
        case .delete: result = operations.delete(sel)
        case .moveUp:
            guard let r = operations.moveUp(sel) else { return nil }
            result = r
            touched = span.lowerBound - 1...span.upperBound
        case .moveDown:
            guard let r = operations.moveDown(sel) else { return nil }
            result = r
            touched = span.lowerBound...span.upperBound + 1
        case .indent(let unit): result = operations.indent(sel, unit: unit)
        case .outdent(let tabWidth): result = operations.outdent(sel, tabWidth: tabWidth)
        }
        let origin: NumberOrigin
        switch command {
        case .indent, .outdent: origin = .levels
        case .delete, .moveUp, .moveDown: origin = .lines
        }
        guard origin == .levels || touched.count <= Self.recountLimit else { return nil }
        let region = region(around: touched)
        guard origin == .levels || !region.isLong else { return nil }

        let first = touched.lowerBound - region.first
        let old = Array(region.rows[first..<first + touched.count])
        let inserted = result.edit.replacement as NSString
        let places = LineIndex(inserted)
        var new: [ListRow]
        switch command {
        case .delete: new = []
        case .moveUp, .moveDown:
            // The line the others pass is the one that stays.
            let others = command == .moveUp ? 0 : old.count - 1
            var moved = old
            let passed = moved.remove(at: others)
            for k in moved.indices { moved[k].isMoved = true }
            let upper = command == .moveUp ? moved : [passed]
            var lower = command == .moveUp ? [passed] : moved
            hold(&lower, under: upper, after: region.rows[..<first])
            new = upper + lower
        case .indent, .outdent:
            new = old
            for k in new.indices {
                new[k].line = ListLine(text: inserted, range: places.contentRange(ofLine: k))
                new[k].isShifted = new[k].line.indentColumns != old[k].line.indentColumns
                new[k].isMoved = new[k].isShifted
                // A line that goes together with its item stays under it, any other one is read as it stands.
                guard new[k].isShifted, let parent = new[k].parent else { continue }
                let above = parent.row - first
                new[k].parent = nil
                if above >= 0, new[above].isShifted {
                    new[k].parent = .init(list: parent.list, column: new[above].line.indentColumns, row: parent.row)
                }
            }
        }
        for k in new.indices {
            new[k].isInserted = true
            new[k].place = places.start(ofLine: k) + new[k].line.indentLength
        }
        var rows = region.rows
        rows.replaceSubrange(first..<first + touched.count, with: new)
        if command == .moveUp || command == .moveDown {
            // A line without a marker has no parent also when it is only too far left for the last item: it moves along.
            for k in rows.indices where rows[k].line.kind != nil && rows[k].parent == nil && !rows[k].isMoved {
                rows[k].staysPut = true
            }
        }
        let changes = renumber(rows, of: region, origin)
        guard !changes.numbers.isEmpty || changes.padding.contains(where: { $0 > 0 }) else { return nil }
        return finish(result.edit, rows: rows, changes, selection: result.selection)
    }

    /// Two parts changed places; `upper` follows the rows of `above` now. A nested line of `lower` whose item is above
    /// both stays as deep as it was: it goes under the item that is now last at the level of that one, also when the line
    /// starts left of it or its marker is too wide for the line — the layout moves the line right then.
    private func hold(_ lower: inout [ListRow], under upper: [ListRow], after above: ArraySlice<ListRow>) {
        // After an empty line the lists above are over: the lines below it have nothing to do with their items.
        if upper.contains(where: \.line.isBlank) { return }
        var nesting = ListNesting()
        for (i, row) in above.enumerated() { _ = nesting.add(row, at: i, digits: row.line.digits) }
        let depths = lower.map { row in row.parent.flatMap { $0.row < above.count ? nesting.depth(ofRow: $0.row) : nil } }
        for (i, row) in upper.enumerated() { _ = nesting.add(row, at: above.count + i, digits: row.line.digits) }
        for k in lower.indices {
            if lower[k].line.isBlank { return }
            guard let depth = depths[k], let row = nesting.row(atDepth: depth) else { continue }
            let item = row < above.count ? above[row] : upper[row - above.count]
            guard let list = item.list else { continue }
            lower[k].parent = .init(list: list, column: item.line.indentColumns, row: row, isExact: true)
        }
    }

    /// False when a command on these lines has nothing to do with lists. Ordinary text needs no more than this.
    private func hasList(around span: ClosedRange<Int>) -> Bool {
        // The neighbors first: they decide whether the lines are inside a list.
        for n in [span.lowerBound - 1, span.upperBound + 1] where n >= 0 && n < lines.lineCount && belongs(line(n)) { return true }
        return span.contains { line($0).kind != nil }
    }

    /// A list ends at an empty line and at a line without a marker and without an indent.
    private func belongs(_ l: ListLine) -> Bool { !l.isBlank && (l.kind != nil || l.indentColumns > 0) }

    // MARK: Items

    private struct Item {
        var number: Int
        var line: ListLine
        var start: Int
        var end: Int
        var textStart: Int { start + line.indentLength + line.markerLength }
    }

    /// The item that holds the whole selection on its line.
    private func item(at sel: NSRange) -> Item? {
        let number = lines.line(at: sel.location)
        let range = lines.contentRange(ofLine: number)
        guard NSMaxRange(sel) <= NSMaxRange(range) else { return nil }
        let line = line(number)
        guard line.kind != nil else { return nil }
        return Item(number: number, line: line, start: range.location, end: NSMaxRange(range))
    }

    private func isSpace(_ location: Int) -> Bool { [0x20, 0x09].contains(text.character(at: location)) }

    private func isBlank(from: Int, to: Int) -> Bool {
        var i = from
        while i < to, isSpace(i) { i += 1 }
        return i >= to
    }

    private func removeMarker(_ item: Item) -> ListTyping? {
        let marker = NSRange(location: item.start + item.line.indentLength, length: item.line.markerLength)
        let region = region(around: item.number...item.number)
        // Only the start of the line decides what it is now.
        let rest = NSRange(location: item.textStart, length: min(item.end - item.textStart, 256))
        let left = text.substring(with: NSRange(location: item.start, length: item.line.indentLength)) + text.substring(with: rest)
        var rows = region.rows
        let index = item.number - region.first
        rows[index].line = ListLine(text: left as NSString, range: NSRange(location: 0, length: (left as NSString).length))
        rows[index].place = item.textStart + rows[index].line.indentLength - item.line.indentLength
        rows[index].isMoved = true
        return finish(TextEdit(marker, ""), rows: rows, region.isLong ? Changes() : renumber(rows, of: region, .items),
                      selection: NSRange(location: marker.location, length: 0))
    }

    /// Gives the item another indent.
    private func shift(_ item: Item, in region: Region, to indent: String, column: Int, selection: NSRange) -> ListTyping {
        let raw = TextEdit(NSRange(location: item.start, length: item.line.indentLength), indent)
        let index = item.number - region.first
        var rows = region.rows
        rows[index].line.indentColumns = column
        rows[index].isMoved = true
        rows[index].isShifted = true
        rows[index].parent = nil
        /// A place in the indent stays there as far as the indent reaches.
        func moved(_ location: Int) -> Int {
            location >= NSMaxRange(raw.range) ? location + raw.delta : min(location, item.start + (indent as NSString).length)
        }
        let from = moved(selection.location)
        return finish(raw, rows: rows, renumber(rows, of: region, .levels),
                      selection: NSRange(location: from, length: moved(NSMaxRange(selection)) - from))
    }

    // MARK: Numbers

    /// The lines around a change up to the ends of their lists.
    private struct Region {
        /// Number of the first line.
        var first: Int
        var rows: [ListRow]
        /// The list around each list.
        var parents: [Int?]
        /// The lists have more lines than `recountLimit`; `rows` holds only the nearest ones.
        var isLong: Bool
    }

    /// A list ends at an empty line and at a line without a marker and without an indent. Reads at most
    /// `recountLimit + 1` lines around `span`, so the cost does not depend on the length of the list. Above a longer
    /// span as many are read, too: they have the lists that its lines go into.
    private func region(around span: ClosedRange<Int>) -> Region {
        let middle = span.map { line($0) }
        var count = middle.reduce(0) { $0 + (belongs($1) ? 1 : 0) }
        var above: [ListLine] = [], below: [ListLine] = []
        var n = span.lowerBound - 1
        while n >= 0, count <= Self.recountLimit || (middle.count > Self.recountLimit && above.count < Self.recountLimit) {
            let l = line(n)
            guard belongs(l) else { break }
            above.append(l)
            count += 1
            n -= 1
        }
        n = span.upperBound + 1
        while n < lines.lineCount, count <= Self.recountLimit {
            let l = line(n)
            guard belongs(l) else { break }
            below.append(l)
            count += 1
            n += 1
        }
        let first = span.lowerBound - above.count
        var nesting = ListNesting()
        var rows: [ListRow] = []
        rows.reserveCapacity(above.count + middle.count + below.count)
        for l in [above.reversed(), middle, below].joined() {
            let index = rows.count
            let list = nesting.add(l, row: index)
            rows.append(ListRow(line: l, list: list, parent: nesting.parent(of: l), source: index,
                                place: lines.start(ofLine: first + index) + l.indentLength))
        }
        return Region(first: first, rows: rows, parents: nesting.parents, isLong: count > Self.recountLimit)
    }

    /// The numbered items of one list before the change.
    private struct OldList {
        var first: Int
        var count = 0
        /// "1. 1. 1.": such a list stays so (FR-31).
        var isEqual = true
        var repeats: Bool { count > 1 && isEqual }
    }

    /// The old lists and the place of every line among the numbered items of its list.
    private func oldLists(_ region: Region) -> (lists: [Int: OldList], places: [Int]) {
        var lists: [Int: OldList] = [:]
        var places = [Int](repeating: 0, count: region.rows.count)
        for (i, row) in region.rows.enumerated() {
            guard let list = row.list, let number = row.line.number else { continue }
            var l = lists[list] ?? OldList(first: number)
            places[i] = l.count
            l.count += 1
            if number != l.first { l.isEqual = false }
            lists[list] = l
        }
        return (lists, places)
    }

    /// Where a list takes its first number from when it is not the one it had.
    private enum NumberOrigin {
        /// An item lost its marker: what is below it is a list that goes on with its own number.
        case items
        /// Lines came, went or moved: the list keeps its first number, a part cut off from it keeps its own.
        case lines
        /// Items changed their level: the list keeps its first number, a new level starts with 1.
        case levels
    }

    /// What a change does to the lines around it, by row: the numbers that change, and the columns to add to the indents.
    private struct Changes {
        var numbers: [Int: Int] = [:]
        var padding: [Int] = []
    }

    private func renumber(_ rows: [ListRow], of region: Region, _ origin: NumberOrigin) -> Changes {
        let (old, places) = oldLists(region)
        if region.isLong { return Changes(numbers: numbersOfMoved(rows, old)) }
        // Only a cancelled task throws, and typing is not one.
        guard let solved = try? ListLayout.solve(rows, digits: rows.map(\.line.digits), count: {
            recount(rows, $0, old, places, origin)
        }) else { return Changes() }
        return Changes(numbers: solved.numbers, padding: solved.padding)
    }

    /// New numbers by row, only those that change. A list that lost nothing but its end is left as it is.
    private func recount(_ rows: [ListRow], _ layout: ListLayout, _ old: [Int: OldList], _ places: [Int],
                         _ origin: NumberOrigin) -> [Int: Int] {
        var lists = [[Int]](repeating: [], count: layout.parents.count)
        for (i, list) in layout.lists.enumerated() {
            if let list, rows[i].line.kind == .numbered { lists[list].append(i) }
        }
        var continued = Set<Int>()
        var numbers: [Int: Int] = [:]
        // The list goes on in the part that is above: the order is that of the lines, not of the lists. After Tab and
        // ⇧Tab the shifted lines do not tell where a part is.
        let order = lists.indices.filter { !lists[$0].isEmpty }
            .map { id in (id: id, row: origin == .lines ? lists[id][0]
                                                        : lists[id].first { !rows[$0].isMoved } ?? lists[id][0]) }
            .sorted { $0.row < $1.row }
        for id in order.map(\.id) {
            let list = lists[id]
            let isNested = layout.parents[id] != nil
            let stayed = list.filter { !rows[$0].isMoved }
            // The list this one goes on from: that of the first item that stayed.
            // A shifted list outside of other lists keeps its number, also when a line that was under it is next to it now.
            let isLed = origin == .levels && !isNested && rows[list[0]].isMoved && places[list[0]] == 0
            let own = rows[isLed ? list[0] : stayed.first ?? list[0]].list
            let above = layout.above[list[0]]
            // A shorter number above let the items in: they were next to the item that they are under now.
            let isDeeper = own != nil && above >= 0 && rows[above].list == own
            // A line that moved to the top of a list has the first number, also when the rest is under it now. A new level
            // starts with 1: it leaves the number to the list around it.
            let isFirstPart = own.map {
                !isDeeper && (!stayed.isEmpty || origin == .lines) && continued.insert($0).inserted
            } ?? false

            // The same items in the same order?
            let from = rows[list[0]].source.map { places[$0] } ?? 0
            let isWhole = own != nil && list.enumerated().allSatisfy { k, i in
                rows[i].list == own && rows[i].source.map { places[$0] == from + k } ?? false
            }
            let isCutOff = !stayed.isEmpty && !isDeeper && (origin == .items || (origin == .lines && !isFirstPart))
            // Items that all went under another item are a new level, even with the numbers of a whole list.
            let isNewLevel = isDeeper || (origin == .levels && stayed.isEmpty && isNested)
            if isWhole, !isNewLevel, from == 0 || isCutOff { continue }

            let ownNumber = rows[stayed.first ?? list[0]].line.number ?? 1
            var next: Int
            switch origin {
            case _ where isDeeper: next = 1
            case .items: next = ownNumber
            case .lines: next = isFirstPart ? old[own!]?.first ?? 1 : ownNumber
            case .levels: next = isFirstPart ? old[own!]?.first ?? 1 : 1
            }
            let repeats = own.flatMap { old[$0]?.repeats } ?? false
                && (stayed.isEmpty ? list : stayed).allSatisfy { rows[$0].list == own }
            if repeats, !stayed.isEmpty { next = old[own!]!.first }
            for i in list {
                if rows[i].line.number != next { numbers[i] = next }
                if !repeats { next += 1 }
            }
        }
        return numbers
    }

    /// In a list too long to recount only the new and the shifted items get numbers: the one after the previous item of
    /// their level, or 1 (FR-29). Other lines keep their numbers and indents.
    private func numbersOfMoved(_ rows: [ListRow], _ old: [Int: OldList]) -> [Int: Int] {
        var nesting = ListNesting()
        /// The last numbered item of each list: the list it was in and its number.
        var last: [Int: (list: Int?, number: Int)] = [:]
        var numbers: [Int: Int] = [:]
        for (i, row) in rows.enumerated() {
            guard row.line.kind == .numbered, var number = row.line.number else { _ = nesting.add(row.line); continue }
            var line = row.line
            let list = nesting.item(column: line.indentColumns, content: line.textColumn)
            if row.isMoved {
                if let previous = last[list] {
                    let repeats = previous.list.flatMap { old[$0]?.repeats } ?? false
                    number = previous.number + (repeats ? 0 : 1)
                } else if nesting.parents[list] != nil {
                    number = 1
                }
                if number != line.number {
                    numbers[i] = number
                    line.markerLength += String(number).utf16.count - line.digits
                    nesting.moveText(to: line.textColumn)
                }
            }
            last[list] = (row.list, number)
        }
        return numbers
    }

    /// Puts the numbers and the indents into the change, so that one replacement does it all, and moves the selection
    /// with them.
    private func finish(_ raw: TextEdit, rows: [ListRow], _ changes: Changes, selection: NSRange) -> ListTyping {
        var before: [TextEdit] = [], inside: [TextEdit] = [], after: [TextEdit] = []
        /// The same edits in the text that `raw` leaves, for the selection.
        var placed: [TextEdit] = []
        func add(_ edit: TextEdit, _ row: ListRow) {
            var place = edit
            if row.isInserted {
                inside.append(edit)
                place.range.location += raw.range.location
            } else if row.place < raw.range.location {
                before.append(edit)
            } else {
                after.append(edit)
                place.range.location += raw.delta
            }
            placed.append(place)
        }
        for (i, row) in rows.enumerated() {
            // Blanks go to the end of the indent, right before the marker or the text.
            if !changes.padding.isEmpty, changes.padding[i] > 0 {
                add(TextEdit(NSRange(location: row.place, length: 0), .spaces(changes.padding[i])), row)
            }
            if let number = changes.numbers[i] {
                add(TextEdit(NSRange(location: row.place, length: row.line.digits), String(number)), row)
            }
        }
        var main = raw
        if !inside.isEmpty {
            let s = NSMutableString(string: raw.replacement)
            // From the end: blanks and a number may be at one place, the blanks first.
            for edit in inside.reversed() { s.replaceCharacters(in: edit.range, with: edit.replacement) }
            main.replacement = s as String
        }
        func moved(_ location: Int) -> Int {
            var shift = 0
            for e in placed {
                // A place before the marker stays before it, after the new blanks.
                guard e.range.location < location || (e.range.length == 0 && e.range.location == location) else { break }
                if NSMaxRange(e.range) > location { return min(location, e.range.location + e.replacement.utf16.count) + shift }
                shift += e.delta
            }
            return location + shift
        }
        let start = moved(selection.location)
        // Only a cancelled task throws, and typing is not one.
        let edit = (try? combine(before + [main] + after)) ?? nil
        return ListTyping(edit: edit, selection: NSRange(location: start, length: moved(NSMaxRange(selection)) - start))
    }
}
