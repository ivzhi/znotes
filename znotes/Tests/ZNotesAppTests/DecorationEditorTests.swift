import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Decorations of plugins in the real editor: what TextKit draws, where the caret goes, and what stays as it was. The rules
/// of the store itself are in `DecorationStoreTests`; the way from a plugin to the editor in `PluginDecorationTests`.
final class DecorationEditorTests: DecorationTestCase {
    // MARK: 1–3, 13. What is revealed

    /// 1. The whole block of code shows its fences while the caret is anywhere in it.
    func testRevealRangeOfACodeBlock() {
        make("a\n```\none\ntwo\n```\nb")
        let whole = NSUnionRange(range("```"), range("```", 1))
        set([Decoration(.hide, range("```"), reveal: .inside(whole)), Decoration(.hide, range("```", 1), reveal: .inside(whole))])
        XCTAssertEqual(shownText, "a\n\none\ntwo\n\nb")
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [0, 2, 3, 5], "a line with nothing left takes no place")
        select(range("two").location + 1)
        XCTAssertEqual(shownText, tv.string, "both fences")
        select(range("one").location)
        XCTAssertEqual(shownText, tv.string)
        select(tv.text.length)
        XCTAssertEqual(shownText, "a\n\none\ntwo\n\nb")
    }

    /// 1. An empty `reveal_range` is the line of the decoration.
    func testMarkersHideOffTheCaretLine() {
        make("**a** b\nc", caret: 9)
        set([Decoration(.hide, range("**"), reveal: .onItsLines), Decoration(.hide, range("**", 1), reveal: .onItsLines)])
        XCTAssertEqual(shownText, "a b\nc")
        select(7)
        XCTAssertEqual(shownText, "**a** b\nc")
    }

    /// 2. Even those that never reveal.
    func testBlockSelectionAndSeveralCaretsRevealTheirLines() {
        make("**a\n**b\n**c\n**d", caret: 15)
        set((0..<3).map { Decoration(.hide, range("**", $0)) } + [widget(.checkbox, range("**", 3))])
        XCTAssertEqual(shownText, "a\nb\nc\n▢d")
        select(2)
        XCTAssertEqual(shownText, "a\nb\nc\n▢d", "one caret reveals nothing without the flag")
        tv.setBlock(BlockSelection(anchorLine: 1, anchorColumn: 0, headLine: 3, headColumn: 1))
        settle()
        XCTAssertEqual(shownText, "a\n**b\n**c\n**d")
        tv.collapseMultiSelection()
        settle()
        XCTAssertEqual(shownText, "a\nb\nc\n▢d")
        select(2)
        tv.addCaret(at: 10)
        settle()
        XCTAssertEqual(shownText, "**a\nb\n**c\n▢d")
    }

    /// 3.
    func testRuleShowsItsSourceOnTheCaretLine() {
        make("a\n---\nb")
        set([widget(.rule, range("---"), reveal: .onItsLines)])
        XCTAssertEqual(shownText, "a\n▢\nb")
        select(3)
        XCTAssertEqual(shownText, "a\n---\nb")
        select(6)
        XCTAssertEqual(shownText, "a\n▢\nb")
    }

    /// 13. Only the lines of both ends; the same with a match of a search.
    func testSelectionRevealsTheLinesOfItsEnds() {
        make((1...6).map { "**\($0)" }.joined(separator: "\n"))
        set((0..<6).map { Decoration(.hide, range("**", $0), reveal: .onItsLines) })
        select(range("2").location, range("5").location - range("2").location)
        XCTAssertEqual(shownText, "1\n**2\n3\n4\n**5\n6")
        select(range("3").location, 1) // as the search panel does
        XCTAssertEqual(shownText, "1\n2\n**3\n4\n5\n6")
    }

    // MARK: 4. The caret and what is hidden

    func testOnlyArrowsGoOverHiddenText() {
        make("a**b**c d")
        set([Decoration(.hide, range("**")), Decoration(.hide, range("**", 1))])
        var places: [Int] = []
        for _ in 0..<5 { press(#selector(NSResponder.moveRight(_:))); places.append(tv.selectedRange().location) }
        XCTAssertEqual(places, [1, 3, 4, 6, 7], "both edges, never inside")
        places = []
        for _ in 0..<5 { press(#selector(NSResponder.moveLeft(_:))); places.append(tv.selectedRange().location) }
        XCTAssertEqual(places, [6, 4, 3, 1, 0])
    }

    func testShiftedArrowsSelectHiddenTextWhole() {
        make("a**b")
        set([Decoration(.hide, range("**"))])
        select(1)
        press(#selector(NSResponder.moveRightAndModifySelection(_:)))
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 1, length: 2))
        select(4)
        press(#selector(NSResponder.moveLeftAndModifySelection(_:)))
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 3, length: 1))
        press(#selector(NSResponder.moveLeftAndModifySelection(_:)))
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 1, length: 3))
        press(#selector(NSResponder.moveRightAndModifySelection(_:)))
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 3, length: 1), "and back, the anchor stays")
    }

    /// A search, ⌘L and `set_selection` go exactly where they were told.
    func testEverythingElseSelectsExactly() {
        make("one\na****b")
        set([Decoration(.hide, range("****"))])
        editor.goTo(line: 2, column: 4)
        settle()
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 7, length: 0), "⌘L")
        doc.pluginSetSelection([NSRange(location: 6, length: 2)])
        settle()
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 6, length: 2), "set_selection")
        tv.setSelectedRange(NSRange(location: 6, length: 1)) // as the search panel does
        settle()
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 6, length: 1))
        type("x")
        XCTAssertEqual(tv.string, "one\na*x**b", "typing goes there, too")
    }

    func testMousePutsTheCaretAtAnEdgeOfHiddenText() {
        make("ab****cd\nx")
        set([Decoration(.hide, range("****"))])
        drag([point(6, dx: 0)])
        XCTAssertTrue([2, 6].contains(tv.selectedRange().location), "\(tv.selectedRange())")
        drag([point(0, dx: 0), point(7, dx: 0)])
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 7))
        drag([point(7, dx: 1)], clicks: 1)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 7, length: 0))
    }

    // MARK: 5. Widgets with a height

    /// The first line keeps the height, the others have neither a height nor a number.
    func testWidgetOfSeveralLinesTakesItsHeight() {
        make("a\n1\n2\n3\n4\n5\nb\nc")
        let row = y(ofLine: 2) - y(ofLine: 1), table = NSRange(location: 2, length: 9)
        set([widget(.custom, table, height: 80)])
        XCTAssertEqual(y(ofLine: 6) - y(ofLine: 1), 80, accuracy: 0.5)
        XCTAssertEqual(y(ofLine: 7) - y(ofLine: 6), row, accuracy: 0.5)
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [0, 1, 6, 7], "one number for the five lines")
        XCTAssertEqual(shownText, "a\n▢b\nc")
        set([])
        XCTAssertEqual(y(ofLine: 6) - y(ofLine: 1), 5 * row, accuracy: 0.5)
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), Array(0...7))
    }

    /// The background and the font of the source are not drawn around a view that stands for it, and they come back with it.
    func testNothingIsDrawnUnderAView() {
        make("a\n```\ncode\n```\nb")
        let block = range("```\ncode\n```")
        var view = widget(.custom, block, height: 80)
        view.reveal = .inside(block)
        var background = Decoration(.block, block)
        background.background = Decoration.Color.codeBackground.rawValue
        set([view, background])
        XCTAssertTrue(tv.drawnRows.allSatisfy { $0.look?.blocks.isEmpty ?? true })
        tv.setSelectedRange(NSRange(location: block.location, length: 0))
        settle()
        XCTAssertEqual(tv.drawnRows.filter { $0.look?.blocks.isEmpty == false }.count, 3)
        XCTAssertTrue(tv.drawnRows.allSatisfy { $0.look?.widgets.isEmpty ?? true })
    }

    /// The last lines of such a widget take no place: the caret would not be seen there.
    func testCaretIsSeenAroundAWidgetOfSeveralLines() {
        make("a\n1\n2\n3\nb")
        let table = range("1\n2\n3"), below = range("b").location
        set([widget(.custom, table, height: 80)])
        func expect(_ at: Int, _ what: String, line: UInt = #line) {
            XCTAssertEqual(tv.selectedRange(), NSRange(location: at, length: 0), what, line: line)
            XCTAssertGreaterThan(tv.caretRect(at: tv.selectedRange().location)?.height ?? 0, 5, what, line: line)
        }
        for key in [#selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveDown(_:))] {
            select(table.location)
            press(key)
            expect(below, "\(key)")
        }
        for key in [#selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveUp(_:))] {
            select(below)
            press(key)
            expect(table.location, "\(key)")
        }
        select(table.location)
        press(#selector(NSResponder.moveDownAndModifySelection(_:)))
        XCTAssertEqual(tv.selectedRange(), NSRange(location: table.location, length: below - table.location))
        select(0)
        let row = tv.drawnRows.first { $0.range.location == table.location }!
        for x in [30, 550] as [CGFloat] {
            drag([NSPoint(x: x, y: row.minY + 40)])
            expect(table.location, "click at \(x)")
        }
        // Exactly where it was told to.
        select(NSMaxRange(table))
        XCTAssertEqual(tv.selectedRange().location, NSMaxRange(table))
    }

    func testCaretGoesOverALineThatIsHiddenWhole() {
        make("a\n```\nb\n```")
        set([Decoration(.hide, range("```"), reveal: .never), Decoration(.hide, range("```", 1), reveal: .never)])
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(tv.selectedRange().location, range("b").location)
        press(#selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(tv.selectedRange().location, 1)
        // Nothing is seen below: the end of the text can be reached all the same.
        select(range("b").location + 1)
        press(#selector(NSResponder.moveRight(_:)))
        XCTAssertEqual(tv.selectedRange().location, tv.text.length)
        // Revealed by the caret, the line is a place for it.
        set([Decoration(.hide, range("```"), reveal: .onItsLines)])
        select(0)
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(tv.selectedRange().location, range("```").location)
        XCTAssertGreaterThan(tv.caretRect(at: tv.selectedRange().location)?.height ?? 0, 5)
    }

    /// TextKit corrects the heights above the screen also in the layouts after the one for the new width.
    func testTopRowKeepsItsPlaceWhenTheWidthChanges() {
        for hasWidgets in [true, false] {
            let long = String(repeating: "word and word ", count: 20)
            make((0..<200).map { "\($0) \(long)" }.joined(separator: "\n"), size: NSSize(width: 500, height: 400))
            set(!hasWidgets ? [] : stride(from: 3, to: 200, by: 7).map {
                widget(id: UInt64($0), .custom, editor.lineIndex.contentRange(ofLine: $0), height: 90)
            })
            editor.scroll(toY: tv.frame.height / 2)
            settle()
            editor.scroll(toY: tv.visibleRows().first!.minY + 5)
            settle()
            let offset = tv.visibleRows().first!.range.location
            for width in [700, 900, 600, 1000, 500] as [CGFloat] {
                window.setContentSize(NSSize(width: width, height: 400))
                window.layoutIfNeeded()
                for when in ["at once", "later", "after more layouts"] {
                    let row = tv.drawnRows.first { NSLocationInRange(offset, $0.range) }
                    XCTAssertEqual(tv.visibleRect.minY - (row?.minY ?? 0), 5, accuracy: 1, "\(width), widgets: \(hasWidgets), \(when)")
                    settle()
                    if when == "later" { tv.needsLayout = true; settle() }
                }
            }
        }
    }

    func testWidgetOfOneLineTakesItsHeight() {
        make("a\n---\nb")
        for height in [80, 5] as [Float] {
            set([widget(.rule, range("---"), height: height)])
            XCTAssertEqual(y(ofLine: 2) - y(ofLine: 1), CGFloat(height), accuracy: 0.5)
        }
    }

    // MARK: A text in place of the source

    private func label(_ text: String, _ r: NSRange, reveal: Decoration.Reveal = .onItsLines) -> Decoration {
        var d = widget(.text, r, reveal: reveal)
        d.text = text
        d.styleFlags = Decoration.Styles.bold.rawValue
        d.foreground = Decoration.Color.important.rawValue
        return d
    }

    /// As wide as its text in the font of the line, and the line is as high as without it.
    func testTextWidgetHasTheWidthOfItsText() throws {
        make("> [!X] end\nb\nc", caret: 14)
        let row = y(ofLine: 1) - y(ofLine: 0), plain = try XCTUnwrap(attribute(.font, at: 0, as: NSFont.self))
        let mark = range("[!X]"), left = try XCTUnwrap(tv.caretRect(at: mark.location)).minX
        for (text, flags) in [("Важно", Decoration.Styles.bold), ("Очень длинная подпись", [])] {
            var d = label(text, mark)
            d.styleFlags = flags.rawValue
            set([d])
            XCTAssertEqual(shownText, "> ▢ end\nb\nc")
            let shown = try XCTUnwrap(paragraph(at: 0)?.look?.widgets.first?.text)
            XCTAssertEqual(shown.string, text)
            XCTAssertEqual(shown.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemPurple)
            let font = try XCTUnwrap(shown.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(font.pointSize, plain.pointSize)
            XCTAssertEqual(font.fontDescriptor.symbolicTraits.contains(.bold), flags == .bold)
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            XCTAssertEqual(try XCTUnwrap(tv.caretRect(at: NSMaxRange(mark))).minX - left, width, accuracy: 1.5)
            XCTAssertEqual(y(ofLine: 1) - y(ofLine: 0), row, accuracy: 0.5)
        }
    }

    /// It is drawn where its source was, in its color, on the baseline of the line and not cut.
    func testTextWidgetIsDrawn() throws {
        make("HHHH HHHH\nb", caret: 11)
        let line = try XCTUnwrap(tv.caretRect(at: 0)), before = Picture(tv)
        /// Top and bottom of what is drawn in this part of the line, and whether some of it is purple.
        func ink(_ p: Picture, _ from: CGFloat, _ to: CGFloat) -> (top: CGFloat, bottom: CGFloat, purple: Bool)? {
            var rows: [CGFloat] = [], purple = false
            for y in stride(from: line.minY, to: line.maxY, by: 0.5) {
                for x in stride(from: from, to: to, by: 0.5) {
                    let c = p.color(x, y)
                    guard c.brightnessComponent < 0.7 || c.saturationComponent > 0.4 else { continue }
                    rows.append(y)
                    if c.redComponent - c.greenComponent > 0.3, c.blueComponent - c.greenComponent > 0.3 { purple = true }
                }
            }
            return rows.isEmpty ? nil : (rows.min()!, rows.max()!, purple)
        }
        let middle = try XCTUnwrap(tv.caretRect(at: 4)).minX
        let old = try XCTUnwrap(ink(before, line.minX + 1, middle))
        XCTAssertFalse(old.purple)
        set([label("HHHH", NSRange(location: 0, length: 4))])
        let new = try XCTUnwrap(ink(Picture(tv), line.minX + 1, middle))
        XCTAssertTrue(new.purple)
        XCTAssertEqual(new.top, old.top, accuracy: 1)
        XCTAssertEqual(new.bottom, old.bottom, accuracy: 1)
    }

    /// The caret on the line shows the source; a click puts it there. Copying and searching know nothing of the text.
    func testTextWidgetIsOnlyShown() throws {
        make("> [!NOTE]\n> a\nb", caret: 15)
        let mark = range("[!NOTE]")
        set([label("Примечание", mark)])
        XCTAssertEqual(shownText, "> ▢\n> a\nb")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        tv.setSelectedRange(NSRange(location: 0, length: tv.text.length))
        XCTAssertTrue(tv.writeSelection(to: board, types: tv.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), "> [!NOTE]\n> a\nb")
        select(15)
        let search = try TextSearch(pattern: "[!NOTE]", replacement: "", options: SearchOptions(caseSensitive: true, wholeWord: false, regex: false))
        XCTAssertEqual(search.matches(in: tv.text), [mark])
        // In the middle of the text.
        let from = try XCTUnwrap(tv.caretRect(at: mark.location)), to = try XCTUnwrap(tv.caretRect(at: NSMaxRange(mark)))
        XCTAssertGreaterThan(to.minX - from.minX, 40)
        drag([NSPoint(x: (from.minX + to.minX) / 2, y: from.midY)])
        XCTAssertTrue([mark.location, NSMaxRange(mark)].contains(tv.selectedRange().location), "\(tv.selectedRange())")
        XCTAssertEqual(shownText, tv.string, "the source is on the line of the caret")
        XCTAssertFalse(doc.isDirty)
    }

    /// A text wider than the window takes one row and does not push the rest of the line away for good.
    func testTextWidgetInANarrowWindow() throws {
        make("[!X] end\nb", caret: 9, size: NSSize(width: 200, height: 300))
        set([label(String(repeating: "word ", count: 40), range("[!X]"))])
        XCTAssertLessThanOrEqual(try XCTUnwrap(tv.caretRect(at: 4)).minX, tv.bounds.maxX)
        XCTAssertLessThan(y(ofLine: 1) - y(ofLine: 0), 60)
    }

    // MARK: 6. Edits before the plugin answers

    func testEditInsideADecoration() {
        make("one two\nthree **four**\n[ ] five", caret: 2)
        var bold = Decoration(.style, range("one two"))
        bold.styleFlags = Decoration.Styles.bold.rawValue
        var quote = Decoration(.block, range("one two"))
        quote.bar = Decoration.Color.quoteBar.rawValue
        set([bold, quote, Decoration(.hide, range("**"), reveal: .never), Decoration(.hide, range("**", 1)), widget(.checkbox, range("[ ]"))])
        type("XY")
        XCTAssertEqual(tv.string, "onXYe two\nthree **four**\n[ ] five")
        for i in 0..<9 { XCTAssertTrue(attribute(.font, at: i, as: NSFont.self)?.fontDescriptor.symbolicTraits.contains(.bold) == true, "bold \(i)") }
        XCTAssertEqual(paragraph(at: 0)?.look?.blocks.count, 1)
        XCTAssertEqual(shownText, "onXYe two\nthree four\n▢ five")
        select(range("**").location + 1)
        type("-")
        XCTAssertEqual(shownText, "onXYe two\nthree *-*four\n▢ five", "only the marker that was edited")
        select(range("[ ]").location + 1, 1)
        type("x")
        XCTAssertEqual(shownText, "onXYe two\nthree *-*four\n[x] five")
    }

    /// IVZH-406: a letter typed right after a new layer, before anything is drawn. TextKit had not finished with the changed
    /// look, took both for one edit and put the caret after all of it: on the next line.
    func testCaretStaysWhenALetterComesRightAfterALayer() throws {
        make("one two\nthree\nfour", caret: 3)
        for (i, letter) in "abcd".enumerated() {
            var style = Decoration(.style, NSRange(location: 0, length: editor.lineIndex.contentRange(ofLine: 0).length))
            style.styleFlags = (i % 2 == 0 ? Decoration.Styles.bold : .italic).rawValue
            try doc.pluginSetDecorations([style], layer: .init(plugin: "test", layer: 0), revision: doc.revision)
            grouped { tv.insertText(String(letter), replacementRange: tv.selectedRange()) }
            XCTAssertEqual(tv.selectedRange(), NSRange(location: 4 + i, length: 0), "after \(letter)")
        }
        settle()
        XCTAssertEqual(tv.string, "oneabcd two\nthree\nfour")
        XCTAssertTrue(attribute(.font, at: 5, as: NSFont.self)?.fontDescriptor.symbolicTraits.contains(.italic) == true)
    }

    /// The same when the letter itself changes the look: it takes a marker apart.
    func testCaretStaysWhenALetterBreaksAMarker() {
        make("one **two** three\nfour\nfive")
        set([Decoration(.hide, range("**"), reveal: .never), Decoration(.hide, range("**", 1), reveal: .never)])
        select(range("**").location + 1)
        for (i, letter) in "abcd".enumerated() {
            grouped { tv.insertText(String(letter), replacementRange: tv.selectedRange()) }
            XCTAssertEqual(tv.selectedRange(), NSRange(location: 6 + i, length: 0), "after \(letter)")
        }
        settle()
        XCTAssertEqual(tv.string, "one *abcd*two** three\nfour\nfive")
        XCTAssertEqual(shownText, "one *abcd*two three\nfour\nfive")
    }

    // MARK: 8. Nothing jumps

    func testNothingIsRevealedWhileTheMouseButtonIsDown() {
        make("**a**\n**b**\n**c**\nd", caret: 18)
        set((0..<6).map { Decoration(.hide, range("**", $0), reveal: .onItsLines) })
        var seen: [String] = []
        window.onNext = { [unowned self] in seen.append(shownText) }
        drag([point(2), point(8), point(14)])
        XCTAssertGreaterThanOrEqual(seen.count, 2)
        XCTAssertEqual(Set(seen), ["a\nb\nc\nd"], "while the button is down")
        XCTAssertNotEqual(shownText, "a\nb\nc\nd", "after it is released")
        XCTAssertGreaterThan(tv.selectedRange().length, 0)
    }

    /// Heights above the caret change when a layer comes, goes and is revealed.
    func testCaretLineKeepsItsPlaceOnTheScreen() {
        make((0..<200).map { "line \($0)" }.joined(separator: "\n"))
        let caretLine = 60
        select(editor.lineIndex.start(ofLine: caretLine))
        editor.scrollRow(at: tv.selectedRange().location) { $0.minY - 150 }
        settle()
        let before = y(ofLine: caretLine)
        XCTAssertEqual(before, 150, accuracy: 1)
        let above = editor.lineIndex.contentRange(ofLine: caretLine - 3)
        set([widget(.custom, above, height: 90)])
        XCTAssertEqual(y(ofLine: caretLine), before, accuracy: 1, "a widget came")
        set([widget(.custom, above, height: 40)])
        XCTAssertEqual(y(ofLine: caretLine), before, accuracy: 1, "and changed its height")
        set([])
        XCTAssertEqual(y(ofLine: caretLine), before, accuracy: 1, "and went")
    }

    // MARK: 9, 10. Blocks and styles

    /// Two quotes in each other: two bars, the text to the right of both.
    func testNestedBlocksHaveABarEach() {
        make("plain\nquoted")
        let x = tv.caretRect(at: 6)!.minX, line = range("quoted")
        var outer = Decoration(.block, line), inner = outer
        outer.bar = Decoration.Color.error.rawValue
        inner.bar = Decoration.Color.link.rawValue
        set([outer, inner])
        XCTAssertEqual(tv.caretRect(at: 6)!.minX - x, 2 * ParagraphLook.barStep, accuracy: 0.5)
        XCTAssertEqual(tv.caretRect(at: 0)!.minX, x, accuracy: 0.5, "the other line stays")
        let shot = Picture(tv), y = tv.caretRect(at: 6)!.midY
        var bars: [(from: Int, isRed: Bool)] = [], previous = false
        for px in 0..<Int(tv.caretRect(at: 6)!.minX) - 1 {
            let c = shot.color(CGFloat(px), y), isBar = max(c.redComponent, c.blueComponent) - c.greenComponent > 0.2
            if isBar, !previous { bars.append((px, c.redComponent > c.blueComponent)) }
            previous = isBar
        }
        XCTAssertEqual(bars.map(\.isRed), [true, false], "two bars, the outer one first: \(bars)")
        inner.bar = 0
        set([outer, inner])
        XCTAssertEqual(tv.caretRect(at: 6)!.minX - x, ParagraphLook.barStep, accuracy: 0.5, "a block without a bar moves nothing")
    }

    /// The font of the settings, also when the text itself has another one and when the setting changes.
    func testMonoIsTheFontOfTheSettings() {
        var settings = AppSettings()
        settings.fontName = "Courier"
        make("a code", settings: settings)
        var mono = Decoration(.style, range("code"))
        mono.styleFlags = Decoration.Styles.mono.rawValue
        set([mono])
        XCTAssertEqual(attribute(.font, at: 3, as: NSFont.self)?.familyName, "Courier")
        settings.fontName = "Monaco"
        editor.apply(settings: settings)
        settle()
        XCTAssertEqual(attribute(.font, at: 3, as: NSFont.self)?.familyName, "Monaco")
        // The text around in the proportional font.
        doc.monospaced = false
        editor.fontChoiceChanged()
        settle()
        XCTAssertEqual(attribute(.font, at: 3, as: NSFont.self)?.familyName, "Monaco")
        XCTAssertNotEqual(attribute(.font, at: 0, as: NSFont.self)?.familyName, "Monaco")
    }

    func testStyles() {
        make("let a = 1 // note\nplain", caret: 20, ext: "js")
        var d = Decoration(.style, range("a = 1"))
        d.styleFlags = Decoration.Styles([.bold, .italic, .strike, .underline]).rawValue
        d.fontScale = 2
        d.foreground = Decoration.Color.error.rawValue
        d.background = Decoration.Color.highlight.rawValue
        let plain = attribute(.font, at: 20, as: NSFont.self)!
        set([d])
        let at = range("a = 1").location, font = attribute(.font, at: at, as: NSFont.self)!
        XCTAssertEqual(font.pointSize, 2 * plain.pointSize, accuracy: 0.01)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.bold))
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.italic) || attribute(.obliqueness, at: at, as: Double.self) != nil)
        XCTAssertEqual(attribute(.strikethroughStyle, at: at, as: Int.self), 1)
        XCTAssertEqual(attribute(.underlineStyle, at: at, as: Int.self), 1)
        XCTAssertEqual(attribute(.foregroundColor, at: at, as: NSColor.self), .systemRed)
        XCTAssertEqual(paragraph(at: at)?.look?.backgrounds.map(\.range), [range("a = 1")])
        XCTAssertEqual(attribute(.foregroundColor, at: 0, as: NSColor.self), Theme.color(for: .keyword), "the colors of the syntax stay under it")
        XCTAssertEqual(attribute(.font, at: 0, as: NSFont.self), plain)
    }

    /// Above and below the line, and the line does not grow, in any font. Both at once: only smaller.
    func testScripts() throws {
        func style(_ part: String, _ styles: Decoration.Styles, scale: Float = 0) -> Decoration {
            var d = Decoration(.style, range(part))
            d.styleFlags = styles.rawValue
            d.fontScale = scale
            return d
        }
        func height() throws -> CGFloat {
            let tlm = try XCTUnwrap(tv.textLayoutManager)
            tlm.ensureLayout(for: tlm.documentRange)
            return try XCTUnwrap(tlm.textLayoutFragment(for: tlm.documentRange.location)).layoutFragmentFrame.height
        }
        for family in ["", "Menlo", "Monaco", "Helvetica", "Times New Roman"] {
            var settings = AppSettings()
            if !family.isEmpty { settings.fontName = family }
            make("Hg up down both\n", settings: settings)
            let plain = try XCTUnwrap(attribute(.font, at: 0, as: NSFont.self)), line = try height()
            set([style("up", .superscript), style("down", .subscript), style("both", [.superscript, .subscript])])
            for part in ["up", "down", "both"] {
                XCTAssertEqual(attribute(.font, at: range(part).location, as: NSFont.self)?.pointSize ?? 0, 0.7 * plain.pointSize, accuracy: 0.01, part)
            }
            XCTAssertEqual(try XCTUnwrap(attribute(.baselineOffset, at: range("up").location, as: CGFloat.self)), 0.3 * plain.ascender, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(attribute(.baselineOffset, at: range("down").location, as: CGFloat.self)), 0.3 * plain.descender, accuracy: 0.01)
            XCTAssertNil(attribute(.baselineOffset, at: range("both").location, as: CGFloat.self))
            XCTAssertEqual(try height(), line, accuracy: 0.01, family)
        }
        // An index of an index, in larger text: counted from the outer one.
        let plain = try XCTUnwrap(attribute(.font, at: 0, as: NSFont.self))
        set([style("up down", [], scale: 2), style("up down", .superscript), style("down", .subscript)])
        let up = try XCTUnwrap(attribute(.baselineOffset, at: range("up").location, as: CGFloat.self))
        XCTAssertEqual(up, 0.6 * plain.ascender, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(attribute(.baselineOffset, at: range("down").location, as: CGFloat.self)), up + 0.42 * plain.descender, accuracy: 0.05)
    }

    // MARK: Criterion 16. The source is untouched

    /// No step of Undo, no unsaved change, no edit for plugins, no write of the session.
    func testDecorationsAreNotEdits() {
        make("**a** TODO\nb", caret: 12)
        var changes = 0, session = 0
        let old = (Document.onPluginTextChange, doc.onChange)
        defer { Document.onPluginTextChange = old.0 }
        Document.onPluginTextChange = { _, _, _ in changes += 1 }
        doc.onChange = { _ in session += 1 }
        let revision = doc.revision, storage = tv.textStorage!.copy() as! NSAttributedString
        set([Decoration(.hide, range("**"), reveal: .onItsLines), Decoration(.hide, range("**", 1), reveal: .onItsLines), widget(.checkbox, range("TODO"))])
        select(1)
        select(12)
        set([])
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(session, 0)
        XCTAssertEqual(doc.revision, revision)
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.undoManager.canUndo)
        XCTAssertEqual(tv.textStorage, storage, "not even attributes")
        doc.onChange = old.1
    }

    /// Undo takes typing back as without decorations, and the selection copies the source.
    func testUndoCopyAndBlockSelectionWorkOnTheSource() {
        make("**a**\n**b**", caret: 11)
        let hide = { [unowned self] in set((0..<4).map { Decoration(.hide, range("**", $0), reveal: .onItsLines) }) }
        hide()
        type("!")
        hide()
        type("?")
        hide()
        XCTAssertEqual(tv.string, "**a**\n**b**!?")
        doc.undoManager.undo()
        doc.undoManager.undo()
        settle()
        XCTAssertEqual(tv.string, "**a**\n**b**")
        hide()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        select(0, 11)
        XCTAssertTrue(tv.writeSelection(to: board, types: tv.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), "**a**\n**b**")
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 1, headColumn: 3))
        settle()
        XCTAssertEqual(tv.blockSegments, [NSRange(location: 2, length: 1), NSRange(location: 8, length: 1)])
    }

    /// The match is over the background of a style.
    func testSearchHighlightIsSeenOnDecoratedText() throws {
        make("find me here", caret: 12)
        var d = Decoration(.style, NSRange(location: 0, length: 12))
        d.background = Decoration.Color.codeBackground.rawValue
        set([d])
        let without = Picture(tv)
        editor.searchHighlight = try TextSearch(pattern: "me", replacement: "", options: SearchOptions(caseSensitive: true, wholeWord: false, regex: false))
        settle()
        let r = tv.caretRect(at: range("me").location)!, color = Picture(tv).color(r.minX + 2, r.minY + 1)
        XCTAssertNotEqual(color, without.color(r.minX + 2, r.minY + 1))
        XCTAssertGreaterThan(color.redComponent - color.blueComponent, 0.1, "the color of a match: \(color)")
    }

    // MARK: Places where nothing is decorated

    func testNoDecorationsInVeryLongLines() {
        let long = "**" + String(repeating: "word ", count: 2_100)
        make(long + "\n**b\nc", caret: 0)
        select(tv.text.length)
        set([Decoration(.hide, range("**")), Decoration(.hide, range("**", 1))])
        XCTAssertNil(paragraph(at: 0)?.look)
        XCTAssertFalse(isHidden(0))
        XCTAssertTrue(isHidden(range("**", 1).location))
        select(1)
        press(#selector(NSResponder.moveLeft(_:)))
        XCTAssertEqual(tv.selectedRange().location, 0)
        press(#selector(NSResponder.moveRight(_:)))
        XCTAssertEqual(tv.selectedRange().location, 1, "nothing is hidden there, so nothing is jumped over")
    }

    /// The same in a line that is not long but has a very long character: TextKit has it in pieces, too.
    func testNoDecorationsInALineWithAVeryLongCharacter() {
        make("**a" + String(repeating: "क्", count: 1_000) + "\n**b\nc", caret: 0)
        select(tv.text.length)
        set([Decoration(.hide, range("**")), Decoration(.hide, range("**", 1))])
        XCTAssertNil(paragraph(at: 0)?.look)
        XCTAssertFalse(isHidden(0))
        XCTAssertTrue(isHidden(range("**", 1).location))
        select(1)
        press(#selector(NSResponder.moveLeft(_:)))
        XCTAssertEqual(tv.selectedRange().location, 0)
    }

    /// The paragraph has its length whatever is in it: surrogate pairs, CRLF, an empty layer around the end.
    func testParagraphsKeepTheirLength() {
        make("😀😀 a\r\nb\r\n\r\n👨‍👩‍👧", caret: 0)
        let everything = NSRange(location: 0, length: tv.text.length)
        for d in [widget(.custom, everything, height: 30), widget(.checkbox, everything), Decoration(.hide, everything), widget(.checkbox, NSRange(location: 2, length: 2))] {
            set([d])
            for l in 0..<editor.lineIndex.lineCount {
                let start = editor.lineIndex.start(ofLine: l), end = l + 1 < editor.lineIndex.lineCount ? editor.lineIndex.start(ofLine: l + 1) : tv.text.length
                XCTAssertEqual(paragraph(at: start)?.text.length, end - start, "line \(l)")
            }
            select(0)
            press(#selector(NSResponder.moveRight(_:)))
            press(#selector(NSResponder.moveToEndOfDocument(_:)))
            XCTAssertEqual(tv.selectedRange().location, tv.text.length)
        }
    }

    /// Layers of a tab that was never shown wait for its editor; those made for another text do not.
    func testLayersBeforeTheEditor() throws {
        _ = NSApplication.shared
        doc = Document(text: "**a\nb")
        XCTAssertThrowsError(try doc.pluginSetDecorations([], layer: .init(plugin: "test", layer: 0), revision: doc.revision + 1))
        try doc.pluginSetDecorations([Decoration(.hide, NSRange(location: 0, length: 2))], layer: .init(plugin: "test", layer: 0), revision: doc.revision)
        XCTAssertNil(doc.editor)
        show(caret: 5)
        XCTAssertEqual(shownText, "a\nb")
        doc.pluginRemoveDecorations(of: "test")
        settle()
        XCTAssertEqual(shownText, "**a\nb")

        doc = Document(text: "**a\nb")
        try doc.pluginSetDecorations([Decoration(.hide, NSRange(location: 0, length: 2))], layer: .init(plugin: "test", layer: 0), revision: doc.revision)
        doc.text = "other"
        show()
        XCTAssertEqual(shownText, "other")
    }
}
