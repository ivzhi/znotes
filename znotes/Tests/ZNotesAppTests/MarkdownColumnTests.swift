import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The column of text with the Markdown plugin in the WYSIWYG mode: which blocks are wide and what every mode asks for.
final class MarkdownColumnTests: MarkdownEditorTestCase {
    private var limited: AppSettings {
        var s = AppSettings()
        s.limitMarkdownWidth = true
        return s
    }

    private static let cell = "a cell with quite a lot of text in it, which would not fit"
    private static let table = "|" + String(repeating: " \(cell) |", count: 3) + "\n|---|---|---|\n|" + String(repeating: " \(cell) |", count: 3)
    private static let text = """
        # Heading

        \(String(repeating: "An ordinary paragraph of the text. ", count: 12))

        \(table)

        > A quote. \(String(repeating: "Some more words. ", count: 12))
        >
        > ![in a quote](wide.png)

        ```
        \(String(repeating: "c", count: 150))
        short
        ```

        - an item

          ```
          \(String(repeating: "i", count: 150))
          ```

        ![image](wide.png)

        |a|b|
        |-|-|
        |c|d|

        The end.
        """

    private func open(_ s: AppSettings, width: CGFloat, height: CGFloat = 1300) throws {
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        // Not `setColor`: it does not convert a system color, so it draws nothing and logs three lines for every pixel.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: 1200, height: 200).fill()
        NSGraphicsContext.restoreGraphicsState()
        try image.representation(using: .png, properties: [:])!.write(to: support.appendingPathComponent("wide.png"))
        try open(Self.text, caret: Self.text.utf16.count, size: NSSize(width: width, height: height))
        editor.apply(settings: s)
        app.setSetting("limitMarkdownWidth", .bool(s.limitMarkdownWidth))
        settle()
        guard height > 1_000 else { return } // the images are not on the screen
        let deadline = Date().addingTimeInterval(8)
        // The frame of an image that is not there yet is as wide, but only 44 points high.
        while images().count < 2 || images().contains(where: { $0.width < 300 || $0.height < 50 }), Date() < deadline { settle() }
    }

    private func widgets(_ kind: Decoration.WidgetKind) -> [NSRect] {
        tv.drawnRows.flatMap { row in
            (row.look?.widgets ?? []).filter { $0.kind == kind && NSLocationInRange(row.paragraph.location + $0.at, row.range) }
                .compactMap { editor.decorations.rect(of: $0, inParagraphAt: row.paragraph.location) }
        }
    }
    private func images() -> [NSRect] { widgets(.custom) }
    /// What a quote takes from the width of its text: the bar and the padding on both sides.
    private func around(_ size: CGFloat) -> CGFloat { ParagraphLook.barWidth + 2 * size }
    private func x(_ part: String, _ n: Int = 0) -> CGFloat { tv.caretRect(at: range(part, n).location)!.minX }

    func testWideBlocks() throws {
        try open(limited, width: 2560)
        let column = try XCTUnwrap(tv.column), middle = tv.visibleWidth / 2
        XCTAssertEqual(x("Heading"), column.x, accuracy: 0.5)
        XCTAssertEqual(x("An ordinary"), column.x, accuracy: 0.5)
        XCTAssertEqual(x("The end"), column.x, accuracy: 0.5)
        let tables = widgets(.table)
        XCTAssertEqual(tables.count, 2)
        XCTAssertGreaterThan(tables[0].width, column.width)
        XCTAssertEqual(tables[0].midX, middle, accuracy: 1.5)
        XCTAssertEqual(tables[1].minX, column.x, accuracy: 0.5)
        // One whole line of code; the code in the list wraps in the column.
        XCTAssertEqual(rows(ofLine: editor.lineIndex.line(at: range("ccc").location)).count, 1)
        XCTAssertLessThan(x("ccc"), column.x)
        XCTAssertEqual(x("short"), x("ccc"))
        XCTAssertGreaterThan(rows(ofLine: editor.lineIndex.line(at: range("iii").location)).count, 1)
        let images = images()
        XCTAssertEqual(images.map(\.width), [column.width - around(13), 1200], "that in the quote stays in the column")
        XCTAssertEqual(images[1].midX, middle, accuracy: 1.5)
        XCTAssertEqual(images[0].height, (200 * images[0].width / 1200).rounded(.down), accuracy: 3)
    }

    /// A diagram 1200 points wide takes the room it needs, and one in the column stays there; both follow the width of the window.
    func testDiagrams() throws {
        let wide = "sequenceDiagram\n" + (1...6).map { "  A->>P\($0): \($0)" }.joined(separator: "\n")
        let text = "The start.\n\n```mermaid\n\(wide)\n```\n\n```mermaid\ngraph TD; A-->B\n```\n\nThe end.\n"
        func diagrams() throws -> [[String: Any]] { try XCTUnwrap(state()["diagrams"] as? [[String: Any]]) }
        func sizes() throws -> [[Double]] { try diagrams().compactMap { $0["size"] as? [Double] } }
        try open(text, caret: 0, size: NSSize(width: 2000, height: 1500))
        editor.apply(settings: limited)
        app.setSetting("limitMarkdownWidth", .bool(true))
        try until { $0["drawn"] as? Int == 2 }
        let size = try sizes(), column = try XCTUnwrap(tv.column)
        XCTAssertGreaterThan(size[0][0], 1200)
        XCTAssertLessThan(size[1][0], column.width)
        var places = images()
        XCTAssertEqual(places[0].width, size[0][0].rounded(.up), accuracy: 1, "as wide as it is: there is room")
        XCTAssertEqual(places[0].midX, tv.visibleWidth / 2, accuracy: 1.5)
        XCTAssertEqual(places[1].minX, column.x, accuracy: 0.5)
        XCTAssertEqual(x("The end"), column.x, accuracy: 0.5)
        // Without that room it is smaller, and all of it is seen.
        window.setContentSize(NSSize(width: 900, height: 1500))
        settle()
        runtime.scrolled(doc)
        try until { $0["drawn"] as? Int == 2 && (images().first?.width ?? 2000) < 900 }
        places = images()
        XCTAssertGreaterThan(places[0].width, try XCTUnwrap(tv.column).width)
        XCTAssertEqual(places[0].height, size[0][1] * places[0].width / size[0][0], accuracy: 2)
        // With the cursor in it the code stands in the room of code.
        tv.setSelectedRange(NSRange(location: range("sequenceDiagram").location, length: 0))
        settle()
        XCTAssertEqual(images().count, 1)
    }

    /// An index in a paragraph of the column and in a cell of a table that is wider than the column.
    func testIndexesInAColumn() throws {
        let cells = "| x^2^ | \(Self.cell) | \(Self.cell) | \(Self.cell) |"
        try open("H~2~O and x^2^\n\n\(cells)\n|-|-|-|-|\n\(cells)\n\nend", caret: 10, size: NSSize(width: 2560, height: 600))
        editor.apply(settings: limited)
        app.setSetting("limitMarkdownWidth", .bool(true))
        settle()
        select(tv.text.length)
        let column = try XCTUnwrap(tv.column), table = try XCTUnwrap(widgets(.table).first)
        XCTAssertEqual(x("H~2~O"), column.x, accuracy: 0.5)
        XCTAssertGreaterThan(table.width, column.width)
        XCTAssertEqual(table.midX, tv.visibleWidth / 2, accuracy: 1.5)
        XCTAssertGreaterThan(try XCTUnwrap(attribute(.baselineOffset, at: range("^2^").location + 1, as: CGFloat.self)), 0)
    }

    /// A column in characters is wider in a larger font, and so is an image that fills it: at once, without scrolling.
    func testImagesFollowTheFont() throws {
        try open(limited, width: 2560)
        for size in [20.0, 9, 13] {
            var s = limited
            s.fontSize = size
            // As the app does it: the editor first, then the plugins.
            editor.apply(settings: s)
            app.setSetting("fontSize", .number(size))
            let width = try XCTUnwrap(tv.column).width - around(size)
            let deadline = Date().addingTimeInterval(8)
            while abs((images().first?.width ?? 0) - min(width, 1200)) > 1, Date() < deadline { settle() }
            let image = try XCTUnwrap(images().first)
            XCTAssertEqual(image.width, min(width, 1200), accuracy: 1, "\(size)")
            XCTAssertEqual(image.height, (200 * image.width / 1200).rounded(.down), accuracy: 3, "\(size)")
        }
    }

    /// The host puts everything back when the plugin goes, and every mode but this one shows the text on the whole width.
    func testModesAndThePlugin() throws {
        try open(limited, width: 1440, height: 600)
        XCTAssertNotNil(tv.column)
        run("mode-source")
        XCTAssertNil(tv.column)
        XCTAssertEqual(x("# Heading"), 9, accuracy: 0.1)
        run("mode-split")
        XCTAssertNil(tv.column)
        run("mode-wysiwyg")
        XCTAssertNotNil(tv.column)
        runtime.disable(id)
        settle()
        XCTAssertNil(tv.column)
        XCTAssertTrue(editor.scrollView.rulersVisible)
        XCTAssertEqual(x("# Heading"), 9, accuracy: 0.1)
    }

    /// Without the limit nothing knows about the column.
    func testWithoutTheLimit() throws {
        try open(AppSettings(), width: 1440, height: 600)
        XCTAssertNil(tv.column)
        XCTAssertTrue(doc.hasTextColumn)
        XCTAssertEqual(x("Heading"), 9, accuracy: 0.1)
    }

    func testEditingAWideTable() throws {
        try open(limited, width: 2560, height: 700)
        let cell = range("a cell", 4)
        select(cell.location)
        XCTAssertNotNil(tv.tableCell)
        // Typing brings the whole cell into view: here it is there already.
        tv.scrollRangeToVisible(cell)
        settle()
        let top = tv.visibleRows().first!.range.location, y = editor.scrollView.contentView.bounds.minY
        for _ in 0..<5 {
            type("wider ")
            XCTAssertEqual(tv.visibleRows().first!.range.location, top)
            XCTAssertEqual(editor.scrollView.contentView.bounds.minY, y, accuracy: 1)
            XCTAssertEqual(widgets(.table)[0].midX, tv.visibleWidth / 2, accuracy: 1.5)
        }
    }

    /// In the middle of a long text: the row at the top is the same after every change, and none of them is an edit.
    func testTheTopRowStays() throws {
        let code = String(repeating: "c", count: 150)
        let text = (0..<120).map { n in
            "Paragraph \(n). " + String(repeating: "Some *more* words. ", count: n * 7 % 30) + (n % 5 == 0 ? "\n\n```\n\(code)\nshort \(n)\n```" : "")
        }.joined(separator: "\n\n")
        try open(text, size: NSSize(width: 1440, height: 500))
        app.setSetting("limitMarkdownWidth", .bool(true))
        let apply = { [self] (change: (AppController) -> Void) in
            change(app)
            editor.apply(settings: app.settings)
            settle()
        }
        apply { _ in }
        XCTAssertNotNil(tv.column)
        doc.undoManager.removeAllActions()
        editor.scroll(toY: tv.caretRect(at: range("Paragraph 60.").location)!.minY + 3)
        settle()
        let offset = tv.visibleRows().first!.range.location
        func check(_ what: String) {
            let top = tv.visibleRows().first!.range
            XCTAssertTrue(NSLocationInRange(offset, top), "\(what): \(top), not \(offset)")
        }
        for (key, value) in [("limitMarkdownWidth", JSONValue.bool(false)), ("limitMarkdownWidth", .bool(true)), ("markdownWidthUnit", .string("percent")),
                             ("markdownWidthPercent", .number(35)), ("fontSize", .number(16)), ("showInvisibles", .bool(true))] {
            apply { $0.setSetting(key, value) }
            check(key)
        }
        for mode in ["mode-source", "mode-wysiwyg"] {
            run(mode)
            try until { $0["formatted"] as? Bool == (mode == "mode-wysiwyg") || mode == "mode-source" }
            settle()
            check(mode)
        }
        // Into a block of code and out of it: its fences come and go, and the row with the cursor stays, as without the limit.
        for on in [true, false] {
            apply { $0.setSetting("limitMarkdownWidth", .bool(on)) }
            for part in ["short 60", "Paragraph 61.", "short 60"] {
                let at = range(part).location, y = { [self] in tv.caretRect(at: at)!.minY - tv.visibleRect.minY }, before = y()
                select(at)
                XCTAssertEqual(y(), before, accuracy: 1, "\(part), \(on)")
            }
        }
        XCTAssertFalse(doc.undoManager.canUndo)
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(tv.string, text)
    }

    /// Blocks far from the screen get their new place too.
    func testBlocksOffTheScreenFollowTheWidth() throws {
        let code = String(repeating: "c", count: 150)
        let text = "```\n\(code)\n```\n\n" + String(repeating: "word\n\n", count: 300) + "The end"
        try open(text, size: NSSize(width: 2560, height: 500))
        app.setSetting("limitMarkdownWidth", .bool(true))
        editor.apply(settings: app.settings)
        settle()
        let wide = x("ccc")
        editor.scroll(toY: tv.frame.height)
        settle()
        window.setContentSize(NSSize(width: 1000, height: 500))
        settle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        editor.scroll(toY: 0)
        settle()
        XCTAssertNotEqual(x("ccc"), wide)
        XCTAssertEqual(x("ccc"), try XCTUnwrap(tv.column).left + 0.92 * 13, accuracy: 0.5, "the padding of the block")
        XCTAssertEqual(rows(ofLine: 1).count, 2)
    }
}
