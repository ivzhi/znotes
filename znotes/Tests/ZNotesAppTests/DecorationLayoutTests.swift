import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The room blocks take (`ZnLayout`): heights of rows, paddings, spaces and lines under the text.
final class DecorationLayoutTests: DecorationTestCase {
    private func block(_ r: NSRange, background: UInt32 = 0, bar: UInt32 = 0, _ change: (inout Decoration.Layout) -> Void) -> Decoration {
        var d = Decoration(.block, r), layout = Decoration.Layout()
        change(&layout)
        (d.background, d.bar, d.layout) = (background, bar, layout)
        return d
    }

    private let code = UInt32(ZN_COLOR_CODE_BG.rawValue), quote = UInt32(ZN_COLOR_QUOTE_BAR.rawValue)
    private var size: CGFloat { tv.font!.pointSize }
    private func row(_ line: Int, file: StaticString = #filePath, _ at: UInt = #line) throws -> DrawnRow {
        let start = editor.lineIndex.start(ofLine: line)
        return try XCTUnwrap(tv.drawnRows.first { $0.range.location == start && $0.range.length > 0 }, "line \(line)", file: file, line: at)
    }
    /// Lines from `first` to `last` with their breaks.
    private func lines(_ first: Int, _ last: Int) -> NSRange {
        let start = editor.lineIndex.start(ofLine: first), index = editor.lineIndex
        return NSRange(location: start, length: (last + 1 < index.lineCount ? index.start(ofLine: last + 1) : index.length) - start)
    }

    func testHeightsAndSpaces() throws {
        for size in [9.0, 13, 24] {
            var s = AppSettings()
            s.fontSize = size
            make("a\nb\n\n\nc\nd", settings: s)
            set([block(range("a")) { $0.lineHeight = 2 }, block(range("b")) { ($0.lineHeight, $0.spaceBefore) = (3, 1) },
                 block(lines(2, 2)) { $0.emptyHeight = 0.5 }, block(lines(3, 3)) { ($0.emptyHeight, $0.lineHeight) = (4, 5) }])
            XCTAssertEqual(try row(0).height, 2 * size, accuracy: 0.1)
            XCTAssertEqual(try row(1).minY - row(0).maxY, size, accuracy: 0.1, "\(size)")
            XCTAssertEqual(try row(1).height, 3 * size, accuracy: 0.1)
            XCTAssertEqual(try row(2).height, 0.5 * size, accuracy: 0.1)
            XCTAssertEqual(try row(3).height, 4 * size, accuracy: 0.1, "exactly, also when a row of text is higher")
            XCTAssertEqual(try row(4).minY, try row(3).maxY, accuracy: 0.1)
            // The numbers stand at their rows.
            let numbers = editor.ruler.visibleLines()
            XCTAssertEqual(numbers.map(\.line), Array(0...5))
            for n in numbers { XCTAssertEqual(n.row.minY, try row(n.line).minY, accuracy: 0.1) }
        }
    }

    /// All the lines of a paragraph stand the same, also one that begins with a small raised letter, with code or with an emoji.
    func testTheFirstLetterDoesNotMoveItsRow() throws {
        for size in [9.0, 13, 24] {
            var s = AppSettings()
            s.fontSize = size
            make("text word\nsup word\nword sup\ncode word\n😀 word\nword 😀\nsup", settings: s)
            func style(_ r: NSRange, _ styles: Decoration.Styles) -> Decoration {
                var d = Decoration(.style, r)
                d.styleFlags = styles.rawValue
                return d
            }
            set([block(NSRange(location: 0, length: editor.lineIndex.length)) { $0.lineHeight = 1.55 }]
                + (0...2).map { style(range("sup", $0), .superscript) } + [style(range("code"), .mono)])
            func look(_ line: Int) throws -> CGFloat { try XCTUnwrap(paragraph(at: editor.lineIndex.start(ofLine: line))?.look).lift }
            for line in 1...5 { XCTAssertEqual(try look(line), try look(0), "line \(line), size \(size)") }
        }
    }

    /// The row is not lower than its text, and the text is in its middle: ink at the same distance from both edges.
    func testTextIsInTheMiddleOfItsRow() throws {
        make("HHHH\nHHHH")
        set([block(range("HHHH")) { $0.lineHeight = 4 }, block(range("HHHH", 1)) { $0.lineHeight = 0.1 }])
        XCTAssertGreaterThan(try row(1).height, size)
        let first = try row(0), picture = Picture(tv), x = point(1, dx: 0).x
        let ink = stride(from: first.minY, to: first.maxY, by: 0.5).filter { y in
            stride(from: x - 6, to: x + 6, by: 0.5).contains { picture.color($0, y).brightnessComponent < 0.5 }
        }
        let above = try XCTUnwrap(ink.first) - first.minY, below = try first.maxY - XCTUnwrap(ink.last)
        XCTAssertEqual(above, below, accuracy: 3)
        // The match and the text move together.
        let font = try XCTUnwrap(tv.font)
        XCTAssertEqual(try XCTUnwrap(paragraph(at: 0)?.look).lift, (4 * size - font.ascender + font.descender) / 2, accuracy: 1)
    }

    func testPaddingsMoveTheTextAndAddUp() throws {
        make("x\nab\ny")
        let before = point(range("ab").location, dx: 0).x, plain = try row(1).minY
        set([block(range("ab"), bar: quote) { $0.padX = 1 }, block(range("ab"), background: code) { ($0.padX, $0.padY, $0.spaceBefore) = (0.5, 0.75, 0.25) }])
        XCTAssertEqual(point(range("ab").location, dx: 0).x, before + 3 + 1.5 * size, accuracy: 0.5)
        XCTAssertEqual(try row(1).minY, plain + size, accuracy: 0.5)
        XCTAssertEqual(try row(2).minY - row(1).maxY, 0.75 * size, accuracy: 0.5)
        // The background is around the text, the space is outside of it, and the bar is beside both.
        let picture = Picture(tv), line = try row(1), x = before + 3 + 1.25 * size
        let back = picture.color(tv.visibleRect.maxX - 1, line.maxY - 1)
        XCTAssertNotEqual(picture.color(x, line.minY - 0.6 * size), back)
        XCTAssertNotEqual(picture.color(x, line.maxY + 0.6 * size), back)
        XCTAssertEqual(picture.color(x, line.minY - 0.9 * size), back)
        XCTAssertNotEqual(picture.color(before + 1.5, line.minY - 0.9 * size), back)
    }

    /// A long line wraps before the right padding, and only its first and last rows are at the edges of the block.
    func testPaddingsOfAWrappedLine() throws {
        make(String(repeating: "word ", count: 60) + "\nx")
        set([block(range("word"), background: code) { _ in }])
        let free = tv.drawnRows.filter { $0.paragraph.location == 0 }
        set([block(lines(0, 0), background: code) { ($0.padX, $0.padY, $0.lineHeight) = (4, 1, 2) }])
        let rows = tv.drawnRows.filter { $0.paragraph.location == 0 }
        XCTAssertGreaterThan(rows.count, free.count)
        XCTAssertLessThan(rows.map(\.range.length).max()!, free.map(\.range.length).max()!)
        for (a, b) in zip(rows, rows.dropFirst()) { XCTAssertEqual(a.maxY, b.minY, accuracy: 0.1) }
        XCTAssertEqual(try row(1).minY - rows.last!.maxY, size, accuracy: 0.5)
    }

    /// The padding stands in place of a hidden first or last line, and goes while that line is shown.
    func testPaddingInPlaceOfHiddenLines() throws {
        make("a\n```\nb\n  ```\nc")
        let all = NSRange(location: 2, length: range("  ```").location + 5 - 2)
        let marks = [range("```"), range("```", 1)].map { Decoration(.hide, $0, reveal: .inside(all)) }
        set([block(all, background: code) { ($0.padY, $0.lineHeight, $0.emptyHeight) = (1, 2, 2) }] + marks)
        XCTAssertEqual(try row(2).minY - row(0).maxY, size, accuracy: 0.5)
        XCTAssertEqual(try row(4).minY - row(2).maxY, size, accuracy: 0.5)
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [0, 2, 4])
        select(range("b").location)
        XCTAssertEqual(try row(1).minY - row(0).maxY, 0, accuracy: 0.5)
        XCTAssertEqual(try row(1).height, 2 * size, accuracy: 0.1)
        XCTAssertEqual(try row(3).height, 2 * size, accuracy: 0.1)
        XCTAssertEqual(try row(4).minY - row(3).maxY, 0, accuracy: 0.5)
    }

    /// The empty row after the last break is under the padding.
    func testPaddingAtTheEndOfTheText() throws {
        make("a\nb\n")
        set([block(lines(1, 1), background: code) { $0.padY = 2 }])
        let last = try XCTUnwrap(tv.drawnRows.last)
        XCTAssertEqual(last.range.length, 0)
        XCTAssertEqual(last.minY - (try row(1).maxY), 2 * size, accuracy: 0.5)
        XCTAssertNil(last.look)
        select(4)
        type("c")
        XCTAssertEqual(try row(2).minY - row(1).maxY, 2 * size, accuracy: 0.5)
    }

    /// A line that has only marks has the height of an empty one, whether they are seen or not.
    func testALineWithOnlyMarks() throws {
        make("a\n> \nb")
        set([block(lines(1, 1)) { ($0.emptyHeight, $0.lineHeight) = (0.9, 3) }, Decoration(.hide, range("> "), reveal: .onItsLines)])
        XCTAssertEqual(try row(1).height, 0.9 * size, accuracy: 0.1)
        select(range("> ").location)
        XCTAssertFalse(isHidden(2))
        XCTAssertEqual(try row(1).height, 0.9 * size, accuracy: 0.1)
        // A widget is not nothing.
        set([block(lines(1, 1)) { ($0.emptyHeight, $0.lineHeight) = (0.9, 3) }, widget(.checkbox, range(">"))])
        XCTAssertEqual(try row(1).height, 3 * size, accuracy: 0.1)
    }

    func testLineUnderTheText() throws {
        make("a\nb")
        set([block(range("a")) { ($0.rule, $0.ruleGap, $0.ruleWidth, $0.padY) = (quote, 0.5, 2, 1) }])
        let a = try row(0), y = a.maxY + 1.5 * size
        XCTAssertEqual(try row(1).minY, y + 2, accuracy: 0.5)
        let picture = Picture(tv), x = tv.visibleRect.midX
        let ink = stride(from: a.maxY, to: y + 6, by: 0.5).filter { picture.color(x, $0) != picture.color(x, a.maxY) }
        XCTAssertEqual(try XCTUnwrap(ink.first), y.rounded(), accuracy: 0.6)
        XCTAssertEqual(CGFloat(ink.count) / 2, 2, accuracy: 0.5)
    }

    /// Two blocks one right after the other are two rectangles with round corners.
    func testNeighborsAreNotOneBlock() throws {
        make("a\nb")
        let layout = { (l: inout Decoration.Layout) in (l.padX, l.padY, l.cornerRadius) = (1, 1, 8) }
        set([block(range("a"), background: code, layout), block(range("b"), background: code, layout)])
        let a = try row(0), picture = Picture(tv), left = point(0, dx: 0).x - size
        let y = a.maxY + size
        XCTAssertNotEqual(picture.color(left + 20, y - 1), picture.color(left + 0.5, y - 1), "the corner below the first")
        XCTAssertNotEqual(picture.color(left + 20, y + 1.5), picture.color(left + 0.5, y + 1.5), "the corner above the second")
    }

    /// The selection fills the space between the blocks.
    func testSelectionHasNoGaps() throws {
        make("aaaa\nbbbb\ncccc")
        set([block(range("aaaa"), background: code) { ($0.padY, $0.padX) = (1, 1) }, block(range("bbbb")) { ($0.spaceBefore, $0.lineHeight) = (1, 2) },
             block(range("cccc"), bar: quote) { ($0.spaceBefore, $0.padX) = (2, 1) }])
        let x = point(range("cccc").location + 1).x
        window.key = true
        let before = Picture(tv)
        select(0, tv.text.length)
        let picture = Picture(tv)
        for y in stride(from: try row(0).minY + 1, to: try row(1).maxY, by: 1) {
            XCTAssertNotEqual(picture.color(x + 200, y), before.color(x + 200, y), "\(y)")
        }
        // The last line has no break: only its text is selected, and the space above it.
        for y in stride(from: try row(1).maxY, to: try row(2).minY + 2, by: 1) {
            XCTAssertNotEqual(picture.color(x, y), before.color(x, y), "\(y)")
        }
    }

    /// A match is as high as its letters, not as the row.
    func testMatchesAreInsideTheRow() throws {
        make("aaaa word")
        set([block(range("aaaa word")) { $0.lineHeight = 4 }])
        editor.searchHighlight = try TextSearch(pattern: "word", replacement: "", options: SearchOptions(caseSensitive: true, wholeWord: false, regex: false))
        settle()
        let r = try row(0), picture = Picture(tv), x = point(range("word").location + 4, dx: -1).x
        XCTAssertEqual(picture.color(x, r.minY + 3), picture.color(x + 100, r.minY + 3))
        XCTAssertEqual(picture.color(x, r.maxY - 3), picture.color(x + 100, r.maxY - 3))
        XCTAssertNotEqual(picture.color(x, r.minY + r.height / 2 + 4), picture.color(x + 100, r.minY + r.height / 2 + 4))
    }

    /// Every row that is seen, down and up again; and a click in the room around a row goes to a row next to it.
    func testArrowsAndClicks() throws {
        make("one\ntwo\n\n###\nfive\nsix\n")
        set([block(range("one")) { $0.lineHeight = 2 }, block(range("two"), background: code) { ($0.padY, $0.spaceBefore) = (1.5, 1) },
             block(lines(2, 2)) { $0.emptyHeight = 0.9 }, Decoration(.hide, range("###")), block(range("five")) { $0.spaceBefore = 3 }])
        var seen: [Int] = []
        for _ in 0..<5 { press(#selector(NSResponder.moveDown(_:))); seen.append(editor.caretPosition().line) }
        XCTAssertEqual(seen, [2, 3, 5, 6, 7])
        seen = []
        for _ in 0..<5 { press(#selector(NSResponder.moveUp(_:))); seen.append(editor.caretPosition().line) }
        XCTAssertEqual(seen, [6, 5, 3, 2, 1])
        let two = try row(1), x = point(range("two").location + 1).x
        for y in [two.minY - 1.2 * size, two.minY - 2, two.maxY + 2, two.maxY + 1.2 * size] {
            select(tv.text.length)
            drag([NSPoint(x: x, y: y)])
            XCTAssertEqual(editor.caretPosition().line, 2, "\(y)")
        }
        let five = try row(4)
        drag([NSPoint(x: x, y: five.minY - size)])
        XCTAssertEqual(editor.caretPosition().line, 5)
    }

    private func text(_ s: String, _ r: NSRange) -> Decoration {
        var d = widget(.text, r, reveal: .onItsLines)
        d.text = s
        return d
    }

    /// The marks stand to the left of the text, and rows of a long item start under its text, with the caret and without it.
    func testMarksAreToTheLeftOfTheText() throws {
        let long = String(repeating: "word ", count: 40)
        for (name, monospaced) in [("system", false), ("mono", true)] {
            for size in [9.0, 13, 24] {
                // The mark, its range in the layout, and what is hidden or replaced in it.
                for (mark, change) in [("- ", "-"), ("1. ", ""), ("10. ", ""), ("    - ", "-"), ("\t- ", "-"), ("- [ ] ", "- "), (": ", ": "), ("-    ", "-")] {
                    var s = AppSettings()
                    s.fontSize = size
                    make(mark + long + "\nend", settings: s)
                    doc.monospaced = monospaced
                    editor.apply(settings: s)
                    let label = "\(name) \(size) \"\(mark)\""
                    let n = mark.utf16.count
                    var all = [block(lines(0, 0)) { ($0.indent, $0.hang, $0.lineHeight) = (mark.hasPrefix(" ") || mark.hasPrefix("\t") ? 3.6 : 1.8, n, 1.55) }]
                    if change == "-" { all.append(text("•", range("-"))) } else if !change.isEmpty { all.append(Decoration(.hide, range(change), reveal: .onItsLines)) }
                    if mark.contains("[") { all.append(widget(.checkbox, range("[ ]"), reveal: .onItsLines)) }
                    set(all)
                    select(tv.text.length)
                    let rows = tv.drawnRows.filter { $0.paragraph.location == 0 }
                    XCTAssertGreaterThan(rows.count, 1, label)
                    let x = left(of: n), wrapped = left(of: rows[1].range.location)
                    XCTAssertEqual(wrapped, x, accuracy: 0.5, label)
                    // As asked, but for a long number in a wide font.
                    let asked = left(of: range("end").location) + CGFloat(all[0].layout?.indent ?? 0) * size
                    if mark == "10. " { XCTAssertGreaterThanOrEqual(x, asked - 0.5, label) } else { XCTAssertEqual(x, asked, accuracy: 0.5, label) }
                    let height = rows.map(\.height)
                    for at in [0, n, n + 5] {
                        select(at)
                        XCTAssertEqual(left(of: n), x, accuracy: 0.5, "\(label), caret at \(at)")
                        let now = tv.drawnRows.filter { $0.paragraph.location == 0 }
                        XCTAssertEqual(now.map(\.range), rows.map(\.range), label)
                        for (a, b) in zip(now.map(\.height), height) { XCTAssertEqual(a, b, accuracy: 0.1, label) }
                        // Nothing is over what is before it.
                        let places = (0...n).map { point($0, dx: 0).x }
                        for (a, b) in zip(places, places.dropFirst()) { XCTAssertGreaterThanOrEqual(b, a - 0.5, "\(label) \(places)") }
                    }
                }
            }
        }
    }

    /// `- - a` and a quote in an item: every mark is next to its own edge.
    func testSeveralMarksInALine() throws {
        make("- - a\n- > b\nend")
        let left = point(range("end").location, dx: 0).x
        set([block(lines(0, 0)) { ($0.indent, $0.hang) = (2, 2) }, block(range("- a")) { ($0.indent, $0.hang) = (2, 4) },
             block(lines(1, 1)) { ($0.indent, $0.hang) = (2, 2) }, block(range("> b"), bar: quote) { $0.padX = 1 },
             Decoration(.hide, range("> "), reveal: .onItsLines)])
        select(tv.text.length)
        XCTAssertEqual(point(range("a").location, dx: 0).x, left + 4 * size, accuracy: 0.5)
        XCTAssertEqual(point(2, dx: 0).x - point(0, dx: 0).x, 2 * size, accuracy: 0.5)
        XCTAssertLessThan(point(0, dx: 0).x, left + 2 * size)
        XCTAssertEqual(point(range("b").location, dx: 0).x, left + 3 * size + 3, accuracy: 0.5)
        XCTAssertEqual(paragraph(at: range("b").location)?.look?.blocks.map(\.x), [2 * size])
        XCTAssertLessThan(try end(ofMarkAt: range("- > ").location), left + 2 * size)
    }

    /// Where the drawn part of a one-character mark ends.
    private func end(ofMarkAt location: Int) throws -> CGFloat {
        let p = try XCTUnwrap(paragraph(at: location))
        let glyph = NSMutableAttributedString(attributedString: p.text.attributedSubstring(from: NSRange(location: location - p.start, length: 1)))
        glyph.removeAttribute(.kern, range: NSRange(location: 0, length: 1))
        return point(location, dx: 0).x + CTLineGetTypographicBounds(CTLineCreateWithAttributedString(glyph), nil, nil, nil)
    }

    /// Marks that have no room move the block inside of the item, too.
    func testALongMarkBeforeAQuote() throws {
        make("100000. > b\nend")
        let left = point(range("end").location, dx: 0).x
        set([block(lines(0, 0)) { ($0.indent, $0.hang) = (2, 8) }, block(range("> b"), bar: quote) { $0.padX = 1 },
             Decoration(.hide, range("> "), reveal: .onItsLines)])
        select(tv.text.length)
        let bar = left + (try XCTUnwrap(paragraph(at: 0)?.look?.blocks.first?.x))
        XCTAssertGreaterThan(bar, left + 2 * size)
        XCTAssertLessThan(try end(ofMarkAt: 6), bar)
        XCTAssertEqual(point(range("b").location, dx: 0).x, bar + size + 3, accuracy: 0.5)
    }

    /// The invisibles show a tab before a mark, though the layout has a space there.
    func testATabBeforeAMark() throws {
        make("\t- a")
        set([block(lines(0, 0)) { ($0.indent, $0.hang) = (3, 3) }])
        XCTAssertEqual(paragraph(at: 0)?.look?.tabs, [0])
        XCTAssertEqual(tv.string, "\t- a")
    }

    /// A view in an item and in a quote is where their text is. Under its source it is there, too, with the bar beside it.
    func testAViewInAListAndInAQuote() throws {
        make("- a\n\n  1\n  2\n> 3\n> 4\nend")
        let left = point(range("end").location, dx: 0).x
        let item = NSRange(location: range("1").location, length: 5), quoted = NSRange(location: range("3").location, length: 5)
        func below(_ id: UInt64, _ r: NSRange) -> Decoration {
            var d = widget(id: id, .custom, r, height: 80, width: 50, reveal: .inside(r))
            d.widgetFlags = UInt32(ZN_WIDGET_BELOW)
            return d
        }
        func hanging(_ line: Int) -> Decoration { block(NSRange(location: lines(line, line).location + 2, length: 1)) { $0.hang = 2 } }
        set([block(NSRange(location: 0, length: NSMaxRange(item))) { ($0.indent, $0.hang) = (2, 2) }, hanging(2), hanging(3),
             block(item, background: code) { ($0.padX, $0.padY) = (1, 1) }, below(1, item),
             block(lines(4, 5), bar: quote) { $0.padX = 1 }, block(quoted, background: code) { ($0.padX, $0.padY) = (1, 1) }, below(2, quoted),
             Decoration(.hide, range("> "), reveal: .onItsLines), Decoration(.hide, range("> ", 1), reveal: .onItsLines)])
        select(tv.text.length)
        let bar = left + 0.5, inItem = left + 2 * size, inQuote = left + size + 3
        for (line, x) in [(2, inItem), (4, inQuote)] {
            let row = try row(line), w = try XCTUnwrap(row.look?.widgets.first)
            XCTAssertEqual(try XCTUnwrap(editor.decorations.rect(of: w, inParagraphAt: row.paragraph.location)).minX, x, accuracy: 0.5, "\(line)")
        }
        XCTAssertEqual(try row(4).look?.blocks.map(\.bar), [quote])
        select(item.location)
        let first = try XCTUnwrap(row(3).look?.under.first)
        XCTAssertEqual(left + first.x, inItem, accuracy: 0.5)
        XCTAssertEqual(first.width, 50)
        select(quoted.location)
        let last = try row(5), under = try XCTUnwrap(last.look?.under.first)
        XCTAssertEqual(left + under.x, inQuote, accuracy: 0.5)
        XCTAssertEqual(under.right, size, accuracy: 0.5)
        let picture = Picture(tv), end = last.maxY + under.below + under.height, paper = picture.color(bar + 8, end - 3)
        XCTAssertNotEqual(picture.color(bar, end - 3), paper, "the bar goes to the end of the view")
        XCTAssertEqual(picture.color(bar, end + 3), paper, "and not further")
        XCTAssertEqual(picture.color(inQuote + 100, end - 3), paper, "the background of the code does not")
    }

    /// The mark of an item that starts with a view is at the top of the view, where the first row of a text would be.
    func testTheMarkOfAnItemIsAtTheTopOfItsView() throws {
        make("- 1\n  2\nend")
        let item = NSRange(location: 0, length: 7), view = NSRange(location: 2, length: 5)
        set([block(item) { ($0.indent, $0.hang, $0.lineHeight) = (2, 2, 1.55) }, text("•", range("-")), widget(id: 2, .custom, view, height: 80, reveal: .inside(view))])
        select(tv.text.length)
        let row = try row(0), widgets = try XCTUnwrap(row.look?.widgets)
        let places = try widgets.map { try XCTUnwrap(editor.decorations.rect(of: $0, inParagraphAt: 0)) }
        XCTAssertEqual(places[1].height, 80, accuracy: 0.5)
        XCTAssertEqual(places[1].maxY, row.maxY, accuracy: 0.5)
        XCTAssertEqual(places[0].midY, row.minY + 1.55 * size / 2, accuracy: 1, "in the middle of a row of text")
    }

    /// Lines behind a view get only the space before the block.
    func testBehindAView() throws {
        make("a\n1\n2\n3\nb")
        let all = NSRange(location: 2, length: 5)
        let around = block(all, background: code) { ($0.spaceBefore, $0.padY, $0.lineHeight, $0.emptyHeight, $0.padX) = (1, 2, 3, 3, 1) }
        set([around, widget(.custom, all, height: 80, reveal: .inside(all))])
        XCTAssertEqual(try row(1).minY - row(0).maxY, size, accuracy: 0.5)
        XCTAssertEqual(try row(1).height, 80, accuracy: 0.5)
        XCTAssertEqual(try row(4).minY, try row(1).maxY, accuracy: 0.5)
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [0, 1, 4])
        XCTAssertEqual(paragraph(at: 2)?.look?.blocks, [])
        select(2)
        XCTAssertEqual(try row(1).height, 3 * size, accuracy: 0.1)
        XCTAssertEqual(paragraph(at: 2)?.look?.blocks.count, 1)
    }

    /// A picture is higher than its row: it is not cut, and nothing under it moves into it.
    func testAPictureInARow() throws {
        make("a b\nc")
        set([block(range("a b")) { $0.lineHeight = 2 }, widget(.custom, range("b"), height: 90, width: 50)])
        let look = try XCTUnwrap(paragraph(at: 0)?.look), w = try XCTUnwrap(look.widgets.first)
        let rect = try XCTUnwrap(editor.decorations.rect(of: w, inParagraphAt: 0))
        XCTAssertEqual(rect.height, 90, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(rect.minY, try row(0).minY - 0.5)
        XCTAssertLessThanOrEqual(rect.maxY, try row(1).minY + 0.5)
    }

    /// Between the ordinary and the bold weight, together with other styles; bold in a font that has nothing there.
    func testSemibold() throws {
        make("aa bb cc dd")
        func style(_ part: String, _ styles: Decoration.Styles) -> Decoration {
            var d = Decoration(.style, range(part))
            d.styleFlags = styles.rawValue
            return d
        }
        func font(_ part: String) throws -> NSFont { try XCTUnwrap(attribute(.font, at: range(part).location, as: NSFont.self)) }
        func weight(_ part: String) throws -> CGFloat {
            (try font(part).fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat ?? 0
        }
        let all = [style("aa bb cc", .semibold), style("bb", .italic), style("cc", .bold)]
        doc.monospaced = false
        for (name, semibold) in [(nil, 0.3), ("Avenir Next", 0.3), ("Georgia", 0.4)] as [(String?, CGFloat)] {
            var s = AppSettings()
            if let name { s.textFontName = name }
            editor.apply(settings: s)
            set(all)
            XCTAssertEqual(try weight("aa"), semibold, accuracy: 0.01, name ?? "")
            XCTAssertEqual(try weight("bb"), semibold, accuracy: 0.01, name ?? "")
            XCTAssertTrue(try font("bb").fontDescriptor.symbolicTraits.contains(.italic), name ?? "")
            XCTAssertEqual(try weight("cc"), 0.4, accuracy: 0.01, name ?? "")
            XCTAssertEqual(try weight("dd"), 0, accuracy: 0.01, name ?? "")
        }
    }
}
