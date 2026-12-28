import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The column of formatted text (`limitMarkdownWidth`): where the text, the line numbers and the wide blocks stand.
final class TextColumnTests: DecorationTestCase {
    private let plugin = "test"

    private func limited(_ value: Int = 80, _ unit: AppSettings.MarkdownWidthUnit = .characters, _ change: (inout AppSettings) -> Void = { _ in }) -> AppSettings {
        var s = AppSettings()
        s.limitMarkdownWidth = true
        s.markdownWidthUnit = unit
        if unit == .characters { s.markdownWidthCharacters = value } else { s.markdownWidthPercent = value }
        change(&s)
        return s
    }

    /// In the monospaced font: its characters have one width.
    private func open(_ text: String, width: CGFloat, height: CGFloat = 600, _ s: AppSettings) {
        make(text, ext: "md", settings: s, size: NSSize(width: width, height: height))
        doc.formattedMonospaced = true
        doc.setTextColumn(true, plugin: plugin)
        settle()
        if s.wrapLines { XCTAssertEqual(tv.frame.width, tv.visibleWidth) }
    }

    private func apply(_ s: AppSettings) {
        editor.apply(settings: s)
        settle()
    }

    private func resize(_ width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: window.contentView!.frame.height))
        settle()
    }

    private func x(_ location: Int) -> CGFloat { tv.caretRect(at: location)?.minX ?? .nan }
    private func x(_ part: String) -> CGFloat { x(range(part).location) }
    private func drawn(line n: Int) -> [DrawnRow] { tv.drawnRows.filter { editor.lineIndex.line(at: $0.range.location) == n } }

    private func block(_ r: NSRange, wide: Bool = true) -> Decoration {
        var d = Decoration(.block, r)
        d.background = Decoration.Color.codeBackground.rawValue
        d.isWide = wide
        return d
    }

    private func mono(_ r: NSRange) -> Decoration {
        var d = Decoration(.style, r)
        d.styleFlags = Decoration.Styles.mono.rawValue
        return d
    }

    /// The colors of a row of pixels of the text view: x of the first and last one that is not the background.
    private func painted(atY y: CGFloat, from: CGFloat = 0, to: CGFloat? = nil) -> ClosedRange<CGFloat>? {
        let r = NSRect(x: 0, y: y.rounded(), width: tv.bounds.width, height: 1)
        guard let rep = tv.bitmapImageRepForCachingDisplay(in: r) else { return nil }
        tv.cacheDisplay(in: r, to: rep)
        let scale = CGFloat(rep.pixelsWide) / r.width, empty = rep.colorAt(x: 0, y: 0)
        let hits = (Int(from * scale)..<Int((to ?? r.width) * scale)).filter { rep.colorAt(x: $0, y: 0) != empty }
        guard let a = hits.first, let b = hits.last else { return nil }
        return CGFloat(a) / scale...CGFloat(b + 1) / scale
    }

    // MARK: The width

    func testEightyMonospacedCharacters() {
        for width in [1440, 2560, 3440] as [CGFloat] {
            for size in [13.0, 24] {
                for invisibles in [false, true] {
                    let line = String(repeating: "x", count: 80)
                    open("\(line)\n\(line)y\n\tz", width: width, limited { $0.fontSize = size; $0.showInvisibles = invisibles })
                    let what = "\(width), \(size), \(invisibles)"
                    XCTAssertEqual(drawn(line: 0).count, 1, what)
                    XCTAssertEqual(drawn(line: 1).count, 2, what)
                    let column = tv.column!
                    XCTAssertEqual(column.x + column.width / 2, width / 2, accuracy: 1, what)
                    XCTAssertEqual(x(0), column.x, accuracy: 0.5, what)
                    XCTAssertEqual(x("z") - x(0), 4 * tv.spaceWidth, accuracy: 0.1, "tabs stand where they do without a column")
                }
            }
        }
    }

    func testPercent() {
        for width in [1440, 3440] as [CGFloat] {
            open(String(repeating: "word ", count: 2_000), width: width, limited(60, .percent))
            let width = tv.visibleWidth // without the scroll bar
            XCTAssertEqual(tv.column!.width, 0.6 * width, accuracy: 1)
            XCTAssertEqual(tv.column!.x, 0.2 * width, accuracy: 1)
            XCTAssertEqual(x(0), 0.2 * width, accuracy: 1)
            let ends = tv.drawnRows.dropLast().map { x(NSMaxRange($0.range) - 1) }
            XCTAssertLessThanOrEqual(ends.max()!, 0.8 * width + 1)
            XCTAssertGreaterThan(ends.max()!, 0.8 * width - 60)
        }
    }

    static let russian = "Заметки часто растут сами собой: сначала это одна строка, потом список, а через месяц целая страница, которую "
        + "хочется прочитать спокойно и до конца. Длинные строки мешают: глаз теряет начало следующей, и приходится водить "
        + "пальцем по экрану. Поэтому книги набирают узкой колонкой, а газеты делят страницу на несколько частей."
    static let english = "Notes tend to grow on their own: first there is a single line, then a list, and a month later a whole page that "
        + "one would like to read calmly to the end. Long lines get in the way: the eye loses the start of the next one, and "
        + "you have to follow the text with a finger. That is why books are set in a narrow column of comfortable width."

    func testProportionalFont() {
        for text in [Self.russian, Self.english] {
            make([String](repeating: text, count: 3).joined(separator: " "), ext: "md", settings: limited(), size: NSSize(width: 1440, height: 600))
            doc.setTextColumn(true, plugin: plugin)
            settle()
            let full = tv.drawnRows.dropLast().map(\.range.length)
            XCTAssertGreaterThan(full.count, 5)
            let average = Double(full.reduce(0, +)) / Double(full.count)
            XCTAssertTrue((64...96).contains(average), "\(average) characters: \(text.prefix(20))")
        }
    }

    func testNarrowWindow() {
        open(String(repeating: "word ", count: 300), width: 600, limited())
        let column = tv.column!, numbers = editor.ruler.ruleThickness
        XCTAssertEqual(column.x, numbers + 9)
        XCTAssertEqual(column.x + column.width, 600 - 9)
        XCTAssertEqual(tv.frame.width, 600)
        XCTAssertFalse(editor.scrollView.hasHorizontalScroller)
        resize(300)
        XCTAssertEqual(tv.column!.x + tv.column!.width, tv.visibleWidth - 9)
    }

    // MARK: Without the limit

    func testOffMeansAsBefore() throws {
        let text = "one\n" + String(repeating: "word ", count: 300) + "\n\tend"
        make(text, ext: "md", size: NSSize(width: 1440, height: 600))
        doc.formattedMonospaced = true
        let places = (0..<tv.text.length).map(x), bounds = tv.textLayoutManager!.usageBoundsForTextContainer
        doc.setTextColumn(true, plugin: plugin)
        settle()
        XCTAssertNil(tv.column)
        XCTAssertEqual((0..<tv.text.length).map(x), places)
        for s in [limited(), limited(30, .percent), limited(60, .percent) { $0.wrapLines = false }, limited { $0.textMargin = 0 }] {
            apply(s)
            apply(AppSettings())
            XCTAssertNil(tv.column)
            XCTAssertEqual((0..<tv.text.length).map(x), places)
            XCTAssertEqual(tv.textLayoutManager!.usageBoundsForTextContainer, bounds)
            XCTAssertTrue(editor.scrollView.rulersVisible)
            XCTAssertTrue(tv.textContainer!.widthTracksTextView)
            XCTAssertEqual(tv.textContainerInset.width + tv.textContainer!.lineFragmentPadding, 9)
        }
        // The plugin goes: the normal look and the numbers are back.
        apply(limited())
        XCTAssertNotNil(tv.column)
        XCTAssertFalse(editor.scrollView.rulersVisible)
        doc.pluginRemoveDecorations(of: plugin)
        settle()
        XCTAssertNil(tv.column)
        XCTAssertEqual((0..<tv.text.length).map(x), places)
        XCTAssertTrue(editor.scrollView.rulersVisible)
    }

    func testLinesThatDoNotWrapHaveNoColumn() {
        open(String(repeating: "x", count: 300), width: 1000, limited { $0.wrapLines = false })
        XCTAssertNil(tv.column)
        XCTAssertEqual(x(0), 9)
        XCTAssertTrue(editor.scrollView.hasHorizontalScroller)
        XCTAssertGreaterThan(tv.frame.width, 2000)
        apply(limited())
        XCTAssertNotNil(tv.column)
        XCTAssertGreaterThan(drawn(line: 0).count, 2)
        XCTAssertEqual(tv.frame.width, 1000)
        apply(limited { $0.wrapLines = false })
        XCTAssertNil(tv.column)
        XCTAssertEqual(x(0), 9)
        XCTAssertEqual(drawn(line: 0).count, 1)
    }

    // MARK: Line numbers

    func testNumbersStandAtTheColumnAndDoNotMoveTheText() throws {
        open("one\ntwo\nthree", width: 1440, limited())
        let place = x(0), y = tv.drawnRows[1].minY + tv.drawnRows[1].height / 2
        let number = try XCTUnwrap(painted(atY: y, to: place - 2))
        XCTAssertEqual(number.upperBound, place - 17, accuracy: 3)
        apply(limited { $0.showLineNumbers = false })
        XCTAssertEqual(x(0), place)
        XCTAssertNil(painted(atY: y, to: place - 2))
        apply(limited())
        XCTAssertEqual(x(0), place)
        // A double click there selects the line, as in the ruler.
        let at = tv.convert(NSPoint(x: number.lowerBound + 1, y: y), to: nil)
        let click = NSEvent.mouseEvent(with: .leftMouseDown, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 2, pressure: 1)!
        tv.mouseDown(with: click)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 4, length: 4))
    }

    /// Next to a row is the same as at its start or end.
    func testBlankSpaceBelongsToTheRow() {
        open("one\ntwo\nthree", width: 1440, limited())
        let row = tv.drawnRows[1], y = row.minY + row.height / 2
        XCTAssertEqual(tv.characterIndexForInsertion(at: NSPoint(x: 1400, y: y)), 7)
        XCTAssertEqual(tv.characterIndexForInsertion(at: NSPoint(x: 5, y: y)), 4)
        XCTAssertEqual(tv.characterIndexForInsertion(at: NSPoint(x: tv.column!.x - 30, y: y)), 4)
    }

    // MARK: Wide blocks

    func testWideCode() throws {
        let code = String(repeating: "c", count: 150)
        open("before\n\(code)\n\tcode\nafter", width: 2560, limited())
        let r = NSUnionRange(range(code), range("\tcode"))
        set([block(r), mono(r)])
        let column = tv.column!, right = x(NSMaxRange(range(code)))
        XCTAssertEqual(drawn(line: 1).count, 1)
        XCTAssertEqual((x(range(code).location) + right) / 2, 1280, accuracy: 33, "in the middle, up to a step of the width")
        XCTAssertLessThan(x(range(code).location), column.x)
        XCTAssertEqual(x("before"), column.x, accuracy: 0.5)
        XCTAssertEqual(x("after"), column.x, accuracy: 0.5)
        XCTAssertEqual(x("code\nafter") - x(range(code).location), 4 * tv.spaceWidth, accuracy: 0.1)
        // The background goes around the block, not to the edge of the window; the number is left of it.
        let row = drawn(line: 2)[0], left = x(range(code).location)
        let background = try XCTUnwrap(painted(atY: row.maxY - 1, from: left - 8))
        XCTAssertEqual(background.lowerBound, left - 5, accuracy: 1)
        XCTAssertLessThan(background.upperBound, right + 64 + 6)
        let number = try XCTUnwrap(painted(atY: row.minY + row.height / 2, to: left - 6))
        XCTAssertEqual(number.upperBound, left - 17, accuracy: 3)
        // Not wider than the column: at its left edge.
        set([block(range("before")), mono(range("before")), block(r, wide: false), mono(r)])
        XCTAssertEqual(x("before"), column.x, accuracy: 0.5)
        XCTAssertEqual(drawn(line: 1).count, 2)
    }

    /// Wider than the window: from margin to margin, and it wraps.
    func testTooWideCode() {
        let code = String(repeating: "c", count: 400)
        open("before\n\(code)", width: 1440, limited())
        set([block(range(code)), mono(range(code))])
        XCTAssertEqual(x(range(code).location), tv.column!.left, accuracy: 0.5)
        XCTAssertGreaterThan(drawn(line: 1).count, 1)
        resize(3600)
        XCTAssertEqual(drawn(line: 1).count, 1)
        resize(1440)
        XCTAssertEqual(x(range(code).location), tv.column!.left, accuracy: 0.5)
    }

    func testTypingInTheLongestLineOfCode() {
        let code = String(repeating: "c", count: 150), above = [String](repeating: "above", count: 100).joined(separator: "\n")
        open("\(above)\n\(code)\nshort\nafter\n\(above)", width: 2560, height: 400, limited())
        let r = NSUnionRange(range(code), range("short"))
        set([block(r), mono(r)])
        select(NSMaxRange(range(code)))
        tv.scrollRangeToVisible(tv.selectedRange())
        settle()
        let top = tv.visibleRows().first!.range.location, y = editor.scrollView.contentView.bounds.minY
        for _ in 0..<12 {
            type("c")
            XCTAssertEqual(x("short"), x(range(code).location), "the lines of a block stand together")
            XCTAssertEqual(tv.visibleRows().first!.range.location, top)
            XCTAssertEqual(editor.scrollView.contentView.bounds.minY, y)
            XCTAssertEqual(drawn(line: 100).count, 1)
        }
    }

    func testWideWidgets() throws {
        open("before\nimage\nafter", width: 2560, limited())
        var d = widget(.custom, range("image"), height: 50, width: 1200)
        d.isWide = true
        let at = { try XCTUnwrap(self.editor.decorations.rect(of: XCTUnwrap(self.drawn(line: 1).first?.look?.widgets.first), inParagraphAt: 7)) }
        set([d])
        XCTAssertEqual(try at().width, 1200)
        XCTAssertEqual(try at().midX, 1280, accuracy: 1)
        // Without the mark, and wider than the window.
        d.isWide = false
        set([d])
        XCTAssertEqual(try at().minX, tv.column!.x, accuracy: 0.5)
        XCTAssertEqual(try at().width, tv.column!.width)
        d.isWide = true
        set([d])
        resize(900)
        XCTAssertEqual(try at().minX, tv.column!.left, accuracy: 0.5)
        XCTAssertEqual(try at().width, tv.column!.room, accuracy: 0.5)
        // No width: to the end of the row.
        d.widgetWidth = 0
        set([d])
        XCTAssertEqual(try at().minX, tv.column!.x, accuracy: 0.5)
        XCTAssertEqual(try at().width, tv.column!.width, accuracy: 0.5)
    }

    /// Without wrapping TextKit sees no other width, whatever the window is.
    func testWidgetsFollowTheWindowWithoutWrapping() throws {
        var s = AppSettings()
        s.wrapLines = false
        make("before\nimage\nafter", ext: "md", settings: s, size: NSSize(width: 1200, height: 400))
        let at = { try XCTUnwrap(self.editor.decorations.rect(of: XCTUnwrap(self.drawn(line: 1).first?.look?.widgets.first), inParagraphAt: 7)) }
        for width in [0, 5_000] as [Float] {
            set([widget(.custom, range("image"), height: 50, width: width)])
            apply(s)
            resize(1200)
            let wide = try at()
            XCTAssertEqual(wide.maxX, tv.visibleWidth - 9, accuracy: 1)
            s.textMargin = 300
            apply(s)
            XCTAssertEqual(try at().maxX, tv.visibleWidth - 300, accuracy: 1)
            s.textMargin = 9
            apply(s)
            resize(700)
            XCTAssertEqual(try at().maxX, tv.visibleWidth - 9, accuracy: 1)
        }
    }

    // MARK: What stays

    func testTheTopRowStays() {
        let text = (0..<400).map { "\($0) " + String(repeating: "word ", count: $0 * 13 % 90) }.joined(separator: "\n")
        open(text, width: 1440, height: 500, limited())
        editor.scroll(toY: tv.frame.height / 2)
        settle()
        let offset = tv.visibleRows().first!.range.location
        doc.undoManager.removeAllActions()
        func check(_ what: String) {
            XCTAssertTrue(NSLocationInRange(offset, tv.visibleRows().first!.range), "\(what): \(tv.visibleRows().first!.range), not \(offset)")
        }
        let steps: [(String, AppSettings)] = [("off", AppSettings()), ("on", limited()), ("60 %", limited(60, .percent)), ("30 %", limited(30, .percent)),
                                              ("120", limited(120)), ("font", limited(120) { $0.fontSize = 18 }), ("no numbers", limited(120) { $0.showLineNumbers = false }),
                                              ("margin", limited(120) { $0.textMargin = 300 }), ("no wrapping", limited { $0.wrapLines = false }), ("wrapping", limited())]
        for (what, s) in steps {
            apply(s)
            check(what)
        }
        for width in [1000, 700, 500, 1440, 2560] as [CGFloat] {
            resize(width)
            check("\(width)")
        }
        doc.setTextColumn(false, plugin: plugin)
        settle()
        check("source")
        doc.setTextColumn(true, plugin: plugin)
        settle()
        check("formatted")
        // Each mode has its own font.
        doc.formattedMonospaced = false
        settle()
        check("the main font")
        for s in [limited(), AppSettings()] {
            apply(s)
            for on in [false, true, false, true] {
                doc.setTextColumn(on, plugin: plugin)
                settle()
                check("\(on), \(s.limitMarkdownWidth)")
            }
        }
        XCTAssertFalse(doc.undoManager.canUndo)
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(tv.string, text)
    }

    /// The font and the column change together: the text is changed no more often than for another font alone.
    func testTheFontChangesWithTheColumn() throws {
        for s in [limited(), AppSettings()] {
            make((0..<50).map { "line \($0)" }.joined(separator: "\n"), ext: "md", settings: s)
            var edits = 0
            let whole = NSRange(location: 0, length: tv.text.length)
            let seen = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: tv.textStorage, queue: nil) {
                if ($0.object as? NSTextStorage)?.editedRange == whole { edits += 1 }
            }
            defer { NotificationCenter.default.removeObserver(seen) }
            doc.monospaced = false
            let once = edits
            XCTAssertGreaterThan(once, 0)
            doc.monospaced = true
            for on in [true, false] {
                edits = 0
                doc.setTextColumn(on, plugin: plugin)
                XCTAssertEqual(edits, once, "\(on)")
                let font = EditorController.font(s, monospaced: !on)
                XCTAssertEqual(tv.font, font)
                XCTAssertEqual(tv.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, font)
                XCTAssertEqual(tv.column?.width, on && s.limitMarkdownWidth ? TextColumn.width(of: 80, in: font) : nil)
            }
        }
    }

    func testResizingLaysOutOnlyTheScreen() {
        open((0..<5_000).map { "\($0) " + String(repeating: "word ", count: 40) }.joined(separator: "\n"), width: 1440, limited())
        InvisiblesLayoutFragment.layouts = 0
        resize(1500)
        resize(1400)
        XCTAssertLessThan(InvisiblesLayoutFragment.layouts, 300, "80 characters fit in all of these windows")
        apply(limited(60, .percent))
        InvisiblesLayoutFragment.layouts = 0
        resize(1500)
        XCTAssertLessThan(InvisiblesLayoutFragment.layouts, 300)
    }

    // MARK: Measuring

    func testLineMeasure() {
        let mono = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), w = ("0" as NSString).size(withAttributes: [.font: mono]).width
        func widest(_ s: String, _ font: NSFont = mono, enough: CGFloat = 5_000) -> CGFloat {
            LineMeasure(font: font, tab: 4 * w).widest(in: s as NSString, NSRange(location: 0, length: s.utf16.count), enough: enough)
        }
        XCTAssertEqual(widest("a\nabc\r\nab\rx"), 3 * w, accuracy: 0.01)
        XCTAssertEqual(widest("\tab\n\t\ta"), 9 * w, accuracy: 0.01)
        XCTAssertEqual(widest("ab\tc"), 5 * w, accuracy: 0.01)
        XCTAssertEqual(widest("привет"), 6 * w, accuracy: 0.01)
        XCTAssertEqual(widest(String(repeating: "x", count: 9_000), enough: 700), 700)
        XCTAssertEqual(widest(""), 0)
        // The same as TextKit in a proportional font, up to the kerning.
        let font = NSFont.systemFont(ofSize: 13)
        for s in ["The quick brown fox", "Съешь ещё этих булок", "日本語 😀 e\u{301}"] {
            let exact = (s as NSString).size(withAttributes: [.font: font]).width
            XCTAssertEqual(widest(s, font), exact, accuracy: exact * 0.05, s)
        }
    }

    /// Lines with emoji and hieroglyphs are typeset, but after a key only the one that has changed.
    func testLineMeasureTypesetsOnlyTheChangedLine() {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), measure = LineMeasure(font: font, tab: 32)
        var lines = (0..<1_000).map { "let a\($0) = \"日本語 😀\"\t// \($0)" }
        func widest() -> CGFloat {
            let s = lines.joined(separator: "\n") as NSString
            let known = measure.widest(in: s, NSRange(location: 0, length: s.length), enough: 5_000)
            XCTAssertEqual(known, LineMeasure(font: font, tab: 32).widest(in: s, NSRange(location: 0, length: s.length), enough: 5_000))
            return known
        }
        let before = widest()
        XCTAssertEqual(measure.typesetLines, 1_000)
        for n in 1...5 {
            lines[500] += "語"
            _ = widest()
            XCTAssertEqual(measure.typesetLines, 1_000 + n)
        }
        lines[500] += String(repeating: "語", count: 50)
        XCTAssertGreaterThan(widest(), before)
        lines[500] = "short"
        XCTAssertEqual(widest(), before, "and the longest line may get shorter")
    }
}
