import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Tables of the Markdown plugin as grids in a real editor: typing in the cells, keys, commands, what shows the source.
/// The rules of the source are in `TableGridTests` and in `plugins/markdown/src/table.rs`; files, sessions and menus of the
/// real application are in `MarkdownTableE2ETests`. Numbers in comments are the criteria of the plan.
class TableTestCase: MarkdownEditorTestCase {
    static let table = "| a | b |\n|---|---|\n| c | d |\n| e | f |"
    /// Three lines, the table, a line under it.
    static let text = "one\n\n" + table + "\n\nend\n"

    var decorations: EditorDecorations { editor.decorations }
    /// The editor of the cell, when it has the focus.
    var cellEditor: TableCellEditor? { window.firstResponder as? TableCellEditor }
    var grid: TableGridView? { tv.subviews.compactMap { $0 as? TableGridView }.first { !$0.isHidden } }

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    override func open(_ text: String, caret: Int = 0, size: NSSize = NSSize(width: 600, height: 400)) throws {
        window?.close()
        try super.open(text, caret: caret, size: size)
        // The window controller tells it.
        editor.onSelectionChange = { [unowned self] in runtime.selectionChanged(doc) }
    }

    /// Puts the caret right after the n-th `part` and leaves the focus where the table puts it.
    func enter(after part: String, _ n: Int = 0, file: StaticString = #filePath, line: UInt = #line) {
        select(NSMaxRange(range(part, n)))
        XCTAssertNotNil(cellEditor, "the cell has the focus", file: file, line: line)
    }

    /// Types where the focus is, letter by letter.
    func write(_ s: String, file: StaticString = #filePath, line: UInt = #line) throws {
        for c in s {
            let view = try XCTUnwrap(window.firstResponder as? NSTextView, file: file, line: line)
            grouped { view.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        }
        settle()
    }

    func key(_ selector: Selector, _ modifiers: NSEvent.ModifierFlags = [], file: StaticString = #filePath, line: UInt = #line) throws {
        let view = try XCTUnwrap(window.firstResponder as? NSTextView, file: file, line: line)
        let old = tv.keyModifiers
        tv.keyModifiers = { modifiers }
        grouped { view.doCommand(by: selector) }
        tv.keyModifiers = old
        settle()
    }

    func undo() { doc.undoManager.undo(); settle() }
    func redo() { doc.undoManager.redo(); settle() }

    /// Of the whole text, `¦` is the caret, `‹` and `›` are the ends of a selection.
    var marked: String {
        let s = NSMutableString(string: tv.string), r = tv.selectedRange()
        if r.length == 0 { s.insert("¦", at: r.location) } else { s.insert("›", at: NSMaxRange(r)); s.insert("‹", at: r.location) }
        return s as String
    }

    func openMarked(_ marked: String, size: NSSize = NSSize(width: 600, height: 400)) throws {
        let s = marked as NSString, start = s.rangeOfCharacter(from: CharacterSet(charactersIn: "¦‹")).location, end = s.range(of: "›").location
        try open(marked.filter { !"¦‹›".contains($0) }, size: size)
        select(start, end == NSNotFound ? 0 : end - start - 1)
    }

    func compose(_ s: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let view = try XCTUnwrap(window.firstResponder as? NSTextView, file: file, line: line)
        grouped { view.setMarkedText(s, selectedRange: NSRange(location: s.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        settle()
    }

    /// The middle of a cell, in the coordinates of the text view.
    func middle(_ i: Int) throws -> NSPoint {
        let grid = try XCTUnwrap(grid), r = tv.convert(grid.rect(of: i), from: grid)
        return NSPoint(x: r.midX, y: r.midY)
    }

    func click(_ p: NSPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) throws {
        window.events = [mouse(.leftMouseUp, p, clicks: clicks, flags: flags)]
        let hit = try XCTUnwrap(window.contentView?.hitTest(window.contentView!.superview!.convert(tv.convert(p, to: nil), from: nil)))
        hit.mouseDown(with: mouse(.leftMouseDown, p, clicks: clicks, flags: flags))
        window.events = []
        settle()
    }
}

final class TableCellTests: TableTestCase {
    // MARK: The grid

    // FR-T2: a grid instead of the source, also with the cursor in it; one line for the text around.
    func testTableIsAGrid() throws {
        try open(Self.text)
        let grid = try XCTUnwrap(grid)
        XCTAssertEqual((grid.grid.rows, grid.grid.columns).0, 3)
        XCTAssertEqual((0..<6).map(grid.shownText), ["a", "b", "c", "d", "e", "f"])
        XCTAssertEqual(shownText, "one\n\n▢\nend\n")
        XCTAssertGreaterThan(grid.frame.height, 3 * 15)
        XCTAssertFalse(doc.isDirty)
        enter(after: "| c")
        XCTAssertTrue(self.grid === grid)
        XCTAssertEqual(cellEditor?.string, "c")
        XCTAssertEqual(grid.active?.cell, 2)
        XCTAssertEqual(cellEditor.map { tv.convert($0.bounds, from: $0) }.map { grid.frame.contains($0) }, true)
    }

    // FR-T2: the look of the text in cells; the cell with the cursor shows its source.
    func testLookOfCells() throws {
        try open("| **h** | r |\n|:-:|--:|\n| **b** *i* ~~s~~ `c` [l](u) | x\\|y<br>z |\n\nend", caret: 75)
        let grid = try XCTUnwrap(grid)
        XCTAssertEqual((0..<4).map(grid.shownText), ["h", "r", "b i s c l", "x|y\nz"])
        let cell = grid.attributedText(of: 2)
        func at<T>(_ key: NSAttributedString.Key, _ i: Int, _: T.Type) -> T? { cell.attribute(key, at: i, effectiveRange: nil) as? T }
        XCTAssertEqual(at(.font, 0, NSFont.self)?.fontDescriptor.symbolicTraits.contains(.bold), true)
        XCTAssertEqual(at(.strikethroughStyle, 4, Int.self), 1)
        // The marks of code are there without a width, to hold the room for its paddings.
        XCTAssertEqual(cell.string, "b i s `c` l")
        XCTAssertNil(at(.codeInCell, 6, CodeInCell.self))
        XCTAssertEqual(at(.codeInCell, 7, CodeInCell.self)?.code.font.pointSize ?? 0, 0.92 * tv.font!.pointSize, accuracy: 0.01)
        XCTAssertGreaterThan(try XCTUnwrap(at(.kern, 6, CGFloat.self)), 0)
        XCTAssertGreaterThan(try XCTUnwrap(at(.kern, 8, CGFloat.self)), 0)
        XCTAssertEqual(at(.foregroundColor, 10, NSColor.self), .linkColor)
        XCTAssertEqual(at(.paragraphStyle, 0, NSParagraphStyle.self)?.alignment, .center)
        XCTAssertEqual((grid.attributedText(of: 3).attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .right)
        XCTAssertGreaterThan(grid.rect(of: 3).height, grid.rect(of: 1).height * 1.5, "two lines")
        enter(after: "**b**")
        XCTAssertEqual(cellEditor?.string, "**b** *i* ~~s~~ `c` [l](u)")
        enter(after: "x\\|y")
        XCTAssertEqual(cellEditor?.string, "x\\|y<br>z")
    }

    /// The text stays where it is when the caret enters the cell, and the paddings of code are not over the letters.
    func testNothingMovesInACell() throws {
        for size in [9.0, 13, 24] {
            var s = AppSettings()
            s.fontSize = size
            try open("| a | b |\n|---|---|\n| **c** | `d` |\n|  | x`e`y ==f== |\n\nend", caret: 60)
            editor.apply(settings: s)
            settle()
            let grid = try XCTUnwrap(grid), rows = (0..<6).map(grid.rect)
            let line = (1.55 * size).rounded(.down), height = line + 0.6 * size + 1
            for (i, r) in rows.enumerated() { XCTAssertEqual(r.height + 1, height, accuracy: 1, "cell \(i), \(size)") }
            for cell in 0..<6 {
                decorations.enter(cell, of: grid)
                settle()
                let editor = try XCTUnwrap(cellEditor), manager = try XCTUnwrap(editor.layoutManager)
                XCTAssertEqual((0..<6).map(grid.rect).map(\.minY), rows.map(\.minY), "cell \(cell), \(size)")
                XCTAssertEqual(editor.frame, grid.textRect(of: cell))
                XCTAssertEqual(editor.caretRect(at: tv.selectedRange().location).height, line, accuracy: 0.1)
                guard !editor.string.isEmpty else { continue }
                // The same baseline whatever the letters are.
                let font = try XCTUnwrap(tv.font)
                XCTAssertEqual(manager.location(forGlyphAt: 0).y, ((line - font.ascender + font.descender) / 2 + font.ascender).rounded(), accuracy: 0.01, "cell \(cell), \(size)")
            }
        }
    }

    // An index in a cell; the row is as high as without it.
    func testIndexesInCells() throws {
        try open("| x^2^ |\n|---|\n| H~2~O |\n| abc |\n\nend", caret: 41)
        let grid = try XCTUnwrap(grid)
        XCTAssertEqual((0..<3).map(grid.shownText), ["x2", "H2O", "abc"])
        func offset(_ cell: Int, _ at: Int) -> CGFloat? { grid.attributedText(of: cell).attribute(.baselineOffset, at: at, effectiveRange: nil) as? CGFloat }
        XCTAssertGreaterThan(try XCTUnwrap(offset(0, 1)), 0)
        XCTAssertLessThan(try XCTUnwrap(offset(1, 1)), 0)
        XCTAssertNil(offset(1, 2))
        XCTAssertEqual(grid.rect(of: 1).height, grid.rect(of: 2).height)
    }

    // A text in place of the source, with the look of the cell under its own.
    func testTextWidgetInACell() throws {
        try open("| a @x@ b |\n|--:|\n| c |\n\nend", caret: 26)
        var d = widget(.text, range("@x@"), reveal: .onItsLines)
        d.text = "крест"
        d.foreground = Decoration.Color.success.rawValue
        set([d])
        let grid = try XCTUnwrap(grid), text = grid.attributedText(of: 0)
        XCTAssertEqual(text.string, "a крест b")
        XCTAssertEqual(text.attribute(.foregroundColor, at: 3, effectiveRange: nil) as? NSColor, .systemGreen)
        XCTAssertNotEqual(text.attribute(.foregroundColor, at: 8, effectiveRange: nil) as? NSColor, .systemGreen)
        XCTAssertEqual((text.attribute(.font, at: 3, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold), true, "of the header")
        XCTAssertEqual((text.attribute(.paragraphStyle, at: 3, effectiveRange: nil) as? NSParagraphStyle)?.alignment, .right)
        enter(after: "a @x")
        XCTAssertEqual(cellEditor?.string, "a @x@ b")
    }

    func testEmojiInACell() throws {
        try open("| a :tent: b |\n|---|\n| c |\n\nend", caret: 26)
        XCTAssertEqual(try XCTUnwrap(grid).attributedText(of: 0).string, "a ⛺ b")
        enter(after: "a :te")
        XCTAssertEqual(cellEditor?.string, "a :tent: b")
    }

    // FR-T9, AC-T7, 52: no cell is hidden; a missing one is shown empty.
    func testTablesThatAreNotGrids() throws {
        try open("\n| a | b |\n|---|---|\n| c | d | extra |\n")
        XCTAssertNil(grid)
        XCTAssertTrue(shownText.contains("extra"))
        try open("\n| a | b |\n|---|---|\n| c |\n")
        XCTAssertEqual(try XCTUnwrap(grid).grid.cells.count, 4)
        XCTAssertEqual(tv.string, "\n| a | b |\n|---|---|\n| c |\n")
        func big(_ rows: Int) -> String { "\n| a | b |\n|---|---|\n" + String(repeating: "| c | d |\n", count: rows - 1) }
        try open(big(1000))
        XCTAssertEqual(try XCTUnwrap(grid).grid.cells.count, 2000)
        XCTAssertLessThan(try XCTUnwrap(grid).frame.height, 4_001, "only the part around the screen has a view")
        try open(big(1001))
        XCTAssertNil(grid)
    }

    // The grids of a document have 200 000 cells at most; the tables after them are the source, and the commands work there.
    func testMostCellsInADocument() throws {
        func row(_ cell: String) -> String { String(repeating: cell + "|", count: 31) + "\n" }
        let short = row("a") + row("-") + String(repeating: "a\n", count: 63) + "\n"
        let text = String(repeating: short, count: 1_900_000 / short.utf16.count)
        // Almost 2 million characters here and 400 000 in each of the two below: on the Intel runner of CI any of them may take
        // longer than the usual limit. The limit of the other tests stays.
        limit = 30
        try open(text)
        let grids = decorations.placed(in: NSRange(location: 0, length: text.utf16.count)).compactMap(\.decoration.table)
        XCTAssertEqual(grids.count, 200_000 / (31 * 64))
        XCTAssertLessThanOrEqual(grids.map(\.cells.count).reduce(0, +), 200_000)

        let full = (String(repeating: "a|", count: 20) + "\n" + String(repeating: "-|", count: 20) + "\n"
            + String(repeating: String(repeating: "b|", count: 20) + "\n", count: 99) + "\n")
        let before = String(repeating: full, count: 100)
        let last = "|x|y|\n|-|-|\n|1|2|\n"
        for (command, after) in [("table-row-below", last + "|  |  |\n"), ("table-delete-column", "|y|\n|-|\n|2|\n")] {
            try open(before + last)
            select(tv.text.length - 4)
            XCTAssertNil(tv.tableCell)
            run(command)
            XCTAssertEqual(tv.text.substring(from: before.utf16.count), after, command)
        }
    }

    // A column is not narrower than its longest word while the grid fits; the text wraps and the rows grow.
    func testWidths() throws {
        let long = String(repeating: "word ", count: 60)
        try open("\n| short | text |\n|---|---|\n| indivisible | \(long)|\n\nend", size: NSSize(width: 600, height: 900))
        let grid = try XCTUnwrap(grid), font = try XCTUnwrap(tv.font)
        XCTAssertLessThanOrEqual(grid.frame.maxX, tv.bounds.maxX)
        XCTAssertGreaterThanOrEqual(grid.textRect(of: 2).width, ("indivisible" as NSString).size(withAttributes: [.font: font]).width)
        XCTAssertGreaterThan(grid.rect(of: 3).height, 3 * grid.rect(of: 1).height)
        let below = y(ofLine: 5)
        XCTAssertGreaterThanOrEqual(below + 1, tv.convert(NSPoint(x: 0, y: grid.bounds.maxY), from: grid).y - tv.visibleRect.minY)
        window.setContentSize(NSSize(width: 300, height: 900))
        settle()
        XCTAssertLessThanOrEqual(try XCTUnwrap(self.grid).frame.maxX, tv.bounds.maxX)
        XCTAssertGreaterThan(y(ofLine: 5), below)
    }

    /// The heights kept for a range of widths are those of a table laid out anew.
    func testHeightsAfterManyWidths() throws {
        let words = "one three seven words and some `code` more "
        try open("\n| a | b | c |\n|---|:-:|--:|\n| \(words) | \(words)\(words) | **x** \(words) |\n| b | \(words) | c |\n\nend", size: NSSize(width: 600, height: 900))
        let grid = try XCTUnwrap(grid), widths = Array(stride(from: 520.0, to: 180, by: -7)) + Array(stride(from: 183.0, to: 520, by: 11))
        let kept = widths.map { grid.size(in: $0).height }
        XCTAssertGreaterThan(Set(kept).count, 5)
        for (width, height) in zip(widths, kept) {
            decorations.stylesChanged()
            XCTAssertEqual(grid.size(in: width).height, height, accuracy: 0.01, "\(width)")
        }
    }

    /// A wider cell with as many rows may have its high letters in one row or in two, and is lower or higher.
    func testHeightsWithHighLetters() throws {
        try checkHeights("wwwwwwwwwwww www wwwwwwwwww wwwww T wwwwww T wwwwwwwwww", high: "\u{0F67}\u{0FB1}\u{0F74}")
    }

    /// Two rows with high letters may be together as high as three without them.
    func testHeightsWithHighLettersAsOfWholeRows() throws {
        try checkHeights("wwww wwwwwwww www wwwwwwwwww wwwww T www w www wwwwww wwww wwwwwwww T wwwwwwwww", high: "\u{12000}")
    }

    /// The heights kept for a range of widths are those of a table laid out anew. `high` stands in place of every T.
    private func checkHeights(_ text: String, high: String, line: UInt = #line) throws {
        try open("\n| a |\n|---|\n| \(text.replacingOccurrences(of: "T", with: high)) |\n\nend", size: NSSize(width: 600, height: 900))
        let grid = try XCTUnwrap(grid), widths = Array(stride(from: 520.0, to: 120, by: -3)) + Array(stride(from: 121.0, to: 520, by: 2))
        let kept = widths.map { grid.size(in: $0).height }
        let anew = widths.map { width in
            decorations.stylesChanged()
            return grid.size(in: width).height
        }
        for i in widths.indices { XCTAssertEqual(kept[i], anew[i], accuracy: 0.01, "\(widths[i])", line: line) }
        // The same height on both sides of another one.
        var steps: [CGFloat] = []
        for height in anew[134...] where height != steps.last { steps.append(height) }
        XCTAssertLessThan(Set(steps).count, steps.count, "\(steps)", line: line)
    }

    /// The scroll bar goes and comes back while a letter is typed: only the first time costs anything.
    func testHeightsInTwoRoomsInTurn() throws {
        let row = "| some words here | and more words there | a few others too |\n"
        try open("\n| a | b | c |\n|---|---|---|\n" + String(repeating: row, count: 20) + "\nend", size: NSSize(width: 600, height: 900))
        let grid = try XCTUnwrap(grid), rooms: [CGFloat] = [260, 200], first = rooms.map { grid.size(in: $0).height }
        XCTAssertNotEqual(first[0], first[1])
        let measured = grid.heightsMeasured
        for _ in 0..<3 { XCTAssertEqual(rooms.map { grid.size(in: $0).height }, first) }
        XCTAssertEqual(grid.heightsMeasured, measured)
    }

    /// A highlight in a cell is as high as its letters and has the color for the background of now; the cells are not made anew.
    func testHighlightInACell() throws {
        defer { Theme.setBackgrounds(AppSettings().colors) }
        try open("| a | b |\n|---|---|\n| ==mark== | ==m `c` k== |\n\nend", caret: 50)
        let grid = try XCTUnwrap(grid), font = try XCTUnwrap(tv.font), made = grid.cellsMade
        /// Beside the left edge of the first letter, from the upper line of the cell to the lower one.
        func colors() -> [NSColor] {
            let r = tv.convert(grid.rect(of: 2), from: grid), x = tv.convert(grid.textRect(of: 2), from: grid).minX, picture = Picture(tv)
            return stride(from: r.minY + 0.5, to: r.maxY - 0.5, by: 0.5).map { picture.color(x + 0.25, $0) }
        }
        var seen: [NSColor] = []
        for rgb: UInt32 in [0xFFFFFF, 0x102030, 0xFDF6E3] {
            var s = AppSettings()
            s.colors.light.editorBackground = HexColor(rgb: rgb)
            editor.apply(settings: s)
            settle()
            let drawn = colors(), marked = drawn.indices.filter { drawn[$0] != drawn[0] }
            let first = try XCTUnwrap(marked.first), last = try XCTUnwrap(marked.last)
            XCTAssertEqual(CGFloat(last - first + 1) / 2, font.ascender - font.descender, accuracy: 1.5)
            XCTAssertEqual(grid.cellsMade, made + 4 * seen.count)
            // The same as in cells made now.
            decorations.stylesChanged()
            settle()
            XCTAssertEqual(colors(), drawn, String(rgb, radix: 16))
            seen.append(drawn[first + 1])
        }
        XCTAssertEqual(Set(seen).count, 3)
        // It goes on under the paddings of code.
        let around = grid.attributedText(of: 3)
        XCTAssertEqual(around.string, "m `c` k")
        var all = NSRange()
        XCTAssertNotNil(around.attribute(.backgroundInCell, at: 0, longestEffectiveRange: &all, in: NSRange(location: 0, length: around.length)))
        XCTAssertEqual(all.length, around.length)
        enter(after: "==mark")
        XCTAssertNotNil(cellEditor?.textStorage?.attribute(.backgroundInCell, at: 3, effectiveRange: nil))
    }

    /// The background and the letters on it, from the top of `area`, which is in the coordinates of the text view. The letters stand on `baseline`.
    private func drawn(in area: NSRect, _ scale: Int, file: StaticString = #filePath, line: UInt = #line) throws -> (top: CGFloat, bottom: CGFloat, baseline: CGFloat) {
        let picture = Picture(tv, scale: scale), step = 1 / CGFloat(scale)
        let xs = Array(stride(from: area.minX + step / 2, to: area.maxX, by: step)), ys = Array(stride(from: area.minY + step / 2, to: area.maxY, by: step))
        let colors = ys.map { y in xs.map { picture.color($0, y) } }
        var counts: [NSColor: Int] = [:]
        for color in colors.joined() { counts[color, default: 0] += 1 }
        let common = counts.sorted { $0.value > $1.value }.map(\.key), back = try XCTUnwrap(common.first, file: file, line: line)
        // Nothing else fills so many pixels.
        let fill = try XCTUnwrap(common.dropFirst().first { $0.brightnessComponent > 0.6 }, file: file, line: line)
        XCTAssertNotEqual(fill, back, file: file, line: line)
        let filled = ys.indices.filter { colors[$0].contains(fill) }, columns = xs.indices.filter { x in colors.contains { $0[x] == fill } }
        let left = try XCTUnwrap(columns.first, file: file, line: line), right = try XCTUnwrap(columns.last, file: file, line: line)
        let ink = ys.indices.filter { y in colors[y][left...right].contains { $0.brightnessComponent < 0.5 } }
        let top = try XCTUnwrap(filled.first, file: file, line: line), bottom = try XCTUnwrap(filled.last, file: file, line: line)
        return (CGFloat(top) * step, CGFloat(bottom + 1) * step, CGFloat(try XCTUnwrap(ink.last, file: file, line: line) + 1) * step)
    }

    /// Code in an index has its background at its letters, as in a paragraph.
    func testCodeInAnIndexInACell() throws {
        for size in [13.0, 24] {
            for mark in ["^", "~"] {
                let source = "x\(mark)`nn`\(mark)"
                var s = AppSettings()
                (s.fontSize, s.highlightCurrentLine) = (size, false)
                try open("\(source)\n\n| a |\n|---|\n| \(source) |\n\nend")
                editor.apply(settings: s)
                select(tv.text.length)
                settle()
                let grid = try XCTUnwrap(grid), row = try XCTUnwrap(tv.drawnRows.first)
                let paragraph = NSRect(x: tv.caretRect(at: 0)!.minX, y: row.minY - 4, width: 6 * size, height: row.maxY - row.minY + 8)
                for scale in [1, 2] {
                    let there = try drawn(in: paragraph, scale), here = try drawn(in: tv.convert(grid.textRect(of: 1), from: grid).insetBy(dx: 0, dy: -0.25 * size), scale)
                    let name = "\(mark), \(size), \(scale)x"
                    XCTAssertEqual(here.baseline - here.top, there.baseline - there.top, accuracy: 1.01, "above, \(name)")
                    XCTAssertEqual(here.bottom - here.baseline, there.bottom - there.baseline, accuracy: 1.01, "below, \(name)")
                }
            }
        }
    }

    /// A highlight is at the letters of the row, whatever it begins with.
    func testHighlightFromAnIndexInACell() throws {
        for size in [13.0, 24] {
            var s = AppSettings()
            (s.fontSize, s.highlightCurrentLine) = (size, false)
            try open("| a | b | c | d |\n|---|---|---|---|\n| ==x== | ==^2^ x== | ==~2~ x== | ==x ^2^== |\n\nend")
            editor.apply(settings: s)
            select(tv.text.length)
            settle()
            let grid = try XCTUnwrap(grid)
            for scale in [1, 2] {
                let all = try (4..<8).map { try drawn(in: tv.convert(grid.textRect(of: $0), from: grid).insetBy(dx: 0, dy: -0.25 * size), scale) }
                for (i, one) in all.enumerated() {
                    XCTAssertEqual(one.top, all[0].top, accuracy: 0.01, "\(i), \(size), \(scale)x")
                    XCTAssertEqual(one.bottom, all[0].bottom, accuracy: 0.01, "\(i), \(size), \(scale)x")
                }
            }
        }
    }

    // 56, FR-W23: one number, of the first line, at the top edge; the next line has the right one.
    func testLineNumbers() throws {
        try open(Self.text)
        let grid = try XCTUnwrap(grid), lines = editor.ruler.visibleLines()
        XCTAssertEqual(lines.map(\.line), [0, 1, 2, 6, 7])
        let row = try XCTUnwrap(lines.first { $0.line == 2 }).row, top = tv.convert(NSPoint(x: 0, y: grid.bounds.minY), from: grid).y
        XCTAssertEqual(row.minY, top, accuracy: 2)
        XCTAssertLessThan(row.height, grid.frame.height / 2)
        XCTAssertEqual(row.height, grid.headerHeight, accuracy: 0.5)
    }

    // MARK: Typing

    // FR-T3, FR-T4, AC-T2: the text is in the document at once, only in this cell.
    func testTypingChangesOneCell() throws {
        try open("one\n\n|  a |b   |\n|---|:--|\n| c|   d |\n", caret: 1)
        try click(middle(2))
        XCTAssertNotNil(cellEditor)
        XCTAssertEqual(tv.selectedRange().location, NSMaxRange(range("| c")), "\(marked)")
        try write("a|b")
        XCTAssertEqual(tv.string, "one\n\n|  a |b   |\n|---|:--|\n| ca\\|b|   d |\n")
        XCTAssertEqual(cellEditor?.string, "ca\\|b")
        XCTAssertTrue(doc.isDirty)
        try write("\\")
        XCTAssertEqual(tv.string, "one\n\n|  a |b   |\n|---|:--|\n| ca\\|b\\ |   d |\n")
        XCTAssertNotNil(grid)
        while doc.undoManager.canUndo { undo() }
        XCTAssertEqual(tv.string, "one\n\n|  a |b   |\n|---|:--|\n| c|   d |\n")
        XCTAssertNotNil(cellEditor)
    }

    /// Two characters of `\|` are one for the arrows and for deleting.
    func testEscapedBarIsOneCharacter() throws {
        try openMarked("| a | b |\n|---|---|\n| x\\|y¦ | d |")
        try key(#selector(NSResponder.moveLeft(_:)))
        try key(#selector(NSResponder.moveLeft(_:)))
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| x¦\\|y | d |")
        try key(#selector(NSResponder.moveRight(_:)))
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| x\\|¦y | d |")
        try key(#selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| x¦y | d |")
        undo()
        XCTAssertEqual(tv.string, "| a | b |\n|---|---|\n| x\\|y | d |")
        try openMarked("| a | b |\n|---|---|\n| x¦\\|y | d |")
        try key(#selector(NSResponder.deleteForward(_:)))
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| x¦y | d |")
        // What is left of a word is not joined with the next cell.
        try key(#selector(NSResponder.deleteBackward(_:)))
        try key(#selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| ¦y | d |")
        try key(#selector(NSResponder.deleteWordForward(_:)))
        XCTAssertEqual(tv.string, "| a | b |\n|---|---|\n|  | d |")
        try write("z")
        XCTAssertEqual(tv.string, "| a | b |\n|---|---|\n| z | d |")
    }

    // 64: letters one after another are one step of Undo.
    func testLettersAreOneStepOfUndo() throws {
        try open(Self.text)
        doc.undoManager.groupsByEvent = true
        enter(after: "| c")
        for c in ["x", "y", "z"] {
            try XCTUnwrap(cellEditor).insertText(c, replacementRange: NSRange(location: NSNotFound, length: 0))
            settle()
        }
        XCTAssertTrue(tv.string.contains("| cxyz | d |"))
        undo()
        XCTAssertEqual(tv.string, Self.text)
        XCTAssertEqual(marked, Self.text.replacingOccurrences(of: "| c ", with: "| c¦ "))
    }

    // 39, FR-W20: the caret comes back to the cell also from somewhere else.
    func testUndoFromTheTextComesBackToTheCell() throws {
        try open(Self.text)
        enter(after: "| c")
        try write("1")
        select(tv.text.length)
        XCTAssertTrue(window.firstResponder === tv)
        try write("2")
        let typed = tv.string
        undo()
        undo()
        XCTAssertEqual(tv.string, Self.text)
        XCTAssertEqual(tv.selectedRange().location, NSMaxRange(range("| c")))
        XCTAssertNotNil(cellEditor)
        redo()
        redo()
        XCTAssertEqual(tv.string, typed)
    }

    // 38, FR-T9: only the first letter puts the missing cells into the file, and the next ones go on in the same cell.
    func testMissingCell() throws {
        for slow in [false, true] {
            try open("| a | b | c |\n|---|---|---|\n| 1 |\n\nend", caret: 40)
            if slow { run("test-slow:200") }
            try click(middle(5))
            XCTAssertEqual(tv.string, "| a | b | c |\n|---|---|---|\n| 1 |\n\nend")
            XCTAssertEqual(grid?.active?.cell, 5)
            try write("xy")
            XCTAssertEqual(tv.string, "| a | b | c |\n|---|---|---|\n| 1 |  | xy |\n\nend", "slow: \(slow)")
            XCTAssertEqual(grid?.active?.cell, 5)
            try key(#selector(NSResponder.insertBacktab(_:)))
            try write("m")
            XCTAssertEqual(tv.string, "| a | b | c |\n|---|---|---|\n| 1 | m | xy |\n\nend")
            if slow { run("test-slow:0") }
        }
    }

    // The spaces typed at the end of an open row belong to no cell, and the missing cells are before them. The caret that went
    // there before the next layer stays in its cell, and a deletion in it changes nothing.
    func testDeletingInAMissingCellAfterTypedSpaces() throws {
        let text = "| a | b | c\n|---|---|---\n| e\n\nend"
        for cell in [4, 5] {
            for typed in ["- ", "-  ", " "] {
                for selector in [#selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:)),
                                 #selector(NSResponder.deleteWordBackward(_:)), #selector(NSResponder.deleteWordForward(_:))] {
                    let what = "\(selector) in the cell \(cell) after \(typed.debugDescription)"
                    try open(text)
                    run("test-slow:200")
                    enter(after: "| e")
                    try write(typed)
                    let expected = text.replacingOccurrences(of: "| e", with: "| e" + typed)
                    XCTAssertEqual(tv.string, expected, what)
                    try decorations.enter(cell, of: XCTUnwrap(grid, what))
                    try until { $0["formatted"] as? Bool == true }
                    settle()
                    let view = try XCTUnwrap(cellEditor, what)
                    XCTAssertEqual(view.string, "", what)
                    // As a click does.
                    view.setSelectedRange(NSRange(location: 0, length: 0))
                    XCTAssertEqual(view.string, "", what)
                    grouped { view.doCommand(by: selector) }
                    settle()
                    XCTAssertEqual(tv.string, expected, what)
                    XCTAssertEqual(grid?.active?.cell, cell, what)
                    run("test-slow:0")
                }
            }
        }
    }

    // Words typed in the last cell of an open row stay in it, also when a new layer comes after a space.
    func testWordsInTheLastCellOfAnOpenRow() throws {
        for waits in [false, true] {
            try open("| a | b | c\n|---|---|---\n| e\n\nend")
            enter(after: "| e")
            for c in " x  y" {
                try write(String(c))
                if waits { try until { $0["formatted"] as? Bool == true } }
                XCTAssertEqual(grid?.active?.cell, 3, "after \(c), waits: \(waits)")
            }
            XCTAssertEqual(tv.string, "| a | b | c\n|---|---|---\n| e x  y\n\nend", "waits: \(waits)")
        }
    }

    /// Open rows: a short one, the last line of its table or not, and a full one. The number is that of the cell after `e`.
    private static let openRows = [("| a | b\n|---|---\n| c | d\n| e\n| f | g\n\nend", 4), ("| a | b\n|---|---\n| c | d\n| e\n\nend", 4),
                                   ("| a | b | c\n|---|---|---\n| c | d | e\n| f\n\nend", 5)]

    // A selection with the spaces typed at the end of an open row is in its cell: what replaces it follows the rules of the table.
    func testSelectionWithTypedSpacesInAnOpenRow() throws {
        for (text, cell) in Self.openRows {
            for waits in [false, true] {
                for typed in ["x ", "x  "] {
                    for new in ["", "|", "y"] {
                        let what = "\(text.debugDescription), \(typed.debugDescription), \(new.debugDescription), waits: \(waits)"
                        try open(text)
                        let rows = try XCTUnwrap(grid, what).grid.rows
                        enter(after: "| e")
                        try write(" " + typed)
                        if waits { try until { $0["formatted"] as? Bool == true } }
                        try key(#selector(NSResponder.moveWordLeftAndModifySelection(_:)))
                        XCTAssertEqual(marked, text.replacingOccurrences(of: "| e", with: "| e ‹\(typed)›"), what)
                        XCTAssertEqual(grid?.active?.cell, cell, what)
                        if new.isEmpty { try key(#selector(NSResponder.deleteBackward(_:))) } else { try write(new) }
                        try until { $0["formatted"] as? Bool == true }
                        XCTAssertEqual(tv.string, text.replacingOccurrences(of: "| e", with: "| e " + (new == "|" ? "\\|" : new)), what)
                        XCTAssertEqual(grid?.active?.cell, cell, what)
                        XCTAssertEqual(grid?.grid.rows, rows, what)
                    }
                }
            }
        }
    }

    // Without any text left the short row gets its `|`, and the rows under it stay in the table.
    func testDeletingAllOfAnOpenRowWithATypedSpace() throws {
        for (text, cell) in Self.openRows {
            try open(text)
            let rows = try XCTUnwrap(grid).grid.rows
            enter(after: "| e")
            try write("x ")
            try key(#selector(NSResponder.moveWordLeftAndModifySelection(_:)))
            try key(#selector(NSResponder.deleteBackward(_:)))
            try until { $0["formatted"] as? Bool == true }
            XCTAssertEqual(tv.string, text.replacingOccurrences(of: "| e", with: cell == 4 ? "|  |" : "| "), text)
            XCTAssertEqual(grid?.active?.cell, cell, text)
            XCTAssertEqual(grid?.grid.rows, rows, text)
        }
    }

    // The caret among the typed spaces stays in the cell, whatever brought it there.
    func testCaretAmongTypedSpacesInAnOpenRow() throws {
        for (text, cell) in Self.openRows {
            for waits in [false, true] {
                func check(_ row: String, _ step: String, line: UInt = #line) throws {
                    if waits { try until { $0["formatted"] as? Bool == true } }
                    XCTAssertEqual(marked, text.replacingOccurrences(of: "| e", with: row), "\(step), waits: \(waits)", line: line)
                    XCTAssertEqual(grid?.active?.cell, cell, "\(step), \(text.debugDescription), waits: \(waits)", line: line)
                }
                try open(text)
                enter(after: "| e")
                try write("  ")
                try check("| e  ¦", "typed")
                try key(#selector(NSResponder.moveLeft(_:)))
                try check("| e ¦ ", "left")
                try write("x")
                try check("| e x¦ ", "a letter")

                try open(text)
                enter(after: "| e")
                try write(" ")
                undo()
                try check("| e¦", "undone")
                redo()
                try check("| e ¦", "redone")
                try write(" ")
                undo()
                try check("| e ¦", "the second undone")
                redo()
                try check("| e  ¦", "the second redone")
                try write("x")
                try check("| e  x¦", "a letter after it")
            }
        }
    }

    // The first text of a missing cell comes with the `|` around it. After a redo the caret is after the text, not after them.
    func testRedoOfTheFirstTextInAMissingCell() throws {
        // The row, what is before the first text of the missing cells, what is after it, the first missing cell.
        let rows = [("| d |", "| d |", " |", 5), ("| d | ", "| d |", " | ", 5), ("| d", "| d |", "", 5), ("d", "d |", "", 5),
                    ("| d | e |", "| d | e |", " |", 6), ("| d | e", "| d | e |", "", 6)]
        for (row, before, after, first) in rows {
            let text = "| a | b | c | x\n|---|---|---|---\n\(row)\n| f | g | h | i\n\nend"
            for cell in first...7 {
                for waits in [false, true] {
                    func check(_ typed: String, _ step: String, line: UInt = #line) throws {
                        if waits { try until { $0["formatted"] as? Bool == true } }
                        let what = "\(step), \(row.debugDescription), cell \(cell), waits: \(waits)"
                        let new = before + String(repeating: "  |", count: cell - first) + " " + typed + after
                        XCTAssertEqual(marked, text.replacingOccurrences(of: "\n\(row)\n", with: "\n\(new)\n"), what, line: line)
                        XCTAssertEqual(grid?.active?.cell, cell, what, line: line)
                    }
                    try open(text)
                    enter(after: first == 5 ? "\n" + before.prefix { $0 != "d" } + "d" : "| d | e")
                    while let now = grid?.active?.cell, now < cell { try key(#selector(NSResponder.insertTab(_:))) }
                    try write("z")
                    try check("z¦", "typed")
                    for _ in 0..<2 {
                        undo()
                        if waits { try until { $0["formatted"] as? Bool == true } }
                        XCTAssertEqual(tv.string, text, "undone")
                        XCTAssertEqual(grid?.active?.cell, cell, "undone, \(row.debugDescription)")
                        redo()
                        try check("z¦", "redone")
                    }
                    try write("y")
                    try check("zy¦", "the next letter")
                    // Also from another place of the text.
                    undo()
                    undo()
                    select(0)
                    redo()
                    try check("z¦", "redone from another cell")
                }
            }
        }
    }

    // A space alone leaves the missing cells where the caret is, and the selection is the same after the redo.
    func testRedoOfASpaceInAMissingCell() throws {
        for row in ["| d |", "| d"] {
            let text = "| a | b | c\n|---|---|---\n\(row)\n\nend"
            for cell in [4, 5] {
                for waits in [false, true] {
                    func check(_ step: String, line: UInt = #line) throws {
                        if waits { try until { $0["formatted"] as? Bool == true } }
                        let what = "\(step), \(row.debugDescription), cell \(cell), waits: \(waits)"
                        XCTAssertEqual(grid?.active?.cell, cell, what, line: line)
                        XCTAssertEqual(tv.tableCell?.index, cell, what, line: line)
                    }
                    try open(text)
                    enter(after: "| d")
                    while let now = grid?.active?.cell, now < cell { try key(#selector(NSResponder.insertTab(_:))) }
                    try write(" ")
                    try check("typed")
                    let typed = marked
                    undo()
                    XCTAssertEqual(tv.string, text)
                    redo()
                    XCTAssertEqual(marked, typed)
                    try check("redone")
                    // Where the space goes depends on the layer that has come, also without an undo; the letter is in the cell.
                    try write("y")
                    try until { $0["formatted"] as? Bool == true }
                    try check("the next letter")
                    XCTAssertEqual(cellEditor?.string.trimmingCharacters(in: .whitespaces), "y")
                }
            }
        }
    }

    // What is typed in two missing cells is two steps of Undo, with the last `|` in the row and without it.
    func testStepsOfTwoMissingCells() throws {
        for (row, one, two) in [("| d |", "| d | x |", "| d | x | y |"), ("| d", "| d | x", "| d | x | y")] {
            func text(_ row: String) -> String { "| a | b | c\n|---|---|---\n\(row)\n\nend" }
            try open(text(row))
            doc.undoManager.groupsByEvent = true
            enter(after: "| d")
            for s in ["x", "y"] {
                // Not `key`: its group would be one more step.
                try XCTUnwrap(cellEditor).doCommand(by: #selector(NSResponder.insertTab(_:)))
                settle()
                try XCTUnwrap(cellEditor).insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0))
                settle()
            }
            var steps = [tv.string]
            while doc.undoManager.canUndo {
                undo()
                steps.append(tv.string)
            }
            XCTAssertEqual(steps, [text(two), text(one), text(row)])
            redo()
            XCTAssertEqual(tv.string, text(one))
            XCTAssertEqual(grid?.active?.cell, 4, row)
            redo()
            XCTAssertEqual(tv.string, text(two))
            XCTAssertEqual(grid?.active?.cell, 5, row)
        }
    }

    // The caret kept for a redo adds no step of Undo, and a word comes back as it was typed.
    func testStepsOfAWordInAMissingCell() throws {
        let text = "| a | b | c\n|---|---|---\n| d |\n\nend"
        try open(text)
        doc.undoManager.groupsByEvent = true
        enter(after: "| d")
        try key(#selector(NSResponder.insertTab(_:)))
        func type(_ s: String) throws {
            for c in s {
                try XCTUnwrap(cellEditor).insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0))
                settle()
            }
        }
        func check(_ row: String, line: UInt = #line) {
            XCTAssertEqual(marked, text.replacingOccurrences(of: "| d |", with: row), line: line)
            XCTAssertEqual(grid?.active?.cell, 4, line: line)
        }
        try type("zyx")
        check("| d | zyx¦ |")
        undo()
        check("| d | z¦ |")
        undo()
        XCTAssertEqual(tv.string, text)
        redo()
        check("| d | z¦ |")
        redo()
        check("| d | zyx¦ |")
        XCTAssertFalse(doc.undoManager.canRedo)
        try type("w")
        check("| d | zyxw¦ |")

        // Nothing follows the text in an open row, and the word is one step.
        let openRow = "| a | b | c\n|---|---|---\n| d\n\nend", word = openRow.replacingOccurrences(of: "| d", with: "| d | zyx¦")
        try open(openRow)
        doc.undoManager.groupsByEvent = true
        enter(after: "| d")
        try key(#selector(NSResponder.insertTab(_:)))
        try type("zyx")
        XCTAssertEqual(marked, word)
        undo()
        XCTAssertEqual(tv.string, openRow)
        redo()
        XCTAssertEqual(marked, word)
        XCTAssertFalse(doc.undoManager.canRedo)
    }

    // A pasted text is one line of the cell, whatever breaks it has.
    func testPaste() throws {
        for lineBreak in ["\n", "\r", "\r\n"] {
            try openMarked("| a | b |\n|---|---|\n| c¦ | d |")
            tv.pasteboard = NSPasteboard.withUniqueName()
            tv.pasteboard.setString("1\(lineBreak)2|3", forType: .string)
            grouped { NSApp.sendAction(#selector(NSText.paste(_:)), to: window.firstResponder, from: nil) }
            settle()
            XCTAssertEqual(marked, "| a | b |\n|---|---|\n| c1 2\\|3¦ | d |")
            undo()
            XCTAssertEqual(marked, "| a | b |\n|---|---|\n| c¦ | d |")
        }
    }

    // Copy, cut and "Select All" are those of the cell.
    func testClipboard() throws {
        try openMarked("| a | b |\n|---|---|\n| word¦ | d |\n\nend")
        tv.pasteboard = NSPasteboard.withUniqueName()
        let cell = try XCTUnwrap(cellEditor)
        cell.selectAll(nil)
        settle()
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| ‹word› | d |\n\nend")
        cell.copy(nil)
        XCTAssertEqual(tv.pasteboard.string(forType: .string), "word")
        grouped { cell.cut(nil) }
        settle()
        XCTAssertEqual(tv.string, "| a | b |\n|---|---|\n|  | d |\n\nend")
        XCTAssertNotNil(cellEditor)
        grouped { cell.paste(nil) }
        settle()
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| word¦ | d |\n\nend")
    }

    // 46, FR-T5: the buttons of a look work in a cell; a bar in code and in an address is written with a backslash.
    func testMarksInACell() throws {
        for (command, after) in [("bold", "**‹word›**"), ("italic", "*‹word›*"), ("strikethrough", "~~‹word›~~"), ("highlight", "==‹word›=="),
                                 ("code", "`‹word›`")] {
            try openMarked("| a | b |\n|---|---|\n| ‹word› | d |")
            run(command)
            XCTAssertEqual(marked, "| a | b |\n|---|---|\n| \(after) | d |")
            XCTAssertNotNil(cellEditor, command)
            try key(#selector(NSResponder.moveRight(_:)))
            try write("|")
            XCTAssertEqual(try XCTUnwrap(grid).grid.cells.count, 4)
            XCTAssertTrue(tv.string.contains("word\\|"), tv.string)
        }
        try openMarked("| a | b |\n|---|---|\n| ‹word› | d |")
        run("link")
        run("test-form:word\nhttp://a.example/?x|y")
        run("test-form-press:0")
        XCTAssertEqual(tv.string, "| a | b |\n|---|---|\n| [word](http://a.example/?x\\|y) | d |")
        XCTAssertEqual(grid?.grid.cells.count, 4)
    }

    // 61, 62: the bars at the edges without which the line would be no row.
    func testBarsAtTheEdges() throws {
        try openMarked("a | b\n--- | ---\n1¦ | 2")
        try write("5")
        XCTAssertEqual(tv.string, "a | b\n--- | ---\n15 | 2", "62")
        for (typed, line) in [("-", "| - | 2"), ("#", "| # | 2"), (">", "| > | 2"), ("1.", "| 1. | 2")] {
            try openMarked("a | b\n--- | ---\n‹1› | 2")
            try write(typed)
            XCTAssertEqual(tv.string, "a | b\n--- | ---\n" + line)
            XCTAssertEqual(grid?.grid.cells.count, 4, typed)
            XCTAssertNotNil(cellEditor)
            while doc.undoManager.canUndo { undo() }
            XCTAssertEqual(tv.string, "a | b\n--- | ---\n1 | 2")
        }
        // The only cell of a short row: without the second bar the line would be no row.
        for row in ["| 1¦", "1¦"] {
            try openMarked("a | b\n--- | ---\n" + row)
            try key(#selector(NSResponder.deleteBackward(_:)))
            XCTAssertEqual(tv.string, "a | b\n--- | ---\n|  |")
            try until { $0["formatted"] as? Bool == true }
            XCTAssertEqual(grid?.grid.cells.count, 4)
            try key(#selector(NSResponder.insertTab(_:)))
            try write("x")
            XCTAssertEqual(tv.string, "a | b\n--- | ---\n|  | x |")
        }
        try openMarked("a | b¦\n--- | ---\n1 | 2")
        try key(#selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(tv.string, "a |  |\n--- | ---\n1 | 2")
        XCTAssertEqual(grid?.grid.cells.count, 4)
        undo()
        XCTAssertEqual(tv.string, "a | b\n--- | ---\n1 | 2")
    }

    // 37: any edits in any cell keep the table and the other cells, and Undo brings the text back.
    func testRandomEdits() throws {
        let tables = ["| a | b |\n|---|---|\n| c\\|x | d\\\\ |\n| e | f |", "a | b\n--- | ---\nc\\|x | d\\\\\ne | f", "| a | b\n|---|---\n| c | d\n| e",
                      "a | b |\n---|---|\nc | d |\n1 | f |", "| a |\n|---|\n| c |\n| e |"]
        var random = TestRandom()
        let seed = random.seed
        for table in tables {
            let text = "one\n\n\(table)\n\nend"
            try open(text)
            let cells = try XCTUnwrap(grid).grid.cells.count, columns = try XCTUnwrap(grid).grid.columns
            for step in 0..<25 {
                let i = Int.random(in: 0..<cells, using: &random)
                try decorations.enter(i, of: XCTUnwrap(grid, "seed \(seed), step \(step): \(tv.string)"))
                let view = try XCTUnwrap(cellEditor), before = sources(), length = view.string.utf16.count
                view.setSelectedRange(NSRange(location: Int.random(in: 0...length, using: &random), length: 0))
                switch Int.random(in: 0..<6, using: &random) {
                case 0: grouped { view.deleteBackward(nil) }
                case 1: grouped { view.deleteForward(nil) }
                case 2: grouped { view.deleteWordBackward(nil) }
                case 3:
                    view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                    grouped { view.insertText("日|本", replacementRange: NSRange(location: NSNotFound, length: 0)) }
                default:
                    let s = ["|", "\\", "x", "a|b\\", "1\r\n2", "- ", " ", "**", "`"].randomElement(using: &random)!
                    grouped { view.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
                }
                settle()
                let what = "seed \(seed), step \(step), cell \(i): \(tv.string)", after = sources()
                XCTAssertEqual(after.count, cells, what)
                XCTAssertEqual(try XCTUnwrap(grid, what).grid.columns, columns, what)
                for k in 0..<cells where k != i { XCTAssertEqual(after[k], before[k], what) }
                try until { $0["formatted"] as? Bool == true }
                XCTAssertEqual(sources(), after, "the plugin sees the same: " + what)
            }
            while doc.undoManager.canUndo { doc.undoManager.undo() }
            settle()
            XCTAssertEqual(tv.string, text, "seed \(seed)")
        }
    }

    private func sources() -> [String] {
        guard let table = tv.text.length > 5 ? decorations.shownTable(at: NSRange(location: 5, length: 0)) : nil else { return [] }
        return table.grid.cells.map { tv.text.substring(with: NSRange(location: table.range.location + $0.range.location, length: $0.range.length)) }
    }

    // 42: the parser is slow, and nothing flickers or loses the focus.
    func testSlowParserDoesNotTakeTheGrid() throws {
        try open(Self.text)
        enter(after: "| c")
        run("test-slow:200")
        let grid = try XCTUnwrap(grid), cell = try XCTUnwrap(cellEditor)
        for c in ["x", "|", "y"] {
            grouped { cell.insertText(c, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            window.displayIfNeeded()
            XCTAssertTrue(self.grid === grid)
            XCTAssertTrue(cellEditor === cell)
            XCTAssertTrue(cell.superview === grid)
        }
        XCTAssertEqual(cell.string, "cx\\|y")
        try until { $0["formatted"] as? Bool == true }
        XCTAssertTrue(self.grid === grid)
        XCTAssertTrue(cellEditor === cell)
        run("test-slow:0")
    }

    // 43: edits above move the table; the cell, its view and the focus stay.
    func testEditsAboveKeepTheCell() throws {
        try open(Self.text)
        enter(after: "| d")
        let grid = try XCTUnwrap(grid), cell = try XCTUnwrap(cellEditor)
        for edit in [TextEdit(NSRange(location: 3, length: 0), "\n\n| x |\n|---|\n| y |\n"), TextEdit(NSRange(location: 3, length: 0), "\n\n![](a.png)"), TextEdit(NSRange(location: 0, length: 3), "")] {
            grouped { doc.pluginApply([(edit.range, edit.replacement)], undoName: "x") }
            settle()
            XCTAssertTrue(cellEditor === cell)
            XCTAssertTrue(cell.superview === grid)
            XCTAssertEqual(grid.active?.cell, 3)
            XCTAssertEqual(tv.selectedRange().location, NSMaxRange(range("| c | d")))
            doc.undoManager.undo()
            settle()
            XCTAssertEqual(tv.string, Self.text)
            enter(after: "| d")
            XCTAssertTrue(cell.superview === grid)
        }
    }

    // MARK: Input methods

    // 40: nothing unfinished in the document, and a new layer does not interrupt the input.
    func testCompositionIsNotInTheDocument() throws {
        try open(Self.text)
        enter(after: "| c")
        try compose("に")
        try compose("にほ")
        XCTAssertEqual(tv.string, Self.text)
        XCTAssertEqual(cellEditor?.string, "cにほ")
        run("test-slow:0")
        runtime.documentOpened(doc)
        settle()
        XCTAssertEqual(cellEditor?.hasMarkedText(), true)
        let table = try XCTUnwrap(decorations.shownTable(at: tv.selectedRange()))
        var d = Decoration(id: 9, .style, range("one"))
        d.styleFlags = 1
        set([d])
        XCTAssertEqual(cellEditor?.hasMarkedText(), true)
        XCTAssertEqual(decorations.shownTable(at: tv.selectedRange())?.id, table.id)
        try write("日")
        XCTAssertEqual(tv.string, Self.text.replacingOccurrences(of: "| c ", with: "| c日 "))
        XCTAssertEqual(cellEditor?.hasMarkedText(), false)
        undo()
        XCTAssertEqual(tv.string, Self.text)
    }

    // 41: whatever comes next, the letters are in the document.
    func testCompositionIsFinishedBeforeAnythingElse() throws {
        let done = Self.text.replacingOccurrences(of: "| c ", with: "| cにほ ")
        let next: [(String, () throws -> Void)] = [
            ("a click into the text", { [self] in try click(point(1)) }),
            ("another cell", { [self] in try click(middle(3)) }),
            ("Tab", { [self] in grouped { tv.doCommand(by: #selector(NSResponder.insertTab(_:))) } }),
            ("another place", { [self] in editor.goTo(line: 1) }),
            ("the focus", { [self] in window.makeFirstResponder(nil) }),
            ("another tab", { [self] in editor.willHide() }),
            ("the mode", { [self] in run("mode-source") }),
            ("the plugin", { [self] in runtime.disable(id) }),
        ]
        for (name, action) in next {
            if runtime.instances[id] == nil { try runtime.enable(id) }
            try open(Self.text)
            enter(after: "| c")
            try compose("にほ")
            XCTAssertEqual(tv.string, Self.text)
            doc.undoManager.beginUndoGrouping()
            try action()
            doc.undoManager.endUndoGrouping()
            settle()
            XCTAssertEqual(tv.string, done, name)
            XCTAssertFalse(tv.isComposing, name)
        }
    }

    /// The places of an edit from elsewhere are those of the text without the unfinished letters.
    func testEditFromElsewhereDuringComposition() throws {
        try open(Self.text)
        enter(after: "| c")
        try compose("にほ")
        let end = range("end")
        grouped { doc.pluginApply([(end, "fin")], undoName: "x") }
        settle()
        XCTAssertEqual(tv.string, Self.text.replacingOccurrences(of: "| c ", with: "| cにほ ").replacingOccurrences(of: "end", with: "fin"))
    }

    // MARK: Focus

    // 44: a search keeps the focus; after it the text has it.
    func testFocusOfASearch() throws {
        try open(Self.text)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        editor.scrollView.addSubview(field)
        window.makeFirstResponder(field)
        settle()
        let search = window.firstResponder
        XCTAssertFalse(search === tv)
        tv.selectMatch(range("d", 1)) // "end" has the first after the table
        select(range("| c").location + 3)
        XCTAssertTrue(window.firstResponder === search, "the cell does not take the focus")
        tv.selectMatch(NSRange(location: range("| d").location + 2, length: 1))
        settle()
        XCTAssertNil(grid, "the match is shown in the source")
        XCTAssertTrue(window.firstResponder === search)
        window.makeFirstResponder(tv)
        settle()
        XCTAssertTrue(window.firstResponder === tv)
        select(range("| c").location + 3)
        XCTAssertNotNil(cellEditor)
        window.makeFirstResponder(field)
        settle()
        XCTAssertNil(cellEditor)
        window.makeFirstResponder(tv)
        settle()
        XCTAssertNotNil(cellEditor, "back to the cell")
    }

    // MARK: Colors

    /// The settings window changes only this color; the text keeps its own.
    func testBackgroundOfTheEditorIsThatOfTheTable() throws {
        try open(Self.text)
        let grid = try XCTUnwrap(grid)
        var s = AppSettings()
        s.colors.light.editorBackground = HexColor(rgb: 0x102030)
        s.colors.dark.editorBackground = HexColor(rgb: 0x102030)
        XCTAssertNotEqual(decorations.cellStyle.background, Theme.editorBackground(s.colors))
        // `needsDisplay` of a view in a window nobody sees is always false; its layer knows.
        let layer = try XCTUnwrap(grid.layer)
        layer.displayIfNeeded()
        XCTAssertFalse(layer.needsDisplay())
        editor.apply(settings: s)
        let shown = try XCTUnwrap(decorations.cellStyle.background.usingColorSpace(.sRGB)), wanted = try XCTUnwrap(Theme.editorBackground(s.colors).usingColorSpace(.sRGB))
        XCTAssertEqual(shown, wanted)
        XCTAssertTrue(layer.needsDisplay(), "drawn again")
    }

    private func rgb(_ color: NSColor) throws -> [Int] {
        var c: NSColor?
        tv.effectiveAppearance.performAsCurrentDrawingAppearance { c = color.usingColorSpace(.sRGB) }
        return bytes(try XCTUnwrap(c))
    }

    private func bytes(_ c: NSColor) -> [Int] { [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) } }

    /// What `view` shows at a point of its bounds. Not by `draw`: only the display makes the selection of an inactive window gray.
    private func drawn(_ view: NSView, at p: NSPoint) throws -> [Int] {
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds)?.retagging(with: .sRGB))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        // Its components are those of the image: no conversion.
        return bytes(try XCTUnwrap(image.colorAt(x: Int(p.x * scale), y: Int(p.y * scale))))
    }

    /// A selected table and the text selected in a cell look like the rest of the selection.
    func testSelectionHasTheColorOfTheText() throws {
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            try open(Self.text)
            window.appearance = NSAppearance(named: appearance)
            window.key = true
            let inactive = try rgb(.unemphasizedSelectedTextBackgroundColor)
            select(0, tv.text.length)
            let grid = try XCTUnwrap(grid), layer = try XCTUnwrap(grid.layer)
            XCTAssertTrue(grid.isTaken)
            // Inside the padding of a cell under the header.
            let r = grid.rect(of: 2), empty = NSPoint(x: r.minX + 3, y: r.midY)
            XCTAssertEqual(try drawn(grid, at: empty), try rgb(tv.selectionColor), "table")

            func redraws(_ what: String, _ change: () -> Void) {
                layer.displayIfNeeded()
                XCTAssertFalse(layer.needsDisplay(), what)
                change()
                XCTAssertTrue(layer.needsDisplay(), what)
            }
            redraws("inactive window") { window.key = false; window.resignKey() }
            XCTAssertEqual(try drawn(grid, at: empty), inactive, "table in an inactive window")
            redraws("active window") { window.key = true; window.becomeKey() }
            redraws("focus elsewhere") { window.makeFirstResponder(nil) }
            XCTAssertEqual(try drawn(grid, at: empty), inactive, "table without the focus")
            redraws("focus") { window.makeFirstResponder(tv) }

            var s = AppSettings()
            s.colors.dark.editorBackground = HexColor(rgb: 0x101010)
            let before = try rgb(tv.selectionColor)
            redraws("another scheme") { editor.apply(settings: s) }
            if appearance == .darkAqua { XCTAssertNotEqual(try rgb(tv.selectionColor), before) }
            XCTAssertEqual(try drawn(grid, at: empty), try rgb(tv.selectionColor), "table with another scheme")

            enter(after: "c")
            let cell = try XCTUnwrap(cellEditor)
            cell.setSelectedRange(NSRange(location: 0, length: 1))
            // Left of the letter there is only its background.
            let corner = NSPoint(x: 0, y: 1)
            XCTAssertEqual(try drawn(cell, at: corner), try rgb(tv.selectionColor), "text in a cell")
            window.key = false
            window.resignKey()
            XCTAssertEqual(try drawn(cell, at: corner), inactive, "text in a cell of an inactive window")
            window.key = true
            window.becomeKey()
            editor.apply(settings: AppSettings())
            XCTAssertEqual(try drawn(cell, at: corner), try rgb(tv.selectionColor), "text in a cell with another scheme")
        }
    }

    /// The color panel of the settings window sends its colors to the text with the focus too.
    func testPanelDoesNotColorTheCell() throws {
        try open(Self.text)
        enter(after: "c")
        let cell = try XCTUnwrap(cellEditor)
        for length in [0, cell.string.utf16.count] {
            cell.setSelectedRange(NSRange(location: 0, length: length))
            let before = NSAttributedString(attributedString: cell.attributedString()), typing = cell.typingAttributes[.foregroundColor] as? NSColor
            NSColorPanel.shared.color = .red
            NSApp.sendAction(#selector(NSTextView.changeColor(_:)), to: cell, from: NSColorPanel.shared)
            XCTAssertEqual(cell.attributedString(), before)
            XCTAssertEqual(cell.typingAttributes[.foregroundColor] as? NSColor, typing)
        }
        XCTAssertEqual(tv.string, Self.text)
        XCTAssertFalse(doc.undoManager.canUndo)
    }
}

/// Keys, commands, selections.
final class TableCommandTests: TableTestCase {
    // MARK: Keys

    private let down = #selector(NSResponder.moveDown(_:)), up = #selector(NSResponder.moveUp(_:))
    private let left = #selector(NSResponder.moveLeft(_:)), right = #selector(NSResponder.moveRight(_:))
    private let tab = #selector(NSResponder.insertTab(_:)), backtab = #selector(NSResponder.insertBacktab(_:))
    private let enter = #selector(NSResponder.insertNewline(_:)), escape = #selector(NSResponder.cancelOperation(_:))

    /// Presses the keys one by one and tells the cell after each, "-" outside of the table.
    private func path(_ keys: [Selector]) throws -> String {
        try keys.map { try key($0); return tv.tableCell.map { "\($0.index)" } ?? "-" }.joined(separator: " ")
    }

    // 45, AC-T8, FR-T6: all with the keyboard.
    func testKeys() throws {
        try open(Self.text, caret: 4)
        XCTAssertEqual(try path([down, right, right, right, right, down, up, up, up]), "0 0 1 1 2 4 2 0 -")
        XCTAssertEqual(tv.selectedRange().location, 4)
        XCTAssertEqual(try path([right, tab, tab, tab, tab, tab]), "0 1 2 3 4 5")
        XCTAssertEqual(try path([backtab, enter]), "4 -")
        XCTAssertEqual(tv.selectedRange().location, NSMaxRange(range("| f |")) + 1)
        XCTAssertEqual(try path([left, left, left, up]), "5 5 4 2")
        XCTAssertEqual(try path([enter, escape]), "4 -")
        XCTAssertEqual(try path([up, escape]), "4 -")
        XCTAssertEqual(tv.string, Self.text)
        XCTAssertFalse(doc.isDirty)
        for selector in [#selector(NSResponder.moveToBeginningOfDocument(_:)), #selector(NSResponder.moveToEndOfDocument(_:))] {
            enter(after: "| c")
            XCTAssertEqual(try path([selector]), "-")
        }
    }

    // 45, AC-T8: missing cells are all at one place of the text, and the keys go through each of them.
    func testKeysInMissingCells() throws {
        let text = "| a | b | c | d |\n|---|---|---|---|\n| 1 |\n| 2 | 3 | 4 | 5 |"
        for (there, back) in [(tab, backtab), (right, left)] {
            try open(text)
            enter(after: "| 1")
            for (selector, cells) in [(there, [5, 6, 7, 8]), (back, [7, 6, 5, 4])] {
                for i in cells {
                    try key(selector)
                    // From the start of a text to its end and on.
                    if tv.tableCell?.index != i { try key(selector) }
                    XCTAssertEqual(tv.tableCell?.index, i)
                    XCTAssertEqual(grid?.active?.cell, i)
                    XCTAssertEqual(cellEditor?.accessibilityLabel(), TableGridView.name(row: i / 4, column: i % 4))
                    XCTAssertEqual(cellEditor.map { tv.convert($0.bounds, from: $0).midX }.map { x in grid!.cell(at: grid!.convert(NSPoint(x: x, y: tv.convert(grid!.rect(of: i), from: grid!).midY), from: tv)) }, i)
                }
            }
            try key(tab)
            try key(tab)
            try write("x")
            XCTAssertEqual(tv.string, text.replacingOccurrences(of: "| 1 |", with: "| 1 |  | x |"))
        }
    }

    // 45: ↑ and ↓ go by the lines of the cell first.
    func testArrowsInALongCell() throws {
        let long = String(repeating: "word ", count: 60) + "last"
        try open("one\n\n| a | b |\n|---|---|\n| c | \(long) |\n| e | f |\n", caret: 0)
        enter(after: "last")
        let cell = try XCTUnwrap(cellEditor), lines = Int((cell.frame.height / cell.caretRect(at: cell.place.location).height).rounded())
        XCTAssertGreaterThan(lines, 3)
        for _ in 1..<lines { try key(up); XCTAssertEqual(tv.tableCell?.index, 3) }
        XCTAssertEqual(try path([up, down]), "1 3")
        for _ in 1..<lines { try key(down); XCTAssertEqual(tv.tableCell?.index, 3) }
        XCTAssertEqual(try path([down]), "5")
    }

    // AC-T3: Tab in the last cell adds a row of the same style, with the breaks of the file.
    func testTabAddsARow() throws {
        try open(Self.text)
        enter(after: "| f")
        try key(tab)
        XCTAssertEqual(tv.tableCell?.index, 6)
        try write("z")
        XCTAssertEqual(tv.string, Self.text.replacingOccurrences(of: "| f |", with: "| f |\n| z |  |"))
        while doc.undoManager.canUndo { undo() }
        XCTAssertEqual(tv.string, Self.text)
        try open("a | b\r\n--- | ---\r\nc | d")
        enter(after: "| d")
        try key(tab)
        XCTAssertNotNil(cellEditor)
        try write("z")
        XCTAssertTrue(tv.string.hasPrefix("a | b\r\n--- | ---\r\nc | d\r\n"), tv.string)
        XCTAssertFalse(tv.string.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        XCTAssertEqual(grid?.grid.cells.count, 6)
    }

    // FR-T5: ⇧Enter, a line break inside of a cell.
    func testShiftEnter() throws {
        try open(Self.text)
        enter(after: "| c")
        try key(enter, .shift)
        try write("x")
        XCTAssertTrue(tv.string.contains("| c<br>x | d |"))
        select(0)
        XCTAssertEqual(grid?.shownText(of: 2), "c\nx")
    }

    // 47, FR-T6: at the end of the file the way out adds an empty line, and the first word under a table is a paragraph.
    func testWayOutAtTheEndOfTheFile() throws {
        for (name, selector) in [("Enter", enter), ("Esc", escape), ("↓", down), ("→", right)] {
            try open("one\n\n" + Self.table)
            enter(after: "| f")
            try key(selector)
            XCTAssertEqual(tv.string, "one\n\n" + Self.table + "\n", name)
            XCTAssertTrue(window.firstResponder === tv)
            try write("word")
            XCTAssertEqual(marked, "one\n\n" + Self.table + "\n\nword¦", name)
            XCTAssertEqual(grid?.grid.rows, 3)
        }
    }

    // 47: a pasted text that starts with spaces is no row either.
    func testPasteRightUnderATable() throws {
        for (pasted, after) in [(" w", "\n w\n"), ("\tw", "\n\tw\n"), ("w\n  v", "\nw\n  v\n"), (" ", " "), ("\n w", "\n w")] {
            try open(Self.table + "\n\nend")
            select(NSMaxRange(range("| f |")) + 1)
            tv.pasteboard = NSPasteboard.withUniqueName()
            tv.pasteboard.setString(pasted, forType: .string)
            grouped { tv.paste(nil) }
            settle()
            XCTAssertEqual(tv.string, Self.table + "\n" + after + "\nend", pasted.debugDescription)
            XCTAssertEqual(grid?.grid.rows, 3, pasted.debugDescription)
            undo()
            XCTAssertEqual(tv.string, Self.table + "\n\nend", pasted.debugDescription)
        }
    }

    func testTextRightUnderATable() throws {
        try open(Self.table + "\n\nend")
        select(NSMaxRange(range("| f |")) + 1)
        XCTAssertEqual(tv.string, Self.table + "\n\nend", "nothing without typing")
        try write("w")
        XCTAssertEqual(marked, Self.table + "\n\nw¦\n\nend")
        undo()
        XCTAssertEqual(tv.string, Self.table + "\n\nend", "one step")
        XCTAssertEqual(grid?.grid.rows, 3)
        try compose("に")
        try write("日")
        XCTAssertEqual(tv.string, Self.table + "\n\n日\n\nend", "an input method")
        XCTAssertEqual(grid?.grid.rows, 3)
        // Where text follows a blank line the parser ends the table anyway.
        try open(Self.table + "\n\n\nend")
        select(NSMaxRange(range("| f |")) + 1)
        try write("w")
        XCTAssertEqual(tv.string, Self.table + "\n\nw\n\nend")
    }

    // The order of the keys: an input method, the list of words, the cell.
    @MainActor func testListOfWordsTakesItsKeysFirst() throws {
        try open("word work\n\n| wo | b |\n|---|---|\n| c | d |\n")
        window.orderFront(nil)
        enter(after: "| wo")
        let cell = try XCTUnwrap(cellEditor), completion = CompletionController.shared
        cell.complete(nil)
        XCTAssertTrue(completion.isOpen(for: tv))
        try key(enter)
        XCTAssertFalse(completion.isOpen(for: tv))
        XCTAssertEqual(marked, "word work\n\n| work¦ | b |\n|---|---|\n| c | d |\n", "the word is put in, and Enter does not go down")
        XCTAssertNotNil(cellEditor)
        try key(enter)
        XCTAssertEqual(tv.tableCell?.index, 2)
        enter(after: "| work")
        try key(#selector(NSResponder.deleteBackward(_:)))
        try XCTUnwrap(cellEditor).complete(nil)
        XCTAssertTrue(completion.isOpen(for: tv))
        try key(escape)
        XCTAssertFalse(completion.isOpen(for: tv))
        XCTAssertEqual(tv.tableCell?.index, 0, "Esc closes the list only")
        // The unfinished text of an input method has its own Enter.
        try compose("にほ")
        grouped { cell.doCommand(by: enter) }
        settle()
        XCTAssertEqual(tv.tableCell?.index ?? cellEditor.map { _ in 0 }, 0)
    }

    // MARK: Commands

    private func menuItems(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { $0.submenu.map(menuItems) ?? [$0] } }

    // 48: every item of the Edit menu, with a selection and without, with the focus in the cell and in a search field.
    @MainActor func testEditMenuDoesNotTouchTheTextAround() throws {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        // Valid for every transformation: an error would be a real sheet, and those take seconds on a busy machine.
        let text = Self.text.replacingOccurrences(of: "| c |", with: "| eHx5 |")
        let refused: Set<String> = ["moveLineUp:", "moveLineDown:", "indentLines:", "outdentLines:", "formatJSON:", "compactJSON:", "validateJSON:", "fixTextEncoding:"]
        let needSelection: Set<String> = ["duplicateLine:", "makeUpperCase:", "makeLowerCase:", "makeTitleCase:", "invertCase:", "transformText:"]
        try open(text)
        for selected in [false, true] {
            for inField in [false, true] {
                for item in menuItems(MenuBuilder.editMenu()) {
                    guard let action = item.action, tv.responds(to: action) else { continue }
                    let name = NSStringFromSelector(action), what = "\(name), selected: \(selected), in a field: \(inField)"
                    if ["undo:", "redo:", "toggleAutoCompletion:", "toggleHTMLTagClosing:"].contains(name) || name.hasPrefix("toggle") { continue }
                    try open(text)
                    tv.pasteboard = NSPasteboard.withUniqueName()
                    tv.pasteboard.setString("p", forType: .string)
                    enter(after: "| eHx5")
                    if selected { select(range("eHx5").location, 4) }
                    if inField {
                        editor.scrollView.addSubview(field)
                        window.makeFirstResponder(field)
                    }
                    let allowed = tv.validateMenuItem(item)
                    if refused.contains(name) || needSelection.contains(name) && !selected { XCTAssertFalse(allowed, what) }
                    if needSelection.contains(name), selected { XCTAssertTrue(allowed, what) }
                    grouped { _ = tv.perform(action, with: item) }
                    settle()
                    try await0()
                    if refused.contains(name) || !allowed { XCTAssertEqual(tv.string, text, what) }
                    // Outside of the cell nothing has changed.
                    XCTAssertTrue(tv.string.hasPrefix("one\n\n| a | b |\n|---|---|\n|"), "\(what): \(tv.string)")
                    XCTAssertTrue(tv.string.hasSuffix("| d |\n| e | f |\n\nend\n") || name == "deleteLine:" && tv.string.hasSuffix("|\n| e | f |\n\nend\n"), "\(what): \(tv.string)")
                    XCTAssertNotNil(grid, what)
                    CompletionController.shared.close()
                }
            }
        }
    }

    /// The commands that work in the background are done.
    private func await0() throws {
        for _ in 0..<5 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        settle()
    }

    @MainActor func testCommandsWithASelection() throws {
        for (action, after) in [(#selector(ZTextView.duplicateLine(_:)), "x\\|y‹x\\|y›"), (#selector(ZTextView.makeUpperCase(_:)), "‹X\\|Y›")] {
            try openMarked("| a | b |\n|---|---|\n| ‹x\\|y› | d |")
            grouped { NSApp.sendAction(action, to: nil, from: nil); _ = window.firstResponder?.tryToPerform(action, with: nil) }
            settle()
            XCTAssertEqual(marked, "| a | b |\n|---|---|\n| \(after) | d |")
            undo()
            XCTAssertEqual(marked, "| a | b |\n|---|---|\n| ‹x\\|y› | d |")
        }
        // The result of a transformation gets its backslashes.
        try openMarked("| a | b |\n|---|---|\n| ‹eHx5› | d |")
        let done = expectation(description: "transformed")
        let task = tv.transformSelection(.decodeBase64, runner: .shared(for: doc))
        Task { await task.value; done.fulfill() }
        doc.undoManager.groupsByEvent = true
        wait(for: [done], timeout: 5)
        settle()
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| ‹x\\|y› | d |")
    }

    // The result goes to where the command was started, not to where the cursor is by then.
    @MainActor func testResultOfATransformationGoesWhereItWasStarted() throws {
        func table(_ cell: String, _ text: String = "eHx5") -> String { "| a | b |\n|---|---|\n| \(cell) | d |\n\n\(text)" }
        func transform(movingTo place: Int) throws {
            let done = expectation(description: "transformed")
            let task = tv.transformSelection(.decodeBase64, runner: .shared(for: doc))
            select(place)
            Task { await task.value; done.fulfill() }
            doc.undoManager.groupsByEvent = true
            wait(for: [done], timeout: 5)
            settle()
        }
        for place in ["| d", "eHx5\n"] { // another cell; the text under the table
            let start = "| a | b |\n|---|---|\n| ‹eHx5› | d |\n\neHx5\n"
            try openMarked(start)
            try transform(movingTo: place == "| d" ? NSMaxRange(range("| d")) : tv.text.length)
            XCTAssertEqual(marked, table("‹x\\|y›") + "\n", place)
            XCTAssertEqual(grid?.grid.cells.count, 4, place)
            XCTAssertNotNil(cellEditor, place)
            undo()
            XCTAssertEqual(tv.string, table("eHx5") + "\n", place)
        }
        try openMarked(table("c", "‹eHx5›"))
        try transform(movingTo: NSMaxRange(range("| d")))
        XCTAssertEqual(marked, table("c", "‹x|y›"), "from the text to a cell")
        XCTAssertNil(tv.tableCell)
        // Edited meanwhile: nothing is applied.
        var messages: [String] = []
        try openMarked(table("‹eHx5›"))
        let done = expectation(description: "refused")
        let task = tv.transformSelection(.decodeBase64, runner: TextCommandRunner(document: doc) { messages.append($1) })
        // At once: the result comes as soon as the run loop turns.
        tv.setSelectedRange(NSRange(location: NSMaxRange(range("| d")), length: 0))
        grouped { tv.insertText("1", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        Task { await task.value; done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(tv.string, table("eHx5").replacingOccurrences(of: "| d", with: "| d1"))
        XCTAssertEqual(messages.count, 1)
    }

    // 49, 50, AC-T4: each action is one step, from the cell with the cursor.
    func testRowsAndColumns() throws {
        let table = "| a | b |\n|---|---|\n| c | d |"
        for (command, after) in [
            ("table-row-above", "| a | b |\n|---|---|\n|  |  |\n| c | d |"), ("table-row-below", "| a | b |\n|---|---|\n| c | d |\n|  |  |"),
            ("table-column-left", "|  | a | b |\n| --- |---|---|\n|  | c | d |"), ("table-column-right", "| a |  | b |\n|---| --- |---|\n| c |  | d |"),
            ("table-delete-row", "| a | b |\n|---|---|"), ("table-delete-column", "| b |\n|---|\n| d |"), ("table-align-center", "| a | b |\n|:-:|---|\n| c | d |"),
        ] {
            try open("one\n\n\(table)\n\nend")
            enter(after: "| c")
            run(command)
            XCTAssertEqual(tv.string, "one\n\n\(after)\n\nend", command)
            XCTAssertNotNil(cellEditor, command)
            XCTAssertNotNil(grid, command)
            undo()
            XCTAssertEqual(tv.string, "one\n\n\(table)\n\nend", command)
            XCTAssertFalse(doc.undoManager.canUndo, "\(command): one step")
        }
        try open("one\n\n\(table)\n\nend")
        enter(after: "| a")
        for command in ["table-delete-row", "table-row-above"] {
            run(command)
            XCTAssertEqual(tv.string, "one\n\n\(table)\n\nend", "50, \(command)")
        }
        XCTAssertFalse(tv.validateMenuItem(NSMenuItem(title: "", action: #selector(ZTextView.deleteLine(_:)), keyEquivalent: "")))
        run("table-delete-column")
        run("table-delete-column")
        XCTAssertFalse(tv.string.contains("|"), "50: \(tv.string)")
        try open("one\n\n\(table)\n\nend")
        enter(after: "| d")
        XCTAssertTrue(try XCTUnwrap(window.firstResponder).tryToPerform(#selector(ZTextView.deleteLine(_:)), with: nil))
        settle()
        XCTAssertEqual(tv.string, "one\n\n| a | b |\n|---|---|\n\nend", "⇧⌘K")
    }

    // MARK: Columns from any cell of a short row

    private static let wide = "| a | b | c | d |\n|---|---|---|---|\n"
    /// The same row of one cell in three styles. In the last one the text ends where the missing cells are.
    private static let shortRows = ["| 1 |", "1 |", "1"]

    /// Puts the cursor into the cell of the second row, with Tab or with the mouse.
    private func enterShortRow(column: Int, byMouse: Bool) throws {
        if byMouse {
            try click(middle(4 + column))
        } else {
            enter(after: "1")
            for _ in 0..<column { try key(tab) }
        }
        XCTAssertEqual(tv.tableCell?.index, 4 + column)
        XCTAssertFalse(doc.isDirty)
        doc.undoManager.removeAllActions() // the keys of the tests leave empty groups
    }

    /// The lines of the wide table after the command in a cell of its short row.
    private func wide(_ command: String, _ row: String, column: Int) -> String {
        var names = ["a", "b", "c", "d"], dashes = Array(repeating: "---", count: 4), row = row
        switch command {
        case "table-column-left", "table-column-right":
            let at = command.hasSuffix("left") ? column : column + 1
            names.insert("", at: at)
            dashes.insert(" --- ", at: at)
            if at == 0 { row = row.hasSuffix("|") ? "|  | 1 |" : "|  | 1" }
        case "table-delete-column":
            names.remove(at: column)
            dashes.remove(at: column)
            if column == 0 { row = "|  |" }
        default:
            dashes[column] = ["table-align-left": ":--", "table-align-center": ":-:", "table-align-right": "--:"][command]!
        }
        return "| " + names.joined(separator: " | ") + " |\n|" + dashes.joined(separator: "|") + "|\n" + row
    }

    // Missing cells are all at one place of the text: the command works in the one with the cursor.
    func testColumnsFromMissingCells() throws {
        for row in Self.shortRows {
            let text = Self.wide + row + "\n\nend"
            for byMouse in [false, true] {
                for column in 0..<4 {
                    for (command, next) in [("table-column-left", column), ("table-column-right", column + 1), ("table-delete-column", min(column, 2)),
                                            ("table-align-left", column), ("table-align-center", column), ("table-align-right", column)] {
                        let what = "\(command), \(row), column \(column), mouse: \(byMouse)"
                        try open(text)
                        try enterShortRow(column: column, byMouse: byMouse)
                        run(command)
                        XCTAssertEqual(tv.string, wide(command, row, column: column) + "\n\nend", what)
                        XCTAssertEqual(tv.tableCell.map { [$0.row, $0.column] }, [1, next], what)
                        XCTAssertEqual(grid?.active?.cell, tv.tableCell?.index, what)
                        XCTAssertNotNil(cellEditor, what)
                        undo()
                        XCTAssertEqual(tv.string, text, what)
                        XCTAssertFalse(doc.undoManager.canUndo, "\(what): one step")
                    }
                }
            }
        }
    }

    // The next command works in the cell the last one left the cursor in.
    func testColumnCommandsOneAfterAnother() throws {
        for row in Self.shortRows {
            for (command, column, header) in [("table-delete-column", 3, "| a | b |"), ("table-column-right", 2, "| a | b | c |  |  | d |"),
                                              ("table-column-left", 2, "| a | b |  |  | c | d |")] {
                try open(Self.wide + row + "\n\nend")
                try enterShortRow(column: column, byMouse: false)
                run(command)
                run(command)
                XCTAssertTrue(tv.string.hasPrefix(header + "\n"), "\(command), \(row): \(tv.string)")
                XCTAssertTrue(tv.string.hasSuffix("|\n\(row)\n\nend"), "\(command), \(row): \(tv.string)")
                undo()
                undo()
                XCTAssertEqual(tv.string, Self.wide + row + "\n\nend")
            }
            // Rows keep the column.
            try open(Self.wide + row + "\n2 |\n\nend")
            try enterShortRow(column: 2, byMouse: false)
            run("table-delete-row")
            XCTAssertEqual(tv.string, Self.wide + "2 |\n\nend")
            XCTAssertEqual(tv.tableCell?.index, 6, row)
            run("table-column-left")
            XCTAssertTrue(tv.string.hasPrefix("| a | b |  | c | d |\n"), tv.string)
        }
    }

    // Until the next layer there is no grid, and nobody knows the cell: another column is not touched.
    func testSecondColumnCommandBeforeTheNextLayer() throws {
        for row in Self.shortRows {
            for column in 0..<4 {
                for command in ["table-delete-column", "table-column-right", "table-align-center"] {
                    let what = "\(command), \(row), column \(column)"
                    try open(Self.wide + row + "\n\nend")
                    try enterShortRow(column: column, byMouse: false)
                    run("test-slow:300")
                    run(command)
                    XCTAssertEqual(try state()["formatted"] as? Bool, false, what)
                    let once = tv.string, first = tv.selectedRange()
                    XCTAssertEqual(once, wide(command, row, column: column) + "\n\nend", what)
                    run(command)
                    if tv.string != once {
                        // The cell was the only one at this place.
                        XCTAssertEqual(column, 0, what)
                        XCTAssertNotEqual(command, "table-column-right", what)
                    }
                    if tv.string == once { XCTAssertEqual(tv.selectedRange(), first, what) }
                    try until { $0["formatted"] as? Bool == true }
                    if tv.string == once {
                        let next = command == "table-column-right" ? column + 1 : command == "table-delete-column" ? min(column, 2) : column
                        XCTAssertEqual(tv.tableCell.map { [$0.row, $0.column] }, [1, next], "\(what): the cell is kept for the next layer")
                    }
                    run("test-slow:0")
                }
            }
        }
    }

    // In the source there are only the cells of the text.
    func testColumnsInTheSource() throws {
        for show in ["mode-source", "mode-split", "table-source"] {
            for row in Self.shortRows {
                let text = Self.wide + row + "\n\nend"
                for command in ["table-column-left", "table-column-right", "table-delete-column", "table-align-center"] {
                    try open(text)
                    if show != "table-source" { run(show) }
                    select(NSMaxRange(range("1")))
                    if show == "table-source" { run(show) }
                    XCTAssertNil(tv.tableCell)
                    run(command)
                    XCTAssertEqual(tv.string, wide(command, row, column: 0) + "\n\nend", "\(show), \(command), \(row)")
                    guard row.hasSuffix("|") else { continue }
                    try open(text)
                    if show != "table-source" { run(show) }
                    select(NSMaxRange(range(row)))
                    if show == "table-source" { run(show) }
                    run(command)
                    XCTAssertEqual(tv.string, text, "\(show), \(command), \(row): after the last `|`")
                }
            }
        }
    }

    // MARK: The source

    // 51, FR-T2, FR-T10: the source of this table only, until the cursor leaves it.
    func testShowSource() throws {
        try open(Self.text + "\n" + Self.table.uppercased())
        enter(after: "| c")
        run("table-source")
        XCTAssertTrue(shownText.contains("|---|---|\n| c | d |"), shownText)
        XCTAssertEqual(tv.subviews.compactMap { $0 as? TableGridView }.filter { !$0.isHidden }.count, 1)
        XCTAssertTrue(window.firstResponder === tv)
        select(0)
        XCTAssertFalse(shownText.contains("| c |"))
    }

    // AC-T6: a table corrected by hand becomes a grid when the cursor leaves.
    func testCorrectedTable() throws {
        try open("one\n\n| a | b |\n|---|\n| c | d |\n\nend")
        XCTAssertNil(grid)
        select(NSMaxRange(range("|---|")))
        try write("---|")
        XCTAssertNil(grid, "the cursor is still in it")
        select(0)
        XCTAssertNotNil(grid)
    }

    // 53: a match, a block and several cursors show the source.
    func testMatchAndBlockShowTheSource() throws {
        try open(Self.text)
        tv.selectMatch(NSRange(location: range("| d").location + 2, length: 1))
        settle()
        XCTAssertNil(grid)
        XCTAssertTrue(shownText.contains("| c | d |"))
        select(0)
        XCTAssertNotNil(grid)
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 0, headLine: 4, headColumn: 2))
        settle()
        XCTAssertNil(grid)
        select(0)
        XCTAssertNotNil(grid)
        tv.addCaret(at: range("| c").location + 2)
        settle()
        XCTAssertNil(grid)
        select(0)
        try click(middle(2), flags: .command)
        XCTAssertNil(grid, "⌘-click")
        XCTAssertTrue(window.firstResponder === tv)
        select(0)
        XCTAssertNotNil(grid)
        try click(middle(2), flags: .option)
        XCTAssertNil(grid, "⌥-click")
        select(0)
        XCTAssertNotNil(grid)
    }

    // 55, FR-W22: a selection from the text takes the table whole.
    func testSelectionTakesTheTable() throws {
        try open(Self.text, caret: 0)
        let cell = try middle(3)
        drag([point(1), NSPoint(x: 30, y: cell.y - 20), cell])
        let selection = tv.selectedRange(), table = range(Self.table)
        XCTAssertEqual(NSMaxRange(selection), NSMaxRange(table), marked)
        XCTAssertEqual(try XCTUnwrap(grid).isTaken, true)
        XCTAssertTrue(window.firstResponder === tv)
        tv.pasteboard = NSPasteboard.withUniqueName()
        tv.copy(nil)
        XCTAssertEqual(tv.pasteboard.string(forType: .string)?.hasSuffix(Self.table), true)
        select(table.location - 1)
        try key(#selector(NSResponder.moveDownAndModifySelection(_:)))
        try key(#selector(NSResponder.moveDownAndModifySelection(_:)))
        XCTAssertTrue(tv.selectedRange().contains(table), marked)
        select(table.location, table.length)
        XCTAssertNotNil(grid)
        try key(#selector(NSResponder.deleteBackward(_:)))
        XCTAssertEqual(tv.string, "one\n\n\n\nend\n")
        XCTAssertNil(grid)
        undo()
        XCTAssertEqual(tv.string, Self.text)
    }

    /// The mouse in a cell selects in this cell only.
    func testDragStaysInTheCell() throws {
        try open("| word | b |\n|---|---|\n| c | d |\n", caret: 0)
        let grid = try XCTUnwrap(grid), r = tv.convert(grid.textRect(of: 0), from: grid)
        let from = NSPoint(x: r.minX + 1, y: r.midY), to = try middle(3)
        try click(from)
        let cell = try XCTUnwrap(cellEditor)
        window.events = [mouse(.leftMouseDragged, to), mouse(.leftMouseUp, to)]
        cell.mouseDown(with: mouse(.leftMouseDown, from))
        settle()
        XCTAssertEqual(marked, "| ‹word› | b |\n|---|---|\n| c | d |\n")
        XCTAssertNotNil(cellEditor)
    }

    // 57: without the plugin the cursor is at the same place of the source.
    func testPluginIsDisabledInACell() throws {
        try open(Self.text)
        enter(after: "| c")
        try write("x")
        try compose("に")
        grouped { runtime.disable(id) }
        settle()
        XCTAssertEqual(tv.string, Self.text.replacingOccurrences(of: "| c ", with: "| cxに "))
        XCTAssertTrue(window.firstResponder === tv)
        XCTAssertNil(grid)
        XCTAssertEqual(shownText, tv.string)
        XCTAssertEqual(tv.selectedRange().location, NSMaxRange(range("cxに")))
        while doc.undoManager.canUndo { undo() }
        XCTAssertEqual(tv.string, Self.text)
    }

    /// Plugins and the menu ask for the lines around: not in a cell.
    func testListCommandsAreRefused() throws {
        try open(Self.text)
        enter(after: "| c")
        for command: ListCommand in [.toggle(.bulleted), .toggle(.numbered), .toggle(.checklist), .toggleDone] {
            tv.performListCommand(command)
            doc.pluginRunListCommand(command, target: range("| c"))
            XCTAssertEqual(tv.string, Self.text)
        }
    }

    // 59: what VoiceOver reads.
    func testAccessibility() throws {
        try open(Self.text)
        let grid = try XCTUnwrap(grid), children = try XCTUnwrap(grid.accessibilityChildren())
        XCTAssertEqual(children.count, 6)
        let cell = try XCTUnwrap(children[3] as? NSAccessibilityElement)
        XCTAssertEqual(cell.accessibilityLabel(), TableGridView.name(row: 1, column: 1))
        XCTAssertEqual(cell.accessibilityValue() as? String, "d")
        XCTAssertTrue(cell.accessibilityPerformPress())
        settle()
        XCTAssertEqual(cellEditor?.accessibilityLabel(), TableGridView.name(row: 1, column: 1))
        XCTAssertTrue(grid.accessibilityChildren()?[3] as AnyObject === cellEditor)
    }
}

/// Snippets with the cursor in a cell: a cell is one line.
@MainActor
final class TableSnippetTests: TableTestCase {
    private func openCell(_ language: String) throws {
        try openMarked("| a¦ | b |\n|---|---|\n|  | d |\n\nend\n")
        doc.languageOverride = .language(language)
        settle()
        select(NSMaxRange(range("|---|---|\n| ")))
        XCTAssertNotNil(cellEditor, "the cell has the focus")
    }

    override func tearDown() {
        MainActor.assumeIsolated { CompletionController.shared.close() }
        super.tearDown()
    }

    private var shape: [Int] { grid.map { [$0.grid.rows, $0.grid.columns] } ?? [] }
    private var selected: String { tv.text.substring(with: tv.selectedRange()) }

    func testNoSnippetOfSeveralLinesInACell() throws {
        for (language, trigger) in [("python", "if"), ("sql", "select"), ("go", "iferr")] {
            for selector in [#selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:))] {
                try openCell(language)
                try write(trigger)
                XCTAssertEqual(CompletionController.shared.snippetRows, [], trigger)
                try key(selector)
                XCTAssertEqual(shape, [2, 2], trigger)
                XCTAssertTrue(tv.string.hasPrefix("| a | b |\n|---|---|\n| \(trigger)"), tv.string)
                XCTAssertNil(tv.snippet, trigger)
            }
        }
    }

    // IVZH-73: Tab goes through the fields before it goes to the next cell, Esc leaves them.
    func testASnippetOfOneLineInACellAndItsFields() throws {
        try openCell("sql")
        try write("join")
        XCTAssertEqual(CompletionController.shared.snippetRows.first, 0)
        try key(#selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(tv.string.contains("| join table_name on left_id = right_id | d |"), tv.string)
        XCTAssertEqual(selected, "table_name")
        try write("t")
        try key(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(selected, "left_id")
        try key(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(selected, "right_id")
        // To the end of the snippet, and then to the next cell.
        try key(#selector(NSResponder.insertTab(_:)))
        XCTAssertNil(tv.snippet)
        XCTAssertTrue(marked.contains("right_id¦ | d |"), marked)
        try key(#selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(marked.contains("| d¦ |"), marked)
        XCTAssertEqual(shape, [2, 2])
    }

    // IVZH-73: the list of completions takes Tab and Esc before the fields; Enter goes to the row below.
    func testTheListEscAndEnterWithTheFieldsOfASnippetInACell() throws {
        try openCell("sql")
        try write("join")
        try key(#selector(NSResponder.insertTab(_:)))
        try write("jo")
        // The word typed above and the snippet.
        XCTAssertEqual(CompletionController.shared.items, ["join", "join"])
        try key(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(CompletionController.shared.items, [])
        XCTAssertNotNil(tv.snippet)
        try key(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(tv.snippet)
        XCTAssertNotNil(cellEditor)

        try openCell("sql")
        try write("join")
        try key(#selector(NSResponder.insertTab(_:)))
        try key(#selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(marked.contains("right_id | d |\n\nend¦") || marked.contains("right_id | d |\n¦"), marked)
        try key(#selector(NSResponder.insertTab(_:)))
        XCTAssertNil(tv.snippet)
        XCTAssertEqual(shape, [2, 2])
    }

    func testAPipeInASnippetDoesNotSplitTheCell() throws {
        try openCell("sql")
        try write("x")
        CompletionController.shared.close()
        let typed = NSRange(location: tv.selectedRange().location - 1, length: 1)
        grouped { SnippetSession.insert(Snippet("x", "a |${1:b|c}| ${2:d}$0"), replacing: typed, typed: "x", in: tv) }
        settle()
        XCTAssertTrue(tv.string.contains("| a \\|b\\|c\\| d | d |"), tv.string)
        XCTAssertEqual(shape, [2, 2])
        XCTAssertEqual(selected, "b\\|c")
        try key(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(selected, "d")
        // One step of Undo takes all of it away. The Tab above made a step with nothing in it.
        undo()
        undo()
        XCTAssertTrue(tv.string.contains("| x | d |"), tv.string)
        redo()
        XCTAssertTrue(tv.string.contains("| a \\|b\\|c\\| d | d |"), tv.string)
    }
}

/// Cells with very long composed characters: the text of a cell is in pieces for TextKit, and stays what it was.
final class TableCellLongCharactersTests: TableTestCase {
    private static let chains: [(name: String, text: String)] = [
        ("virama", String(repeating: "\u{915}\u{94D}", count: 4_900)),
        ("flags", String(repeating: "\u{1F1E6}", count: 4_900)),
        ("accents", "a" + String(repeating: "\u{301}", count: 9_800)),
        ("jamo", String(repeating: "\u{1100}", count: 9_800)),
        ("joined emoji", String(repeating: "\u{1F468}\u{200D}", count: 3_200)),
        ("marks", String(repeating: "\u{94D}\u{200C}", count: 4_900)),
    ]

    private func table(_ value: String) -> String { "one\n\n| a | b |\n|---|---|\n| \(value) | d |\n\nend\n" }

    /// The longest stretch over which `.pieceInCell` stays the same.
    private func longestRun(_ text: NSAttributedString) -> Int {
        var longest = 0
        text.enumerateAttribute(.pieceInCell, in: NSRange(location: 0, length: text.length)) { _, r, _ in longest = max(longest, r.length) }
        return longest
    }

    private func hasPieces(_ text: NSAttributedString) -> Bool {
        longestRun(text) < text.length
    }

    func testTextOfTheGridAndOfTheEditorIsInPieces() throws {
        for c in Self.chains {
            let text = table(c.text)
            try open(text)
            let grid = try XCTUnwrap(grid, c.name)
            XCTAssertLessThanOrEqual(longestRun(grid.attributedText(of: 2)), 1_000, c.name)
            XCTAssertEqual(grid.attributedText(of: 2).string, c.text, c.name)
            enter(after: "| " + c.text)
            let editor = try XCTUnwrap(cellEditor, c.name)
            XCTAssertLessThanOrEqual(longestRun(editor.attributedString()), 1_000, c.name)
            XCTAssertEqual(Array(editor.string.utf16), Array(c.text.utf16), c.name)
            XCTAssertEqual(Array(tv.string.utf16), Array(text.utf16), c.name)
            XCTAssertFalse(doc.isDirty, c.name)
        }
    }

    /// Also when the row is long enough to be divided in its ordinary text.
    func testOtherCellsHaveNoPieces() throws {
        let words = String(repeating: "word ", count: 900), chain = String(repeating: "\u{915}\u{94D}", count: 600)
        try open("| a | b |\n|---|---|\n| \(words)| \(chain) |\n\nend\n")
        let grid = try XCTUnwrap(grid)
        for cell in 0..<3 { XCTAssertFalse(hasPieces(grid.attributedText(of: cell)), "cell \(cell)") }
        XCTAssertTrue(hasPieces(grid.attributedText(of: 3)))
    }

    func testTypingUndoAndRedoInsideAChain() throws {
        for c in Self.chains {
            let text = table(c.text)
            try open(text)
            enter(after: "| " + c.text)
            try write("xy")
            // Between two characters in the middle.
            let start = range(c.text).location
            let middle = start + (c.text as NSString).rangeOfComposedCharacterSequence(at: c.text.utf16.count / 2).location
            select(middle)
            try write("q")
            let typed = NSMutableString(string: c.text + "xy")
            typed.insert("q", at: middle - start)
            XCTAssertEqual(Array(tv.string.utf16), Array(table(typed as String).utf16), c.name)
            XCTAssertEqual(Array(try XCTUnwrap(cellEditor, c.name).string.utf16), Array((typed as String).utf16), c.name)
            var steps = 0
            while doc.undoManager.canUndo, steps < 10 { undo(); steps += 1 }
            XCTAssertEqual(Array(tv.string.utf16), Array(text.utf16), c.name)
            for _ in 0..<steps { redo() }
            XCTAssertEqual(Array(tv.string.utf16), Array(table(typed as String).utf16), c.name)
        }
    }

    func testCompositionInsideAChain() throws {
        for c in Self.chains {
            let text = table(c.text)
            try open(text)
            enter(after: "| " + c.text)
            let start = range(c.text).location
            let at = (c.text as NSString).rangeOfComposedCharacterSequence(at: c.text.utf16.count / 2).location
            select(start + at)
            try compose("に")
            try compose("にほ")
            XCTAssertEqual(Array(tv.string.utf16), Array(text.utf16), c.name)
            try write("日")
            let typed = NSMutableString(string: c.text)
            typed.insert("日", at: at)
            XCTAssertEqual(Array(tv.string.utf16), Array(table(typed as String).utf16), c.name)
            undo()
            XCTAssertEqual(Array(tv.string.utf16), Array(text.utf16), c.name)
        }
    }
}

/// Lines of a table so long for TextKit that it has them in pieces: every row is still a part of the grid.
final class TableLongLineTests: TableTestCase {
    private static let chains: [(name: String, unit: String)] = [("virama", "\u{915}\u{94D}"), ("flags", "\u{1F1E6}"), ("accents", "\u{301}")]

    private func chain(_ unit: String, units: Int) -> String { "x" + String(repeating: unit, count: units / unit.utf16.count) }

    /// `shownText` of every paragraph, also of the pieces after the first one of a line.
    private func allShownText() throws -> String {
        let tlm = try XCTUnwrap(tv.textLayoutManager), out = NSMutableString()
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { fragment in
            guard let p = fragment.textElement as? NSTextParagraph, let at = p.elementRange?.location else { return true }
            let start = tlm.offset(from: tlm.documentRange.location, to: at), look = (p as? ColoredParagraph)?.look
            for i in 0..<p.attributedString.length where start + i < self.tv.text.length {
                if look?.widgets.contains(where: { $0.at == i }) == true { out.append("▢") }
                else if look?.hidden.contains(where: { NSLocationInRange(i, $0) }) != true { out.append(self.tv.text.substring(with: NSRange(location: start + i, length: 1))) }
            }
            return true
        }
        return out as String
    }

    private func assertGrid(_ cells: [String], _ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let grid = try XCTUnwrap(grid, message, file: file, line: line)
        XCTAssertEqual((0..<cells.count).map { grid.shownText(of: $0).utf16.count }, cells.map(\.utf16.count), message, file: file, line: line)
        XCTAssertEqual(try allShownText(), "one\n\n▢\nend\n", message, file: file, line: line)
        // The hidden pieces take no room under the grid.
        let below = try XCTUnwrap(tv.caretRect(at: range("end").location), message, file: file, line: line).minY - tv.convert(grid.bounds, from: grid).maxY
        XCTAssertTrue((0..<30).contains(below), "\(message): \(below)", file: file, line: line)
    }

    func testLongHeaderAndLongRowKeepTheGrid() throws {
        for c in Self.chains {
            for units in [1_200, 9_000] {
                let long = chain(c.unit, units: units)
                let header = "one\n\n| \(long) | b |\n|---|---|\n| c | d |\n| e | f |\n\nend\n"
                try open(header)
                try assertGrid([long, "b", "c", "d", "e", "f"], "header, \(c.name), \(units)")
                XCTAssertEqual(Array(tv.string.utf16), Array(header.utf16), c.name)
                XCTAssertFalse(doc.isDirty, c.name)
                try open("one\n\n| a | b |\n|---|---|\n| \(long) | d |\n| e | f |\n\nend\n")
                try assertGrid(["a", "b", long, "d", "e", "f"], "row, \(c.name), \(units)")
            }
        }
    }

    func testHeaderGrowsAndShrinks() throws {
        for c in Self.chains {
            try open(Self.text)
            enter(after: "| a")
            let long = chain(c.unit, units: 1_200)
            grouped { cellEditor?.insertText(long, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            settle()
            try assertGrid(["a" + long, "b", "c", "d", "e", "f"], "grown, \(c.name)")
            undo()
            XCTAssertEqual(tv.string, Self.text, c.name)
            try assertGrid(["a", "b", "c", "d", "e", "f"], "shrunk, \(c.name)")
            redo()
            try assertGrid(["a" + long, "b", "c", "d", "e", "f"], "grown again, \(c.name)")
        }
    }

    /// The plugin makes no grid of such a row: the whole table is source.
    func testTooLongHeaderShowsTheWholeSource() throws {
        for c in Self.chains {
            let text = "one\n\n| \(chain(c.unit, units: 10_500)) | b |\n|---|---|\n| c | d |\n\nend\n"
            try open(text)
            XCTAssertNil(grid, c.name)
            XCTAssertEqual(Array(try allShownText().utf16), Array(text.utf16), c.name)
        }
    }

    func testSourceAndBackToTheGrid() throws {
        let long = chain("\u{915}\u{94D}", units: 1_200)
        let text = "one\n\n| \(long) | b |\n|---|---|\n| c | d |\n\nend\n"
        try open(text)
        try click(try middle(2), flags: .command)
        XCTAssertNil(grid)
        XCTAssertEqual(Array(try allShownText().utf16), Array(text.utf16))
        select(0)
        try assertGrid([long, "b", "c", "d"], "after the source")
    }

    func testArrowsAroundATableWithALongHeader() throws {
        let long = chain("\u{915}\u{94D}", units: 1_200)
        try open("one\n\n| \(long) | b |\n|---|---|\n| c | d |\n\nend\n", caret: 4)
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(cellEditor?.string, long, "into the header")
        // Its cell has many lines: down from the last one.
        select(NSMaxRange(range(long)))
        try key(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(cellEditor?.string, "c")
        try key(#selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(cellEditor?.string, long)
        select(NSMaxRange(range("| c")))
        try key(#selector(NSResponder.moveDown(_:)))
        XCTAssertNil(cellEditor)
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(tv.selectedRange().location, range("end").location)
    }
}
