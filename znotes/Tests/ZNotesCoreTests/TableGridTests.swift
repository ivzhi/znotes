import XCTest
@testable import ZNotesCore

/// What typing in a cell does to the source of a table. Where the cells are is told by a plugin; here a small reader with
/// the same rules does it.
final class TableGridTests: XCTestCase {
    /// `¦` is a cursor, `‹` and `›` are the ends of a selection.
    private func read(_ marked: String) -> (text: NSString, selection: NSRange) {
        let s = marked as NSString
        let caret = s.range(of: "¦"), a = s.range(of: "‹"), b = s.range(of: "›")
        let text = marked.filter { !"¦‹›".contains($0) } as NSString
        if caret.location != NSNotFound { return (text, NSRange(location: caret.location, length: 0)) }
        return (text, NSRange(location: a.location, length: b.location - 1 - a.location))
    }

    /// The table is the lines with `|` or, after the second one, any lines up to an empty one.
    static func grid(_ text: NSString, columns: Int) -> TableGrid? {
        var cells: [TableGrid.Cell] = [], at = 0
        let lines = (text as String).components(separatedBy: CharacterSet(charactersIn: "\n"))
        for (l, line) in lines.enumerated() {
            defer { at += line.utf16.count + 1 }
            guard l != 1 else { continue }
            let s = line as NSString
            var end = s.length
            while end > 0, [0x20, 0x09].contains(s.character(at: end - 1)) { end -= 1 }
            guard end > 0 else { break }
            var from = s.character(at: 0) == 0x7C ? 1 : 0, escaped = false, places: [NSRange] = []
            for i in from..<end {
                let c = s.character(at: i)
                if c == 0x7C, !escaped {
                    places.append(NSRange(location: from, length: i - from))
                    from = i + 1
                }
                escaped = c == 0x5C && !escaped
            }
            let closed = from == end && !places.isEmpty
            if from < end { places.append(NSRange(location: from, length: end - from)) }
            guard places.count <= columns else { return nil }
            cells += places.map { TableGrid.Cell(place: s.substring(with: $0) as NSString, at: at + $0.location) }
            for k in 0..<columns - places.count {
                let empty = String(repeating: "  |", count: k)
                let place = NSRange(location: at + end, length: 0)
                cells.append(.init(place: place, range: place, missing: closed ? .init(before: "\(empty) ", after: " |") : .init(before: " |\(empty) ", after: "")))
            }
        }
        return TableGrid(alignments: Array(repeating: .none, count: columns), cells: cells)
    }

    /// The text after an input in the cell with the cursor, or in the cell `cell`. Checks what the table is after it.
    private func type(_ new: String, _ marked: String, columns: Int = 2, cell: Int? = nil, line: UInt = #line) -> String? {
        let (text, selection) = read(marked)
        guard let grid = Self.grid(text, columns: columns), let i = grid.cell(at: selection, known: cell, in: text) else { XCTFail("no cell", line: line); return nil }
        let shown = grid.shown(i, selection: selection, in: text, at: 0)
        guard let change = grid.change(i, shown: shown, replacing: selection, with: new, in: text, at: 0) else { return nil }
        let after = NSMutableString(string: text)
        change.edits.apply(to: after)
        XCTAssertEqual(change.grid.cells.map(\.range), Self.grid(after, columns: columns)?.cells.map(\.range), "\(after)", line: line)
        for (a, b) in zip(change.edits, change.edits.dropFirst()) { XCTAssertLessThan(NSMaxRange(a.range), b.range.location, line: line) }
        after.insert("¦", at: change.caret)
        return after as String
    }

    func testOnlyTheCellChanges() {
        XCTAssertEqual(type("x", "|  a¦ |b   |\n|--|:-:|\n|1|   2 |"), "|  ax¦ |b   |\n|--|:-:|\n|1|   2 |")
        XCTAssertEqual(type("", "| ‹ab›c | d |\n|-|-|"), "| ¦c | d |\n|-|-|")
        XCTAssertEqual(type("x", "| ¦ | d |\n|-|-|"), "| x¦ | d |\n|-|-|", "typed after the first space")
        XCTAssertEqual(type("x", "|¦| d |\n|-|-|"), "|x¦| d |\n|-|-|")
        XCTAssertNil(type("", "| a¦ | d |\n|-|-|"))
    }

    // FR-T4
    func testBarsAndLineBreaks() {
        XCTAssertEqual(type("a|b", "| ¦x | d |\n|-|-|"), "| a\\|b¦x | d |\n|-|-|")
        XCTAssertEqual(type("1\r\n2\r3\n4", "| ¦ | d |\n|-|-|"), "| 1 2 3 4¦ | d |\n|-|-|")
        XCTAssertEqual(type("|", "| a\\¦ | d |\n|-|-|"), "| a\\|¦ | d |\n|-|-|", "it is escaped already")
        XCTAssertEqual(type("|", "| a\\\\¦ | d |\n|-|-|"), "| a\\\\\\|¦ | d |\n|-|-|")
    }

    func testBackslashAtTheEnd() {
        XCTAssertEqual(type("\\", "|a¦|d|\n|-|-|"), "|a\\¦ |d|\n|-|-|")
        XCTAssertEqual(type("\\", "| a¦ | d |\n|-|-|"), "| a\\¦ | d |\n|-|-|", "there is a space already")
        XCTAssertEqual(type("", "|a\\‹b›|d|\n|-|-|"), "|a\\¦ |d|\n|-|-|")
    }

    func testPairIsOneCharacter() {
        XCTAssertEqual(type("", "| a\\‹|›b | d |\n|-|-|"), "| a¦b | d |\n|-|-|")
        XCTAssertEqual(type("", "| a‹\\›|b | d |\n|-|-|"), "| a¦b | d |\n|-|-|")
        XCTAssertEqual(type("x", "| a\\¦|b | d |\n|-|-|"), "| ax¦\\|b | d |\n|-|-|")
        // What is left gets its escape back.
        XCTAssertEqual(type("", "| \\‹x›\\|b | d |\n|-|-|"), "| \\¦\\\\|b | d |\n|-|-|")
    }

    func testSpaceAtTheEndIsKeptForTheNextWord() {
        let text = "| a   | d |\n|-|-|" as NSString, grid = Self.grid(text, columns: 2)!
        XCTAssertEqual(grid.shown(0, selection: NSRange(location: 3, length: 0), in: text, at: 0), NSRange(location: 2, length: 1))
        XCTAssertEqual(grid.shown(0, selection: NSRange(location: 5, length: 0), in: text, at: 0), NSRange(location: 2, length: 3))
        XCTAssertEqual(type("b", "| a ¦  | d |\n|-|-|"), "| a b¦  | d |\n|-|-|")
        XCTAssertEqual(type("b", "|a ¦|d|\n|-|-|"), "|a b¦|d|\n|-|-|")
    }

    /// Spaces at the end of an open row are after its missing cells, whatever put them there.
    func testSpacesAtTheEndOfAnOpenRowAreAfterItsMissingCells() {
        let head = "| a | b | c\n|---|---|---\n"
        XCTAssertEqual(type(" ", head + "| e-¦\n| f", columns: 3), head + "| e- ¦\n| f")
        XCTAssertEqual(type(" ", head + "| e- ¦\n| f", columns: 3, cell: 3), head + "| e-  ¦\n| f")
        XCTAssertEqual(type("x", head + "| e- ¦\n| f", columns: 3, cell: 3), head + "| e- x¦\n| f")
        XCTAssertEqual(type("- ", head + "| e¦\n| f", columns: 3, cell: 4), head + "| e | - ¦\n| f")
        for (marked, new) in [("| e‹-›\n| f", "- "), ("| e‹- ›\n| f", "-")] {
            let (old, range) = read(head + marked), text = NSMutableString(string: old)
            text.replaceCharacters(in: range, with: new)
            let after = Self.grid(old, columns: 3)?.edited([range], lengths: [new.utf16.count], in: text, at: 0)
            // The spaces after the last cell are in no cell: an edit of them may be left to the plugin.
            if let after { XCTAssertEqual(after.cells.map(\.range), Self.grid(text, columns: 3)?.cells.map(\.range), marked) }
        }
    }

    /// The spaces at the end of an open row are of its last cell for a selection and for a caret nobody has put in another one.
    func testSelectionWithTheSpacesAtTheEndOfAnOpenRow() {
        let short = "| a | b | c\n|---|---|---\n", full = "| a | b\n|---|---\n| d "
        for (head, columns, cell) in [(short, 3, 3), (full, 2, 3)] {
            XCTAssertEqual(type("|", head + "| ‹e  ›\n| f", columns: columns), head + "| \\|¦\n| f")
            XCTAssertEqual(type("x", head + "| e‹ › \n| f", columns: columns), head + "| ex¦ \n| f")
            XCTAssertEqual(type("x", head + "| e ¦ \n| f", columns: columns), head + "| e x¦ \n| f")
            for marked in ["| ‹e ›", "| e‹ › ", "| e ‹ ›", "| e ¦ ", "| e  ¦"] {
                let (text, selection) = read(head + marked + "\n| f")
                XCTAssertEqual(Self.grid(text, columns: columns)?.cell(at: selection, in: text), cell, marked)
            }
        }
        XCTAssertEqual(type("", short + "| ‹e ›\n| f", columns: 3), short + "| ¦ |\n| f")
        // Not past the line, and not past a `|`.
        for marked in ["| ‹e \n›| f", "| ‹e | ›\n| f"] {
            let (text, selection) = read(short + marked)
            XCTAssertNil(Self.grid(text, columns: 3)?.cell(at: selection, in: text), marked)
        }
    }

    // 38: the table of the plan.
    func testMissingCells() {
        XCTAssertEqual(type("x", "| a | b | c |\n|-|-|-|\n| 1 |¦", columns: 3, cell: 5), "| a | b | c |\n|-|-|-|\n| 1 |  | x¦ |")
        XCTAssertEqual(type("x", "| a | b | c |\n|-|-|-|\n1 | 2¦", columns: 3, cell: 5), "| a | b | c |\n|-|-|-|\n1 | 2 | x¦")
        XCTAssertEqual(type("x", "| a | b | c |\n|-|-|-|\n1 |¦", columns: 3, cell: 5), "| a | b | c |\n|-|-|-|\n1 |  | x¦ |")
        XCTAssertEqual(type("x|", "| a | b | c | d |\n|-|-|-|-|\n| 1 |¦\n| 2 | 3 |", columns: 4, cell: 5),
                       "| a | b | c | d |\n|-|-|-|-|\n| 1 | x\\|¦ |\n| 2 | 3 |")
        XCTAssertNil(type("", "| a | b | c |\n|-|-|-|\n| 1 |¦", columns: 3, cell: 5))
    }

    func testTextsOfAMissingCell() {
        let empty = [0, 1, 2, 999].map { String(repeating: "  |", count: $0) + " " }
        for before in empty + empty.map { " |" + $0 } + ["", " ", "  |", " | ", "ё", "  ", "ё  | ", "|  |  | ", "  |\t"] {
            for after in ["", " |", "ё"] {
                let missing = TableGrid.Missing(before: before, after: after)
                XCTAssertEqual(missing.before, before)
                XCTAssertEqual(missing.after, after)
            }
        }
    }

    // 61, 62: what a row needs to stay one.
    func testBarsAtTheEdges() {
        let rest = "\n-|-\n1 | 2"
        for new in ["", "- x", "# x", "> x", "1. x", "12) x", "+", "`x`", "*x*"] {
            XCTAssertEqual(type(new, "‹a› | b\(rest)"), "| \(new)¦ | b\(rest)", new)
        }
        for new in ["x", "15", "1.5".replacingOccurrences(of: ".", with: ","), "я", "½"] {
            XCTAssertEqual(type(new, "a | b\n-|-\n‹1› | 2"), "a | b\n-|-\n\(new)¦ | 2", new)
        }
        XCTAssertEqual(type("", "a | ‹b›\(rest)"), "a | ¦ |\(rest)")
        XCTAssertEqual(type("", "a |‹b›\(rest)"), "a |¦ |\(rest)")
        XCTAssertEqual(type("", "| a |\n|-|\n‹b›", columns: 1), "| a |\n|-|\n| ¦ |")
        XCTAssertEqual(type("", "| a |\n|-|\n| ‹b›", columns: 1), "| a |\n|-|\n| ¦ |")
        XCTAssertEqual(type("", "| a |\n|-|\n‹b› |", columns: 1), "| a |\n|-|\n| ¦ |")
        XCTAssertEqual(type("", "| ‹a› | b |\n|-|-|"), "| ¦ | b |\n|-|-|", "it has them")
    }

    // MARK: Which cell

    func testCellOfASelection() throws {
        let (text, _) = read("| a | b | c |\n|---|---|---|\n| 1 |\n| 2 | 3 | 4 |")
        let grid = try XCTUnwrap(Self.grid(text, columns: 3))
        func cell(_ at: Int, _ length: Int = 0, known: Int? = nil) -> Int? { grid.cell(at: NSRange(location: at, length: length), known: known) }
        XCTAssertEqual(cell(0), 0)
        XCTAssertEqual(cell(6), 1)
        XCTAssertEqual(cell(13), 2, "after the last `|`")
        XCTAssertEqual(cell(20), 2, "in the line under the header")
        let end = text.range(of: "| 1 |").location + 5
        XCTAssertEqual(cell(end), 4, "the first missing one")
        XCTAssertEqual(cell(end, known: 5), 5)
        XCTAssertEqual(cell(0, known: 5), 0, "the cursor has left it")
        XCTAssertEqual(cell(2, 1), 0)
        XCTAssertNil(cell(2, 5), "two cells")
    }

    // MARK: Edits made elsewhere

    private func edited(_ marked: String, _ new: String, columns: Int = 2) -> TableGrid? {
        let (text, r) = read(marked), after = NSMutableString(string: text)
        after.replaceCharacters(in: r, with: new)
        let grid = Self.grid(text, columns: columns)!.edited([r], lengths: [new.utf16.count], in: after, at: 0)
        if let grid { XCTAssertEqual(grid, Self.grid(after, columns: columns)) }
        return grid
    }

    func testEditInsideOneCellKeepsTheTable() {
        XCTAssertNotNil(edited("| a¦ | b |\n|-|-|\n| 1 | 2 |", "x\\|"))
        XCTAssertNotNil(edited("| a | b |\n|-|-|\n| 1 | ‹2› |", ""))
        XCTAssertNil(edited("| a¦ | b |\n|-|-|", "x|"), "a new cell")
        XCTAssertNil(edited("| a¦ | b |\n|-|-|", "x\n"))
        XCTAssertNil(edited("| ‹a |› b |\n|-|-|", ""))
        XCTAssertNil(edited("| a |b¦|\n|-|-|", "\\"), "it would escape the `|`")
        XCTAssertNil(edited("| a | b |\n|-‹-›|-|", ""))
        XCTAssertNil(edited("‹a› | b\n-|-", "- "), "a list")
    }

    // MARK: Random edits

    func testRandomEditsKeepTheTable() {
        var random = TestRandom()
        let pieces = ["a", "|", "\\", "\\|", " ", "\n", "\r\n", "🙂", "- ", "1.", "é", "*"]
        for _ in 0..<3_000 {
            let columns = Int.random(in: 1...3, using: &random), open = Bool.random(using: &random), closed = Bool.random(using: &random)
            func row(_ cells: [String]) -> String { (open || columns == 1 ? "| " : "") + cells.joined(separator: " | ") + (closed || columns == 1 ? " |" : "") }
            var lines = [row((0..<columns).map { "h\($0)" }), row(Array(repeating: "---", count: columns))]
            for r in 0..<2 { lines.append(row((0..<columns).map { "c\(r)\($0)" })) }
            let text = NSMutableString(string: lines.joined(separator: "\n")), original = text.copy() as! NSString
            var grid = Self.grid(text, columns: columns)!, undo: [(NSRange, String)] = []
            let i = Int.random(in: 0..<grid.cells.count, using: &random)
            var caret = NSRange(location: NSMaxRange(grid.cells[i].range), length: 0)
            for _ in 0..<6 {
                let shown = grid.shown(i, selection: caret, in: text, at: 0)
                let a = Int.random(in: shown.location...NSMaxRange(shown), using: &random), b = Int.random(in: a...NSMaxRange(shown), using: &random)
                let others = grid.cells.indices.filter { $0 != i }.map { text.substring(with: grid.cells[$0].range) }
                let r = text.rangeOfComposedCharacterSequences(for: NSRange(location: a, length: b - a))
                guard let change = grid.change(i, shown: shown, replacing: Bool.random(using: &random) ? r : NSRange(location: r.location, length: 0),
                                               with: pieces.randomElement(using: &random)!, in: text, at: 0) else { continue }
                for e in change.edits.reversed() { undo.append((NSRange(location: e.range.location, length: e.replacement.utf16.count), text.substring(with: e.range))); text.replaceCharacters(in: e.range, with: e.replacement) }
                let read = Self.grid(text, columns: columns)
                XCTAssertEqual(change.grid.rows, 3, "\(text)")
                XCTAssertEqual(read?.cells.count, grid.cells.count, "\(original) → \(text)")
                // An emptied last cell of an open row is missing for the reader; the text around is the same.
                for (k, c) in zip(change.grid.cells, read?.cells ?? []) where c.missing == nil { XCTAssertEqual(k, c, "\(original) → \(text)") }
                XCTAssertEqual(others, change.grid.cells.indices.filter { $0 != i }.map { text.substring(with: change.grid.cells[$0].range) })
                grid = change.grid
                caret = NSRange(location: change.caret, length: 0)
            }
            for (r, old) in undo.reversed() { text.replaceCharacters(in: r, with: old) }
            XCTAssertEqual(text, original)
            if testRun?.hasSucceeded == false { return }
        }
    }
}
