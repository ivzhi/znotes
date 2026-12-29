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

    /// VoiceOver reads the source, as before.
    func testVoiceOverReadsTheSource() throws {
        try open(text)
        XCTAssertEqual(tv.accessibilityValue(), text)
        XCTAssertEqual(tv.accessibilityString(for: range("A quote")), "A quote")
    }
}
