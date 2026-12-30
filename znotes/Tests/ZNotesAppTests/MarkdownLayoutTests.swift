import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The room blocks take in the WYSIWYG mode, in a real editor. The same places as on the page of the split are checked in
/// `MarkdownLayoutE2ETests`, the numbers themselves in `look.rs`.
final class MarkdownLayoutTests: MarkdownEditorTestCase {
    private let text = """
    # Heading one

    A paragraph with **bold** text.
    ## Heading two
    Next to it.

    > A quote
    >
    > > inside
    >
    > ```
    > code
    > ```

    - item
    - [ ] task

    ---

    ```swift
    let a = 1

    let b = 2
    ```

    > [!NOTE]
    > An alert

    ###### Small

    The end
    """

    private func rows() -> [Int: DrawnRow] {
        Dictionary(tv.drawnRows.filter { tv.text.startsLine(at: $0.range.location) && $0.range.length > 0 }
            .map { (editor.lineIndex.line(at: $0.range.location), $0) }) { a, _ in a }
    }
    private func line(_ part: String, _ n: Int = 0) -> Int { editor.lineIndex.line(at: range(part, n).location) }
    private func apply(size: Double) throws {
        var s = AppSettings()
        s.fontSize = size
        editor.apply(settings: s)
        runtime.hostSettingChanged("host.editor_font_size")
        settle()
        try until { $0["formatted"] as? Bool == true }
        settle()
    }

    /// Nothing jumps when the caret goes through the document: only the fences of a block of code take a little more.
    func testCaretDoesNotMoveTheRows() throws {
        try open(text, size: NSSize(width: 600, height: 1400))
        for size in [13.0, 9, 24] {
            try apply(size: size)
            select(tv.text.length)
            let rest = rows(), count = editor.lineIndex.lineCount
            XCTAssertGreaterThan(rest.count, 20)
            // Of the row after the line: everything above it together.
            func bottom(_ rows: [Int: DrawnRow]) -> CGFloat { rows[count - 1]!.minY }
            for l in 0..<count {
                select(editor.lineIndex.start(ofLine: l))
                let now = rows(), moved = abs(bottom(now) - bottom(rest))
                let start = editor.lineIndex.start(ofLine: l)
                let isCode = paragraph(at: start)?.look?.blocks.contains { $0.background != 0 } == true
                XCTAssertLessThanOrEqual(moved, isCode ? 2 * 9 * size / 13 + 1 : 1, "line \(l + 1), \(size)")
            }
        }
        XCTAssertEqual(tv.string, text)
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.undoManager.canUndo)
    }

    func testNumbersStandAtTheirRows() throws {
        try open(text, size: NSSize(width: 600, height: 1400))
        for size in [9.0, 13, 24] {
            try apply(size: size)
            select(tv.text.length)
            let rows = rows()
            var last = -CGFloat.infinity
            let numbers = editor.ruler.visibleLines()
            for n in numbers {
                XCTAssertEqual(n.row.minY, try XCTUnwrap(rows[n.line]).minY, accuracy: 0.1, "\(n.line + 1), \(size)")
                XCTAssertGreaterThan(n.row.minY, last)
                last = n.row.minY
            }
            // All but the four hidden fences.
            XCTAssertEqual(numbers.count, editor.lineIndex.lineCount - 4, "\(size)")
        }
    }

    /// ↓ and ↑ visit every line that is seen.
    func testArrows() throws {
        try open(text, size: NSSize(width: 600, height: 1400))
        select(tv.text.length)
        let seen = Set(editor.ruler.visibleLines().map(\.line))
        select(0)
        var down: Set = [0], up: Set = [editor.lineIndex.lineCount - 1]
        for _ in 0..<editor.lineIndex.lineCount { press(#selector(NSResponder.moveDown(_:))); down.insert(editor.lineIndex.line(at: tv.selectedRange().location)) }
        for _ in 0..<editor.lineIndex.lineCount { press(#selector(NSResponder.moveUp(_:))); up.insert(editor.lineIndex.line(at: tv.selectedRange().location)) }
        XCTAssertTrue(down.isSuperset(of: seen), "\(seen.subtracting(down))")
        XCTAssertTrue(up.isSuperset(of: seen), "\(seen.subtracting(up))")
    }

    /// The room next to a block belongs to a row beside it, and a drag through everything selects everything.
    func testMouseBetweenBlocks() throws {
        try open(text, size: NSSize(width: 600, height: 1400))
        select(tv.text.length)
        let all = rows().sorted { $0.key < $1.key }.map(\.value).filter { $0.height >= 1 }
        for (a, b) in zip(all, all.dropFirst()) where b.minY - a.maxY > 2 {
            select(tv.text.length)
            drag([NSPoint(x: 60, y: (a.maxY + b.minY) / 2)])
            let line = editor.lineIndex.line(at: tv.selectedRange().location)
            let near = [a, b].map { editor.lineIndex.line(at: $0.range.location) }
            // Or in a fence that is hidden between them: the caret shows it.
            XCTAssertTrue((near[0]...near[1]).contains(line), "\(line) is not in \(near)")
        }
    }

    private let lists: [(line: String, text: String)] = {
        let long = String(repeating: "word ", count: 30)
        return [("- ", "one " + long), ("  - ", "two " + long), ("    - ", "three " + long), ("      ", "goes on " + long), ("1. ", "four " + long),
                ("10. ", "five " + long), ("- [ ] ", "six " + long), ("  - [x] ", "seven " + long), ("- ", "`code` " + long), ("- ", ":tent: short"),
                ("- ", "a `code` ==mark== " + long), ("  - ", "b `code` ==mark== " + long), ("    - ", "c `code` ==mark== " + long),
                ("    - ", "`deep` " + long), ("- [ ] ", "`task` " + long),
                ("> - ", "eight " + long), (">   - ", "nine " + long), (">     ", "goes on " + long), ("\n", ""), ("Term\n", ""), (": ", "ten " + long),
                ("  ", "goes on " + long), ("\n", ""), ("Note[^1]\n\n", ""), ("[^1]: ", "eleven " + long), ("\n", ""), ("end", "")]
    }()

    /// Where the text at `location` starts. Code starts with its background: the hidden mark holds the room of the padding, and
    /// the caret at it may be a little to the side.
    private func start(of location: Int) -> CGFloat {
        guard isHidden(location), tv.text.character(at: location) == 0x60, let font = attribute(.font, at: location + 1, as: NSFont.self) else { return left(of: location) }
        return left(of: location + 1) - PageLook.codePadding.width * font.pointSize
    }

    /// Rows of an item start under its text, on three levels and in a quote, and the caret does not move the text.
    func testTextOfItemsStaysInItsPlace() throws {
        for eol in ["\n", "\r\n"] {
            let source = lists.map { $0.line + $0.text + ($0.text.isEmpty ? "" : "\n") }.joined().replacingOccurrences(of: "\n", with: eol)
            try open(source, size: NSSize(width: 700, height: 4000))
            for monospaced in [false, true] {
                doc.formattedMonospaced = monospaced
                for size in eol == "\n" ? [13.0, 24, 9] : [13] {
                    try apply(size: size)
                    select(tv.text.length)
                    var places: [(at: Int, x: CGFloat, y: CGFloat, name: String)] = [], from = 0
                    for (mark, text) in lists where !text.isEmpty {
                        let r = tv.text.range(of: mark + text, options: .literal, range: NSRange(location: from, length: tv.text.length - from))
                        let at = r.location + mark.utf16.count, x = start(of: at), name = "\(mark)\(text.prefix(8)) \(size) \(monospaced)"
                        from = NSMaxRange(r)
                        places.append((at, x, point(at).y, name))
                        let start = editor.lineIndex.start(ofLine: editor.lineIndex.line(at: at))
                        for row in tv.drawnRows where row.paragraph.location == start && row.range.location > start {
                            XCTAssertEqual(left(of: row.range.location), x, accuracy: 0.5, name)
                        }
                    }
                    for p in places {
                        for at in [editor.lineIndex.start(ofLine: editor.lineIndex.line(at: p.at)), p.at, p.at + 5] {
                            select(at)
                            // The marks inside a text make it longer when they are seen, in any paragraph: it may take one more row,
                            // and all that is below goes down together.
                            let next = places.first { $0.at > p.at }, hasMarks = tv.text.substring(with: NSRange(location: p.at, length: 17)).hasSuffix("==mark==")
                            let row = hasMarks ? next.map { point($0.at, dx: 0).y - $0.y } ?? 0 : 0
                            XCTAssertLessThan(abs(row), 2 * CGFloat(size), p.name)
                            for other in places {
                                XCTAssertEqual(start(of: other.at), other.x, accuracy: 0.5, "\(other.name), caret in \(p.name)")
                                XCTAssertEqual(point(other.at, dx: 0).y, other.y + (other.at > p.at ? row : 0), accuracy: 1, "\(other.name), caret in \(p.name)")
                            }
                        }
                    }
                    let em = CGFloat(size), edge = left(of: range("end").location)
                    if !monospaced {
                        let want: [CGFloat] = [1.8, 3.6, 5.4, 5.4, 1.8, 1.8, 1.8, 3.6, 1.8, 1.8, 1.8, 3.6, 5.4, 5.4, 1.8]
                        // The box is a part of the item's mark: the text is where the page has it.
                        for (p, w) in zip(places, want) { XCTAssertEqual(p.x, edge + w * em, accuracy: 1, p.name) }
                        for (p, w) in zip(places.suffix(6), [1.8, 3.6, 3.6]) { XCTAssertEqual(p.x, edge + 3 + (1 + w) * em, accuracy: 0.5, p.name) }
                        for (p, w) in zip(places.suffix(3), [1.8, 1.8, 1.4]) { XCTAssertEqual(p.x, edge + w * em, accuracy: 1, p.name) }
                    }
                }
            }
            XCTAssertEqual(tv.string, source)
            XCTAssertFalse(doc.isDirty)
        }
    }

    /// A quote, an alert or code at the start of an item: the mark is to the left of its bar or background, with the caret or
    /// without it.
    func testMarksBeforeBlocksInItems() throws {
        for eol in ["\n", "\r\n"] {
            for (mark, block) in [("- ", "> text"), ("1. ", "> text"), ("10. ", "> text"), ("- ", "> [!NOTE]\n  > text"), ("- ", "```\n  text\n  ```"),
                                  ("- ", "    text"), ("- - ", "> text"), ("> - ", "> text"), ("[^1]: ", "> text")] {
                let source = ("plain[^1]\n\n" + mark + block + "\n\nend").replacingOccurrences(of: "\n", with: eol), name = mark + block + eol
                try open(source, size: NSSize(width: 700, height: 900))
                select(tv.text.length)
                let edge = left(of: range("end").location), at = range(mark + block.prefix(1)).location, text = range("text").location
                let place = left(of: text)
                for caret in [tv.text.length, at] {
                    select(caret)
                    let p = try XCTUnwrap(paragraph(at: at)), look = try XCTUnwrap(p.look), bar = try XCTUnwrap(look.blocks.last?.x, name)
                    XCTAssertGreaterThan(bar, 10, name)
                    // The last character of the mark but the space after it.
                    let last = (mark as NSString).length - 2
                    let end = look.hidden.contains { NSLocationInRange(last, $0) } ? point(at + last + 1, dx: 0).x : point(at + last, dx: 0).x + 3
                    XCTAssertLessThan(end, edge + bar + 0.5, "\(name) \(caret)")
                }
                select(tv.text.length)
                XCTAssertEqual(left(of: text), place, accuracy: 0.5, name)
                XCTAssertEqual(tv.string, source)
            }
        }
    }

    /// A box in the line after the mark: the document keeps its look.
    func testABoxInTheNextLine() throws {
        for text in ["# A\n\n-\n  [ ] a\n\nend", "# A\n\n1.\n   [ ] a\n\nend", "# A\n\n> -\n>   [ ] a\n\nend"] {
            for eol in ["\n", "\r\n"] {
                try open(text.replacingOccurrences(of: "\n", with: eol), size: NSSize(width: 700, height: 900))
                select(tv.text.length)
                XCTAssertTrue(isHidden(range("# A").location), text)
                XCTAssertEqual(paragraph(at: range("[ ] a").location)?.look?.widgets.map(\.kind), [.checkbox], text)
            }
        }
    }

    /// `•` and the like without the caret, the source with it; a task has only its box.
    func testMarks() throws {
        try open("- a\n  * b\n    + c\n- [ ] d\n\nT\n: e\n\nend", caret: 0)
        select(tv.text.length)
        func marks() -> [String] {
            (0..<editor.lineIndex.lineCount).compactMap { paragraph(at: editor.lineIndex.start(ofLine: $0))?.look }
                .flatMap(\.widgets).map { $0.text?.string ?? "box" }
        }
        XCTAssertEqual(marks(), ["•", "◦", "▪", "box"])
        for part in ["- [", ": e"] { XCTAssertTrue(isHidden(range(part).location), part) }
        select(range("b").location)
        XCTAssertEqual(marks(), ["•", "▪", "box"])
        XCTAssertFalse(isHidden(range("*").location))
        select(range("d").location)
        XCTAssertEqual(marks(), ["•", "◦", "▪"])
        select(range("e").location)
        XCTAssertFalse(isHidden(range(": e").location))
    }

    /// znotes from before `decorations.layout.hang`: the source of the marks.
    func testMarksWithoutTheCapability() throws {
        let all = PluginRuntime.hostCapabilities
        defer { PluginRuntime.hostCapabilities = all }
        PluginRuntime.hostCapabilities.remove("decorations.layout.hang")
        try open("- a\n- [ ] b\n\nT\n: c\n\nend", caret: 0)
        select(tv.text.length)
        for part in ["- a", "- [", ": c"] {
            XCTAssertFalse(isHidden(range(part).location), part)
            let p = try XCTUnwrap(paragraph(at: range(part).location))
            XCTAssertEqual(p.look?.indent ?? 0, 0, part)
            XCTAssertEqual(p.look?.widgets.compactMap(\.text).count ?? 0, 0, part)
        }
        XCTAssertEqual(paragraph(at: range("- [").location)?.look?.widgets.count, 1)
    }

    /// The quote and the alert: the text is dimmed in the first one only, also when one is in the other.
    func testQuotesAndAlerts() throws {
        try open("> quote [link](u)\n> > [!TIP]\n> > inside\n\n> [!NOTE]\n> alert\n\nend", caret: 0)
        select(tv.text.length)
        func color(_ part: String) -> NSColor? { attribute(.foregroundColor, at: range(part).location, as: NSColor.self) }
        XCTAssertEqual(color("quote"), .secondaryLabelColor)
        XCTAssertEqual(color("link"), .linkColor)
        XCTAssertEqual(color("inside"), .textColor)
        XCTAssertNotEqual(color("alert"), .secondaryLabelColor)
        let look = try XCTUnwrap(paragraph(at: range("inside").location)?.look)
        XCTAssertEqual(look.blocks.map(\.bar), [Decoration.Color.quoteBar, .success].map(\.rawValue))
        XCTAssertEqual(look.blocks.map(\.x), [0, 3 + 13] as [CGFloat])
        XCTAssertEqual(look.indent, 2 * (3 + 13))
    }

    /// znotes from before the capability: the old sizes and indents, and rows as high as their text.
    func testWithoutTheCapability() throws {
        let all = PluginRuntime.hostCapabilities
        defer { PluginRuntime.hostCapabilities = all }
        PluginRuntime.hostCapabilities.remove("decorations.layout")
        try open("# a\n\n> b\n\n```\nc\n```\n\nend", caret: 0)
        select(tv.text.length)
        XCTAssertEqual(try XCTUnwrap(attribute(.font, at: 2, as: NSFont.self)).pointSize, 1.7 * 13, accuracy: 0.01)
        XCTAssertEqual(paragraph(at: range("b").location)?.look?.indent, ParagraphLook.barStep)
        for part in ["# a", "> b", "c", "end"] {
            let look = paragraph(at: range(part).location)?.look
            XCTAssertTrue(look.map { $0.above == 0 && $0.below == 0 && $0.lift == 0 && $0.blocks.allSatisfy { $0.radius == nil } } ?? true, part)
        }
        let sorted = rows().sorted { $0.key < $1.key }.map(\.value)
        for (a, b) in zip(sorted, sorted.dropFirst()) { XCTAssertEqual(a.maxY, b.minY, accuracy: 0.1) }
    }

    private let emoji = """
    # :tent: Heading

    :tent:

    Words

    > :cat: quote

    > [!NOTE]
    > :cat: alert

    ```
    :cat:
    ```

    :cat: and `code`

    The end
    """

    /// An emoji in place of its name is text: a line that has nothing else is not an empty one.
    func testEmoji() throws {
        try open(emoji, size: NSSize(width: 600, height: 1400))
        for size in [13.0, 9, 24] {
            try apply(size: size)
            select(tv.text.length)
            let rest = rows(), words = try XCTUnwrap(rest[4])
            for l in [2, 6, 9, 15] {
                let row = try XCTUnwrap(rest[l], "line \(l + 1), \(size)")
                XCTAssertEqual(row.height, words.height, accuracy: 1, "line \(l + 1), \(size)")
                let look = try XCTUnwrap(paragraph(at: editor.lineIndex.start(ofLine: l))?.look), widget = try XCTUnwrap(look.widgets.first)
                // Not cut, and it stands where the text does.
                XCTAssertLessThanOrEqual(try XCTUnwrap(widget.text).size().height, row.height + 1, "line \(l + 1), \(size)")
                XCTAssertEqual(look.lift, try XCTUnwrap(paragraph(at: editor.lineIndex.start(ofLine: 4))?.look).lift, accuracy: 1)
                XCTAssertEqual(widget.lift, look.lift)
            }
            XCTAssertEqual(try XCTUnwrap(rest[2]).minY, words.minY - words.height - 0.9 * size, accuracy: 1.5, "\(size)")
            let numbers = editor.ruler.visibleLines().map(\.line)
            XCTAssertEqual(numbers, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 15, 16, 17], "\(size)")
            let heading = try XCTUnwrap(paragraph(at: 0)?.look)
            XCTAssertEqual(heading.rules.count, 1)
            let font = try XCTUnwrap(heading.widgets.first?.text?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(font.pointSize, 2 * size, accuracy: 0.1)
            XCTAssertTrue(shownText.contains("\n:cat:\n"), "the source in a block of code")
            for l in [0, 2, 6, 8, 9, 15] {
                select(editor.lineIndex.start(ofLine: l))
                let now = rows()
                for (n, row) in rest { XCTAssertEqual(try XCTUnwrap(now[n]).minY, row.minY, accuracy: 1, "caret in \(l + 1), line \(n + 1), \(size)") }
            }
        }
        XCTAssertEqual(tv.string, emoji)
        XCTAssertFalse(doc.isDirty)
    }

    /// The document is a little higher than the window: the caret goes down and up, and the text does not creep.
    func testCaretDoesNotScroll() throws {
        for text in [emoji, text] {
            try open(text, size: NSSize(width: 600, height: 1400))
            try apply(size: 24)
            select(tv.text.length)
            let height = try XCTUnwrap(tv.drawnRows.last).maxY
            for less in [5.0, 40] {
                window.setContentSize(NSSize(width: 600, height: height - less))
                select(0)
                let clip = try XCTUnwrap(tv.enclosingScrollView).contentView
                clip.scroll(to: .zero)
                settle()
                let count = editor.lineIndex.lineCount
                var place: CGFloat = 0, wasCode = false
                for l in Array(0..<count) + Array((0..<count).reversed()) {
                    let start = editor.lineIndex.start(ofLine: l)
                    select(start)
                    // The fences of a block of code are shown while the caret is in it.
                    let isCode = paragraph(at: start)?.look?.blocks.contains { $0.background != 0 } == true
                    if !isCode, !wasCode { XCTAssertEqual(clip.bounds.minY, place, accuracy: 0.1, "line \(l + 1), lower by \(less)") }
                    (place, wasCode) = (clip.bounds.minY, isCode)
                }
            }
        }
    }

    /// A table, a diagram and an image: the space before them, no number and no height for the lines behind them.
    func testViews() throws {
        let text = "a\n\n| b | c |\n|---|---|\n| d | e |\n\n```mermaid\ngraph TD\nA-->B\n```\n\n![x](none.png)\n\nend"
        for limited in [false, true] {
            app.setSetting("limitMarkdownWidth", .bool(limited))
            try open(text, size: NSSize(width: 900, height: 1200))
            select(tv.text.length)
            let rows = rows()
            XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [0, 1, 2, 5, 6, 10, 11, 12, 13], "\(limited)")
            for l in [3, 4, 7, 8, 9] { XCTAssertLessThan(rows[l]?.height ?? 0, 1, "\(l)") }
            // Every view is between the lines around it.
            for l in [2, 6, 11] {
                let row = try XCTUnwrap(rows[l]), look = try XCTUnwrap(row.look), w = try XCTUnwrap(look.widgets.first)
                let r = try XCTUnwrap(editor.decorations.rect(of: w, inParagraphAt: row.paragraph.location))
                XCTAssertGreaterThanOrEqual(r.minY, try XCTUnwrap(rows[l - 1]).maxY - 0.5, "\(l)")
                let next = try XCTUnwrap((l + 1..<14).lazy.compactMap { rows[$0] }.first { $0.height >= 1 })
                XCTAssertLessThanOrEqual(r.maxY, next.minY + 0.5, "\(l)")
                XCTAssertGreaterThan(r.height, 20)
            }
        }
        app.setSetting("limitMarkdownWidth", .bool(false))
    }

    /// Diagrams in lists and quotes stand where the text around them does, in place of the code and under it.
    func testDiagramsInListsAndQuotes() throws {
        limit = 40
        let code = ["```mermaid", "graph LR", "  A-->B", "```"]
        /// The marks of the first line and of the others.
        let around = [("- ", "  "), ("- text\n\n  ", "  "), ("- text\n  - text\n\n    ", "    "), ("> ", "> "), ("> text\n>\n> ", "> "), ("> > ", "> > "),
                      ("> - ", ">   "), ("> 1. text\n>\n>    ", ">    "), ("- text\n\n  > ", "  > ")]
        for limited in [false, true] {
            app.setSetting("limitMarkdownWidth", .bool(limited))
            for (first, next) in around {
                let source = first + code.joined(separator: "\n" + next)
                // The same place with a word instead of the diagram.
                try open(first + "word\n\n<!-- -->\n\nend", size: NSSize(width: 700, height: 600))
                select(tv.text.length)
                let x = left(of: range("word").location)
                try open(source + "\n\n<!-- -->\n\nend", size: NSSize(width: 700, height: 600))
                select(tv.text.length)
                let name = "\(limited) \(first.debugDescription)"
                try until { (($0["diagrams"] as? [[String: Any]])?.first?["ready"] as? Bool) == true }
                settle()
                let view = try XCTUnwrap(tv.subviews.first { $0.className.contains("ZNMarkdownDiagramBlock") }, name)
                XCTAssertTrue(isHidden(range("graph").location), name)
                XCTAssertFalse(view.isHidden, name)
                XCTAssertEqual(view.frame.minX, x, accuracy: 1, name)
                let size = view.frame.size
                select(range("graph").location)
                XCTAssertFalse(isHidden(range("graph").location), name)
                XCTAssertFalse(view.isHidden, name)
                XCTAssertEqual(view.frame.minX, x, accuracy: 1, "\(name), under the code")
                XCTAssertEqual(view.frame.size, size, name)
                let row = try XCTUnwrap(tv.drawnRows.first { NSMaxRange($0.range) == (source as NSString).length + 1 }, name)
                XCTAssertGreaterThanOrEqual(view.frame.minY, row.maxY, name)
                XCTAssertEqual(tv.string, source + "\n\n<!-- -->\n\nend")
            }
        }
        app.setSetting("limitMarkdownWidth", .bool(false))
    }

    /// VoiceOver reads the source, as before.
    func testVoiceOverReadsTheSource() throws {
        try open(text)
        XCTAssertEqual(tv.accessibilityValue(), text)
        XCTAssertEqual(tv.accessibilityString(for: range("A quote")), "A quote")
    }
}
