import Foundation
import XCTest
import ZNotesCore
import ZNotesPluginABI
@testable import ZNotesPlugins

/// Layers of decorations: replacing, moving with edits, what shows its source, arrows. No editor here.
final class DecorationStoreTests: XCTestCase {
    private typealias LayerID = DecorationStore.LayerID
    private let main = LayerID(plugin: "a", layer: 0)

    /// A text with its store: edits go to both.
    private final class Page {
        let text: NSMutableString
        let lines: LineIndex
        let store = DecorationStore(revision: 1)

        init(_ text: String) {
            self.text = NSMutableString(string: text)
            lines = LineIndex(self.text)
        }

        @discardableResult
        func put(_ decorations: [Decoration], _ id: LayerID = LayerID(plugin: "a", layer: 0), revision: UInt64? = nil) throws -> DecorationStore.Change {
            try store.replace(id, with: decorations, revision: revision ?? store.revision, lines: lines)
        }

        /// Returns the changed lines as texts.
        @discardableResult
        func edit(_ range: NSRange, _ new: String) -> [String] { edit([TextEdit(range, new)]) }

        /// Several edits at once. The lines get one range for all, as from the editor.
        @discardableResult
        func edit(_ edits: [TextEdit]) -> [String] {
            let before = text.length
            edits.apply(to: text)
            let delta = text.length - before
            let from = edits.map(\.range.location).min()!, to = edits.map { NSMaxRange($0.range) }.max()! + delta
            lines.update(text, editedRange: NSRange(location: from, length: to - from), changeInLength: delta)
            return texts(store.edit(edits.map { DecorationStore.Edit($0.range, length: ($0.replacement as NSString).length) },
                                    revision: store.revision + 1, lines: lines, text: text))
        }

        @discardableResult
        func select(_ kind: PluginSelection.Kind = .linear, _ ranges: NSRange...) -> [String] {
            texts(store.select(PluginSelection(kind: kind, ranges: ranges), lines: lines))
        }

        func texts(_ ranges: [NSRange]) -> [String] { ranges.map(text.substring) }
        func range(_ s: String) -> NSRange { text.range(of: s) }
        func start(_ line: Int) -> NSRange { NSRange(location: lines.start(ofLine: line - 1), length: 0) }
        var all: [DecorationStore.Placed] { store.decorations(in: NSRange(location: 0, length: text.length)) }
        /// Texts of the decorations, in order.
        var shown: [String] { texts(all.map(\.decoration.range)) }
        var revealed: [String] { texts(all.filter(\.isRevealed).map(\.decoration.range)) }
    }

    private func bold(_ r: NSRange) -> Decoration {
        var d = Decoration(.style, r)
        d.styleFlags = 1
        return d
    }

    private func widget(_ id: UInt64, _ r: NSRange, _ kind: Decoration.WidgetKind = .custom, reveal: Decoration.Reveal = .onItsLines) -> Decoration {
        var d = Decoration(id: id, .widget, r, reveal: reveal)
        d.widgetKind = kind
        return d
    }

    // MARK: Layers

    func testLayerIsReplacedAsAWhole() throws {
        let p = Page("one\ntwo\nthree\n"), other = LayerID(plugin: "b", layer: 0)
        XCTAssertEqual(p.texts(try p.put([bold(p.range("one")), bold(p.range("two"))]).lines), ["one\ntwo\n"])
        try p.put([bold(p.range("three"))], other)
        try p.put([bold(p.range("two"))])
        XCTAssertEqual(p.shown, ["two", "three"])
        XCTAssertEqual(p.texts(p.store.clear(main, lines: p.lines).lines), ["two\n"])
        XCTAssertEqual(p.shown, ["three"])
    }

    func testLayersOfAPluginAreRemovedTogether() throws {
        let p = Page("one\ntwo\nthree")
        try p.put([bold(p.range("one"))], LayerID(plugin: "a", layer: 1))
        try p.put([widget(7, p.range("three"))], LayerID(plugin: "a", layer: 2))
        try p.put([bold(p.range("two"))], LayerID(plugin: "b", layer: 1))
        let change = p.store.removeLayers(of: "a", lines: p.lines)
        XCTAssertEqual(p.texts(change.lines), ["one\n", "three"])
        XCTAssertEqual(change.releasedWidgets, [.init(layer: LayerID(plugin: "a", layer: 2), id: 7)])
        XCTAssertEqual(p.shown, ["two"])
        _ = p.store.removeLayers(of: "b", lines: p.lines)
        XCTAssertTrue(p.store.isEmpty)
    }

    func testLayersAreDrawnInTheirOrder() throws {
        let p = Page("one two")
        try p.put([bold(p.range("one"))], LayerID(plugin: "b", layer: 0))
        try p.put([bold(p.range("two"))], LayerID(plugin: "a", layer: 2))
        // Not sorted by the plugin; the same start keeps the order of the plugin.
        try p.put([bold(p.range("two")), bold(p.range("one two")), bold(p.range("one"))], LayerID(plugin: "a", layer: 1))
        XCTAssertEqual(p.shown, ["one two", "one", "two", "two", "one"])
    }

    func testLayerForAnotherRevisionIsRefused() throws {
        let p = Page("one two")
        try p.put([bold(p.range("one"))])
        p.edit(NSRange(location: 7, length: 0), "!")
        for revision: UInt64 in [1, 3] {
            XCTAssertThrowsError(try p.put([bold(p.range("two"))], revision: revision)) {
                XCTAssertEqual($0 as? DecorationStore.Refusal, .stale)
            }
        }
        XCTAssertEqual(p.shown, ["one"])
        try p.put([bold(p.range("two"))], revision: 2)
        XCTAssertEqual(p.shown, ["two"])
    }

    func testUnknownKindsAreSkippedAndOthersStay() throws {
        let p = Page("one two three four")
        let change = try p.put([bold(p.range("one")), Decoration(Decoration.Kind(rawValue: 9), p.range("two")),
                                widget(1, p.range("three"), Decoration.WidgetKind(rawValue: 3)),
                                widget(2, p.range("four")), widget(2, p.range("one")), bold(NSRange(location: 3, length: 0))])
        XCTAssertEqual(p.shown, ["one", "four"])
        XCTAssertEqual(change.skipped, 3, "two unknown kinds and an id that is taken; an empty range is nothing to draw")
    }

    func testLayerOutsideTheTextIsRefused() throws {
        let p = Page("one two")
        try p.put([bold(p.range("one"))])
        let bad = [NSRange(location: 5, length: 3), NSRange(location: 8, length: 0), NSRange(location: -1, length: 2),
                   NSRange(location: 2, length: .max), NSRange(location: 2, length: -1)]
        for r in bad {
            for d in [bold(r), Decoration(.hide, p.range("two"), reveal: .inside(r))] {
                XCTAssertThrowsError(try p.put([d])) { XCTAssertEqual($0 as? DecorationStore.Refusal, .outOfRange) }
            }
        }
        XCTAssertEqual(p.shown, ["one"])
    }

    func testOnlyLinesThatLookDifferentAreReported() throws {
        let p = Page("one\ntwo\r\nthree\nfour\nfive")
        try p.put([bold(p.range("one")), bold(p.range("two")), bold(p.range("four")), bold(p.range("five"))])
        var layer = [bold(p.range("one")), Decoration(.hide, p.range("two")), bold(p.range("four")), bold(p.range("five"))]
        XCTAssertEqual(p.texts(try p.put(layer).lines), ["two\r\n"])
        for i in layer.indices { layer[i].id += 100 }
        XCTAssertEqual(try p.put(layer).lines, [], "other ids of the same decorations")
        layer.remove(at: 0)
        layer[2].fontScale = 2
        XCTAssertEqual(p.texts(try p.put(layer).lines), ["one\n", "five"])
    }

    func testLayerMadeAfterAnEditChangesNothingWhenThePositionsWereMovedRight() throws {
        let p = Page("# title\n\nsome **bold** text\n> quote\n")
        func layer(_ quote: String) -> [Decoration] {
            [Decoration(.hide, p.range("# "), reveal: .onItsLines), Decoration(.hide, p.range("**"), reveal: .onItsLines),
             bold(p.range("bold")), Decoration(.block, p.range(quote))]
        }
        try p.put(layer("> quote"))
        XCTAssertEqual(p.edit(p.range("me"), "xyz"), [])
        XCTAssertEqual(p.edit(NSRange(location: p.range("ote").location, length: 0), "x"), [])
        XCTAssertEqual(p.edit(NSRange(location: 0, length: 0), "\n"), [])
        XCTAssertEqual(try p.put(layer("> quxote")).lines, [])
        XCTAssertEqual(p.shown, ["# ", "**", "bold", "> quxote"])
    }

    // MARK: Edits (addition 6)

    func testEditInsideStyleOrBlockExtendsIt() throws {
        for kind in [Decoration.Kind.style, .block] {
            let p = Page("ab cdef gh")
            func check(_ range: NSRange, _ new: String, _ expected: [String], line: UInt = #line) throws {
                p.edit(NSRange(location: 0, length: p.text.length), "ab cdef gh")
                try p.put([Decoration(kind, p.range("cdef"))])
                XCTAssertEqual(p.edit(range, new), [], line: line)
                XCTAssertEqual(p.shown, expected, line: line)
            }
            try check(NSRange(location: 5, length: 0), "X", ["cdXef"])
            try check(NSRange(location: 4, length: 2), "XYZ", ["cXYZf"])
            try check(NSRange(location: 4, length: 2), "", ["cf"])
            try check(NSRange(location: 3, length: 4), "XY", ["XY"]) // exactly the word
            // At the edges.
            try check(NSRange(location: 3, length: 0), "X", ["cdef"])
            try check(NSRange(location: 7, length: 0), "X", ["cdef"])
            // Over an edge: the rest stays.
            try check(NSRange(location: 1, length: 4), "XY", ["ef"])
            try check(NSRange(location: 5, length: 4), "XY", ["cd"])
            // Nothing is left.
            try check(NSRange(location: 3, length: 4), "", [])
            try check(NSRange(location: 2, length: 5), "XY", [])
        }
    }

    func testEditInsideHiddenOrWidgetTakesItOff() throws {
        for kind in [Decoration.Kind.hide, .widget] {
            let p = Page("")
            func check(_ range: NSRange, _ new: String, _ expected: [String], changed: [String] = [], line: UInt = #line) throws {
                p.edit(NSRange(location: 0, length: p.text.length), "ab\ncd\nef\ngh")
                try p.put([Decoration(id: 1, kind, NSRange(location: 3, length: 5))]) // "cd\nef"
                XCTAssertEqual(p.edit(range, new), changed, line: line)
                XCTAssertEqual(p.shown, expected, line: line)
            }
            try check(NSRange(location: 4, length: 0), "X", [], changed: ["cXd\nef\n"])
            try check(NSRange(location: 4, length: 1), "", [], changed: ["c\nef\n"])
            try check(NSRange(location: 1, length: 3), "X", [], changed: ["aXd\nef\n"])
            try check(NSRange(location: 7, length: 3), "X", [], changed: ["cd\neXh"])
            try check(NSRange(location: 0, length: 11), "", [], changed: [""])
            // Next to it.
            try check(NSRange(location: 3, length: 0), "X", ["cd\nef"])
            try check(NSRange(location: 8, length: 0), "X", ["cd\nef"])
            try check(NSRange(location: 0, length: 3), "", ["cd\nef"])
        }
    }

    // MARK: Several edits at once

    func testEditWithSeveralCursorsKeepsWhatIsBetweenThem() throws {
        let p = Page("one **a**\ntwo [ ]\nsix *b*\nend")
        let box = widget(1, p.range("[ ]"), .checkbox)
        try p.put([bold(NSRange(location: 0, length: p.text.length)), Decoration(.hide, p.range("**")), bold(p.range("a")), box,
                   Decoration(.hide, p.range("*b")), Decoration(.hide, p.range("end"))])
        // The cursors: after "one", after "two" and inside "*b". Not in the order of the text.
        let at = { (s: String, offset: Int) in NSRange(location: p.range(s).location + offset, length: 0) }
        XCTAssertEqual(p.edit([TextEdit(at("two", 3), "\nX"), TextEdit(at("*b", 1), "\nX"), TextEdit(at("one", 3), "\nX")]),
                       ["six *\nXb*\n"], "only the lines of the hidden one with a cursor inside")
        XCTAssertEqual(p.text as String, "one\nX **a**\ntwo\nX [ ]\nsix *\nXb*\nend")
        XCTAssertEqual(p.shown, [p.text as String, "**", "a", "[ ]", "end"])
        XCTAssertEqual(p.all.first { $0.decoration.kind == .widget }?.decoration.id, 1)
    }

    func testReplacementsOfSeveralSelectionsMoveEveryKind() throws {
        let p = Page("aa *b* aa *c* aa")
        try p.put([Decoration(.block, NSRange(location: 1, length: 14)), Decoration(.hide, NSRange(location: 3, length: 1)),
                   Decoration(.hide, NSRange(location: 10, length: 1), reveal: .inside(NSRange(location: 10, length: 3))),
                   bold(p.range("c"))])
        let words = [0, 7, 14].map { NSRange(location: $0, length: 2) }
        XCTAssertEqual(p.edit(words.map { TextEdit($0, "long") }), [])
        XCTAssertEqual(p.text as String, "long *b* long *c* long")
        XCTAssertEqual(p.shown, [" *b* long *c* ", "*", "*", "c"], "the block loses the words over its edges")
        guard case .inside(let r)? = p.all.first(where: { $0.decoration.reveal != .never })?.decoration.reveal else { return XCTFail("no reveal range") }
        XCTAssertEqual(p.texts([r]), ["*c*"])
        XCTAssertEqual(p.edit([TextEdit(p.range("long "), ""), TextEdit(p.range(" long *c"), "")]), ["*b** long"])
        XCTAssertEqual(p.shown, ["*b** ", "*"])
    }

    func testNewLayerIsRevealedForSeveralCursorsMovedByTheEdit() throws {
        let p = Page("a\nb\nc")
        let ends = [1, 3, 5].map { NSRange(location: $0, length: 0) }
        _ = p.store.select(PluginSelection(kind: .multi, ranges: ends), lines: p.lines)
        p.edit(ends.map { TextEdit($0, "\n*") })
        XCTAssertEqual(p.text as String, "a\n*\nb\n*\nc\n*")
        try p.put((0..<6).map { Decoration(.hide, NSRange(location: p.start($0 + 1).location, length: 1)) })
        XCTAssertEqual(p.revealed, ["*", "*", "*"])
    }

    // MARK: What shows its source (additions 1, 2, 3 and 13)

    private let fenced = "text\n```\none\ntwo\n```\nend"

    private func fences(_ p: Page) -> [Decoration] {
        let first = p.range("```"), last = p.text.range(of: "```", options: .backwards)
        let block = NSUnionRange(first, last)
        return [Decoration(.hide, first, reveal: .inside(block)), Decoration(.hide, last, reveal: .inside(block))]
    }

    func testCursorInRevealRangeShowsBothFences() throws {
        let p = Page(fenced)
        try p.put(fences(p))
        XCTAssertEqual(p.select(.linear, p.start(4)), ["```\n", "```\n"])
        XCTAssertEqual(p.revealed, ["```", "```"])
        XCTAssertEqual(p.select(.linear, p.start(3)), [], "still inside")
        XCTAssertEqual(p.select(.linear, p.start(6)), ["```\n", "```\n"])
        XCTAssertEqual(p.revealed, [])
        // The ends are a part of the range.
        p.select(.linear, p.start(2))
        XCTAssertEqual(p.revealed.count, 2)
        p.select(.linear, NSRange(location: p.start(6).location - 1, length: 0))
        XCTAssertEqual(p.revealed.count, 2)
        p.select(.linear, NSRange(location: p.start(2).location - 1, length: 0))
        XCTAssertEqual(p.revealed, [])
    }

    func testRevealRangeGrowsWithTheTextInIt() throws {
        let p = Page(fenced)
        try p.put(fences(p))
        p.select(.linear, NSRange(location: p.start(6).location - 1, length: 0))
        p.edit(NSRange(location: p.start(6).location - 1, length: 0), " x")
        p.edit(p.start(4), "new\n")
        XCTAssertEqual(p.select(.linear, NSRange(location: p.start(7).location - 1, length: 0)), [])
        XCTAssertEqual(p.revealed.count, 2)
        p.select(.linear, p.start(7))
        XCTAssertEqual(p.revealed, [])
    }

    /// What is code moves with the edits, the text typed at its edges is a part of it, and it never leaves its decoration.
    func testCodeMovesWithTheText() throws {
        let p = Page("a\n```js\nb\n```\nc")
        func put(_ language: String) throws -> DecorationStore.Change {
            var d = bold(p.range("```js\nb\n```"))
            d.syntax = .init(code: p.range("b"), language: language)
            return try p.put([d])
        }
        func code() -> String? { p.all.first?.decoration.syntax.map { p.text.substring(with: $0.code) } }
        XCTAssertFalse(p.store.hasCode)
        XCTAssertEqual(p.texts(try put("js").lines), ["```js\nb\n```\n"])
        XCTAssertTrue(p.store.hasCode)
        // Another name is no reason to draw the lines again.
        XCTAssertEqual(try put("jsx").lines, [])
        XCTAssertEqual(p.all.first?.decoration.syntax?.language, "jsx")
        p.edit(p.start(1), "long ")
        XCTAssertEqual(code(), "b")
        p.edit(NSRange(location: p.range("b").location, length: 0), "x")
        XCTAssertEqual(code(), "xb")
        p.edit(NSRange(location: NSMaxRange(p.range("b")), length: 0), "\ny")
        XCTAssertEqual(code(), "xb\ny")
        // Together with the end of the decoration, and with its start.
        p.edit(p.range("y\n```\nc"), "z")
        XCTAssertEqual(code(), "xb\n")
        p.edit(p.range("```js\nx"), "")
        XCTAssertEqual(code(), "b\n")
        let all = try XCTUnwrap(p.all.first?.decoration), r = try XCTUnwrap(all.syntax?.code)
        XCTAssertEqual(NSUnionRange(all.range, r), all.range)
        // Code in one color again: the old colors have to go.
        XCTAssertEqual(try p.put([bold(all.range)]).lines.count, 1)
        XCTAssertFalse(p.store.hasCode)
    }

    func testBlockAndSeveralCursorsShowEverythingOnTheirLines() throws {
        let p = Page("*1\n*2\n*3\n*4\n*5\n*6")
        try p.put((1...6).map { line in
            let r = NSRange(location: p.start(line).location, length: 1)
            return line % 2 == 0 ? Decoration(.hide, r) : widget(UInt64(line), r, reveal: .never)
        } + [bold(p.range("2"))])
        let end = { (line: Int) in NSRange(location: p.start(line).location + 2, length: 0) }
        XCTAssertEqual(p.select(.block, end(2), end(3), end(4)), ["*2\n*3\n*4\n"])
        XCTAssertEqual(p.revealed.count, 3, "without the style")
        XCTAssertEqual(p.select(.multi, end(1), end(3), end(6)), ["*1\n*2\n", "*4\n", "*6"])
        XCTAssertEqual(p.revealed.count, 3)
        // One of several selections covers lines 2–4.
        p.select(.multi, NSUnionRange(end(2), end(4)), end(6))
        XCTAssertEqual(p.revealed.count, 4)
        p.select(.linear, end(2))
        XCTAssertEqual(p.revealed, [], "one cursor shows only what asks for it")
    }

    func testSeveralCursorsShowFencesToo() throws {
        let p = Page(fenced)
        try p.put(fences(p))
        p.select(.multi, p.start(1), p.start(4))
        XCTAssertEqual(p.revealed.count, 2)
    }

    func testWidgetShowsItsSourceOnTheLineOfTheCursor() throws {
        let p = Page("a\n---\nb\n![\n](x)\nc")
        try p.put([widget(1, p.range("---"), .rule), widget(2, p.range("![\n](x)"))])
        XCTAssertEqual(p.select(.linear, p.start(2)), ["---\n"])
        XCTAssertEqual(p.revealed, ["---"])
        // Any line of a widget of several lines; all of them are drawn again.
        XCTAssertEqual(p.select(.linear, p.start(5)), ["---\n", "![\n](x)\n"])
        XCTAssertEqual(p.revealed, ["![\n](x)"])
        p.select(.linear, p.start(6))
        XCTAssertEqual(p.revealed, [])
    }

    func testBothEndsOfASelectionShowTheirLines() throws {
        let p = Page("*1\n*2\n*3\n*4\n*5\n*6")
        try p.put((1...6).map { Decoration(.hide, NSRange(location: p.start($0).location, length: 1), reveal: .onItsLines) })
        let from = p.range("2").location, to = p.range("5").location
        XCTAssertEqual(p.select(.linear, NSRange(location: from, length: to - from)), ["*2\n", "*5\n"])
        // A match of the search is a selection.
        XCTAssertEqual(p.select(.linear, p.range("3")), ["*2\n*3\n", "*5\n"])
        XCTAssertEqual(p.texts(p.all.filter(\.isRevealed).map { p.lines.contentRange(ofLine: p.lines.line(at: $0.decoration.range.location)) }), ["*3"])
    }

    func testNewLayerIsRevealedForTheCursorMovedByTheEdit() throws {
        let p = Page("a\nb")
        p.select(.linear, NSRange(location: 1, length: 0))
        // The plugin answers before the editor tells the new selection.
        p.edit(NSRange(location: 1, length: 0), "\n*")
        try p.put([Decoration(.hide, p.range("*"), reveal: .onItsLines)])
        XCTAssertEqual(p.revealed, ["*"])
        XCTAssertEqual(p.select(.linear, NSRange(location: 3, length: 0)), [])
    }

    /// The decoration is the same and only its source is hidden now: the line still has to be drawn again.
    func testNewLayerReportsWhatAnEditMadeHidden() throws {
        let p = Page("a\n*b")
        let star = { Decoration(.hide, p.range("*"), reveal: .onItsLines) }
        try p.put([star()])
        p.select(.linear, NSRange(location: 1, length: 0))
        XCTAssertEqual(p.revealed, [])
        p.edit(NSRange(location: 1, length: 1), "")
        XCTAssertEqual(try p.put([star()]).lines, [NSRange(location: 0, length: 3)])
        XCTAssertEqual(p.revealed, ["*"])
    }

    // MARK: Arrows (addition 4)

    func testArrowsGoOverHiddenNeighborsAtOnce() throws {
        let p = Page("a**[b](x)c")
        // "**", "[", then "](" and "x)" after the letter.
        try p.put([(1, 2), (3, 1), (5, 2), (7, 2)].map { Decoration(.hide, NSRange(location: $0.0, length: $0.1)) })
        XCTAssertEqual(p.store.arrowStop(from: 1, to: 2), 4)
        XCTAssertEqual(p.store.arrowStop(from: 4, to: 3), 1, "the target is between them")
        XCTAssertEqual(p.store.arrowStop(from: 5, to: 6), 9)
        XCTAssertEqual(p.store.arrowStop(from: 9, to: 8), 5)
        XCTAssertEqual(p.store.arrowStop(from: 0, to: 1), 1, "the edge of the first one is a stop")
        XCTAssertEqual(p.store.arrowStop(from: 10, to: 9), 9)
    }

    func testArrowsStopBetweenVisibleNeighbors() throws {
        let p = Page("[1][2]**")
        try p.put([widget(1, p.range("[1]")), widget(2, p.range("[2]")), Decoration(.hide, p.range("**"))])
        XCTAssertEqual(p.store.arrowStop(from: 0, to: 1), 3)
        XCTAssertEqual(p.store.arrowStop(from: 6, to: 5), 3)
        XCTAssertEqual(p.store.arrowStop(from: 3, to: 4), 6, "a widget is seen")
        // The second one shows its source.
        try p.put([Decoration(.hide, p.range("[1]")), Decoration(.hide, p.range("[2]"), reveal: .inside(NSRange(location: 6, length: 0)))])
        p.select(.linear, NSRange(location: 6, length: 0))
        XCTAssertEqual(p.store.arrowStop(from: 0, to: 1), 3)
    }

    func testArrowsGoOverWhatIsHidden() throws {
        let p = Page("ab****cd\n![\n](x)\nef")
        try p.put([Decoration(.hide, NSRange(location: 2, length: 3)), Decoration(.hide, NSRange(location: 4, length: 2)),
                   widget(1, p.range("![\n](x)")), bold(p.range("cd"))])
        XCTAssertEqual(p.store.arrowStop(from: 2, to: 3), 6, "two that overlap, at once")
        XCTAssertEqual(p.store.arrowStop(from: 6, to: 5), 2)
        XCTAssertEqual(p.store.arrowStop(from: 1, to: 2), 2)
        XCTAssertEqual(p.store.arrowStop(from: 6, to: 7), 7, "a style is not hidden")
        let image = p.range("![\n](x)")
        XCTAssertEqual(p.store.arrowStop(from: 1, to: image.location + 1), NSMaxRange(image))
        XCTAssertEqual(p.store.arrowStop(from: p.text.length, to: NSMaxRange(image) - 1), image.location)
        // Its source is shown: nothing to go over.
        p.select(.linear, NSRange(location: image.location, length: 0))
        XCTAssertEqual(p.store.arrowStop(from: image.location, to: image.location + 1), image.location + 1)
    }

    /// A widget of many lines that opens with the cursor in it: the arrows go in from the side they come from.
    func testArrowsEnterWhatOpensWithTheCursor() throws {
        let p = Page("ab\n```\ncode\n```\ncd\n[1]\n")
        let whole = p.range("```\ncode\n```"), end = NSMaxRange(whole)
        var block = widget(1, whole)
        block.reveal = .inside(whole)
        try p.put([block, Decoration(.hide, NSRange(location: whole.location, length: 3), reveal: .inside(whole)), widget(2, p.range("[1]"))])
        func stop(_ from: Int, _ to: Int, byRow: Bool = false) -> Int { p.store.arrowStop(from: from, to: to, entering: true, byRow: byRow) }
        XCTAssertEqual(stop(1, whole.location + 1), whole.location, "down")
        XCTAssertEqual(stop(end + 2, whole.location + 1, byRow: true), end, "up")
        XCTAssertEqual(stop(end + 1, whole.location, byRow: true), end, "up from the first column")
        XCTAssertEqual(stop(end + 1, whole.location), whole.location, "to the start of the text, when it is there")
        XCTAssertEqual(stop(end + 2, 1, byRow: true), 1, "past it")
        XCTAssertEqual(stop(p.text.length, p.range("[1]").location + 1), p.range("[1]").location, "a widget that opens on its line is passed")
        XCTAssertEqual(p.store.arrowStop(from: 1, to: whole.location + 1), end, "the mouse has the far edge")
        // Open already.
        p.select(.linear, NSRange(location: whole.location, length: 0))
        XCTAssertEqual(stop(whole.location, whole.location + 4), whole.location + 4)
    }

    func testSelectionInsideHiddenIsTakenAsItIs() throws {
        let p = Page("a****b")
        try p.put([Decoration(.hide, NSRange(location: 1, length: 4), reveal: .inside(NSRange(location: 3, length: 0)))])
        // Only the exact place reveals it: a cursor moved to an edge would not.
        p.select(.linear, NSRange(location: 3, length: 0))
        XCTAssertEqual(p.revealed, ["****"])
        p.select(.linear, NSRange(location: 2, length: 0))
        XCTAssertEqual(p.revealed, [])
        XCTAssertEqual(p.store.arrowStop(from: 2, to: 3), 5, "arrows go on from inside")
    }

    // MARK: Views of widgets (addition 7)

    func testWidgetKeepsItsViewWhileItsIdIsTheSame() throws {
        let p = Page("[1] [2] [3]")
        let id = { (n: UInt64) in DecorationStore.WidgetID(layer: LayerID(plugin: "a", layer: 0), id: n) }
        // What the editor will do: a view for a widget it has not seen, released when the store says so.
        final class View {}
        var views: [DecorationStore.WidgetID: View] = [:], made = 0
        func update(_ layer: [Decoration]) throws {
            let change = try p.put(layer)
            for w in change.releasedWidgets { XCTAssertNotNil(views.removeValue(forKey: w)) }
            for d in p.all where d.decoration.kind == .widget && views[.init(layer: d.layer, id: d.decoration.id)] == nil {
                views[.init(layer: d.layer, id: d.decoration.id)] = View()
                made += 1
            }
        }
        try update([widget(1, p.range("[1]")), widget(2, p.range("[2]")), widget(3, p.range("[3]"))])
        let first = views[id(1)], second = views[id(2)]
        XCTAssertEqual(made, 3)
        // Another place and another size, one is gone.
        var wide = widget(1, p.range("[3]"))
        wide.widgetWidth = 50
        try update([widget(2, p.range("[2]")), wide])
        XCTAssertTrue(views[id(1)] === first && views[id(2)] === second)
        XCTAssertNil(views[id(3)])
        // Taken off by an edit, back in the next layer.
        p.edit(NSRange(location: 5, length: 1), "two")
        XCTAssertEqual(p.shown, ["[3]"])
        try update([widget(1, p.range("[3]")), widget(2, p.range("[two]"))])
        XCTAssertTrue(views[id(2)] === second)
        XCTAssertEqual(made, 3)
        // Taken off and not back.
        p.edit(p.range("two"), "")
        try update([widget(1, p.range("[3]"))])
        XCTAssertEqual(Set(views.keys), [id(1)])
        // The same id for another kind of widget is another view.
        try update([widget(1, p.range("[3]"), .checkbox)])
        XCTAssertEqual(made, 4)
        XCTAssertFalse(views[id(1)] === first)
        XCTAssertEqual(p.store.clear(main, lines: p.lines).releasedWidgets, [id(1)])
    }

    // MARK: Random operations

    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    /// The simple model: every character has a number of its own, and a decoration is a set of characters.
    private struct Model {
        struct Entry {
            var decoration: Decoration
            var characters: Set<Int>
            /// Characters of `reveal`.
            var reveal: Set<Int>?
            var stays = false
        }

        var characters: [Int]
        var next: Int
        var layers: [LayerID: [Entry]] = [:]

        init(length: Int) {
            characters = Array(0..<length)
            next = length
        }

        mutating func put(_ id: LayerID, _ decorations: [Decoration]) {
            let ordered = decorations.enumerated().sorted { ($0.element.range.location, $0.offset) < ($1.element.range.location, $1.offset) }
            layers[id] = ordered.map(\.element).map { d in
                var reveal: Set<Int>?
                if case .inside(let r) = d.reveal { reveal = Set(characters[r.location..<NSMaxRange(r)]) }
                return Entry(decoration: d, characters: Set(characters[d.range.location..<NSMaxRange(d.range)]), reveal: reveal)
            }
        }

        mutating func edit(_ range: NSRange, length: Int) {
            let new = Array(next..<next + length)
            next += length
            let removed = Set(characters[range.location..<NSMaxRange(range)])
            let before = range.location > 0 ? characters[range.location - 1] : nil
            let after = NSMaxRange(range) < characters.count ? characters[NSMaxRange(range)] : nil
            func has(_ set: Set<Int>, _ c: Int?) -> Bool { c.map(set.contains) ?? false }
            characters.replaceSubrange(range.location..<NSMaxRange(range), with: new)
            for id in layers.keys {
                layers[id] = layers[id]!.compactMap { entry in
                    var e = entry
                    // Inserted between two of its characters, or in place of only its characters.
                    let isInside = removed.isEmpty ? has(e.characters, before) && has(e.characters, after) : removed.isSubset(of: e.characters)
                    let isHit = removed.isEmpty ? isInside : !removed.isDisjoint(with: e.characters)
                    if isHit, e.decoration.kind == .hide || e.decoration.kind == .widget, !e.stays { return nil }
                    e.characters.subtract(removed)
                    if isInside { e.characters.formUnion(new) }
                    if let r = e.reveal, has(r, before) || has(r, after) || !removed.isDisjoint(with: r) {
                        e.reveal = r.subtracting(removed).union(new)
                    }
                    return e.characters.isEmpty ? nil : e
                }
            }
        }

        /// Before the edits of one change: widgets under their sources stay with them.
        mutating func note(_ stays: [Bool]) {
            var stays = stays.makeIterator()
            for id in layers.keys.sorted() {
                for i in layers[id]!.indices { layers[id]![i].stays = stays.next()! }
            }
        }

        /// The decorations with their ranges now, as the store should give them.
        func decorations() -> [(LayerID, Decoration)] {
            var place: [Int: Int] = [:]
            for (i, c) in characters.enumerated() { place[c] = i }
            func range(_ set: Set<Int>) -> NSRange {
                let places = set.map { place[$0]! }.sorted()
                XCTAssertEqual(places.last! - places[0] + 1, places.count, "one piece")
                return NSRange(location: places[0], length: places.count)
            }
            return layers.keys.sorted().flatMap { id in
                layers[id]!.map { e in
                    var d = e.decoration
                    d.range = range(e.characters)
                    if let r = e.reveal { d.reveal = .inside(range(r)) }
                    return (id, d)
                }
            }
        }
    }

    /// Whether the source is shown, by the text of the rules.
    private func isRevealed(_ d: Decoration, _ s: PluginSelection, _ lines: LineIndex) -> Bool {
        guard d.kind == .hide || d.kind == .widget else { return false }
        let own = lines.line(at: d.range.location)...lines.line(at: NSMaxRange(d.range) - 1)
        let cursors = s.kind == .linear ? s.ranges.flatMap { [$0.location...$0.location, NSMaxRange($0)...NSMaxRange($0)] }
            : s.ranges.map { $0.location...NSMaxRange($0) }
        let isOnLine = cursors.contains { own.overlaps(lines.line(at: $0.lowerBound)...lines.line(at: $0.upperBound)) }
        if s.kind != .linear, isOnLine { return true }
        switch d.reveal {
        case .never: return d.isBelow
        case .onItsLines: return isOnLine
        case .inside(let r): return cursors.contains { $0.overlaps(r.location...NSMaxRange(r)) }
        }
    }

    // MARK: Widgets under their source

    private func below(_ id: UInt64, _ r: NSRange, height: Float = 10, reveal: Decoration.Reveal? = nil) -> Decoration {
        var d = widget(id, r, reveal: reveal ?? .inside(r))
        d.widgetFlags = UInt32(ZN_WIDGET_BELOW)
        d.widgetHeight = height
        return d
    }

    func testWidgetUnderItsSourceStaysWhileThatIsEdited() throws {
        let p = Page("a\n```\nx\ny\n```\nb"), source = p.range("```\nx\ny\n```")
        try p.put([below(1, source)])
        XCTAssertEqual(p.select(.linear, p.range("x")), ["```\nx\ny\n```\n"])
        XCTAssertEqual(p.edit(p.range("x"), "long"), [], "TextKit draws the edited line anyway")
        XCTAssertEqual(p.revealed, ["```\nlong\ny\n```"])
        // The layer for the new text: another height is seen only under the last line.
        XCTAssertEqual(p.texts(try p.put([below(1, p.range("```\nlong\ny\n```"))]).lines), [])
        XCTAssertEqual(p.texts(try p.put([below(1, p.range("```\nlong\ny\n```"), height: 20)]).lines), ["```\n"])
        // Its last line is gone: it stands under the one before.
        let end = p.text.range(of: "\n```\nb")
        XCTAssertEqual(p.edit(NSRange(location: end.location + 1, length: 3), ""), ["y\n"])
        XCTAssertEqual(p.shown, ["```\nlong\ny\n"])
        XCTAssertEqual(p.select(.linear, NSRange(location: 0, length: 0)), ["```\nlong\ny\n"])
        // In place of its source it goes as any other.
        p.edit(p.range("long"), "x")
        XCTAssertEqual(p.shown, [])
    }

    func testWidgetThatNothingRevealsIsAlwaysUnderItsSource() throws {
        let p = Page("a\nx\ny\nb")
        try p.put([below(1, p.range("x\ny"), reveal: .never)])
        XCTAssertEqual(p.revealed, ["x\ny"])
        XCTAssertEqual(p.select(.linear, p.range("x")), [])
        XCTAssertEqual(p.store.arrowStop(from: 0, to: 3), 3, "nothing is hidden there")
    }

    func testSourceAboveAWidget() throws {
        let p = Page("a\nx\ny\nb"), source = p.range("x\ny")
        func at(_ i: Int) -> NSRange? { p.store.sourceAboveWidget(at: i, lines: p.lines) }
        try p.put([below(1, source)])
        XCTAssertNil(at(3), "it is in place of the source")
        p.select(.linear, NSRange(location: 3, length: 0))
        XCTAssertEqual((0...7).map { at($0) != nil }, [false, false, true, true, true, true, false, false])
        try p.put([widget(1, source, reveal: .inside(source))])
        XCTAssertNil(at(3))
        // Up to the end of the text.
        let end = Page("a\nx")
        try end.put([below(1, end.range("x"), reveal: .never)])
        XCTAssertEqual(end.store.sourceAboveWidget(at: 3, lines: end.lines), end.range("x"))
    }

    func testRandomOperationsMatchTheSimpleModel() throws {
        var random = TestRandom()
        let seed = random.seed
        let ids = [LayerID(plugin: "a", layer: 0), LayerID(plugin: "a", layer: 1), LayerID(plugin: "b", layer: 0)]
        let pieces = ["a", "b", "cd", "\n", "\r\n", "\r", ""]
        func text(_ n: Int) -> String { (0..<n).map { _ in pieces.randomElement(using: &random)! }.joined() }

        for round in 0..<100 {
            // Some texts have several chunks in a layer.
            let count = round % 20 == 0 ? 400 : 12
            let p = Page(text(count))
            var model = Model(length: p.text.length), selection = PluginSelection(kind: .linear, ranges: [])
            func randomRange(_ most: Int) -> NSRange {
                let from = Int.random(in: 0...p.text.length, using: &random)
                return NSRange(location: from, length: Int.random(in: 0...min(most, p.text.length - from), using: &random))
            }
            func randomLayer() -> [Decoration] {
                (0..<Int.random(in: 0...count, using: &random)).compactMap { n in
                    let r = randomRange(6)
                    guard r.length > 0 else { return nil }
                    var d = Decoration(id: UInt64(n), Decoration.Kind(rawValue: UInt32.random(in: 0...3, using: &random)), r)
                    if d.kind == .widget, Bool.random(using: &random) { (d.widgetKind, d.widgetFlags) = (.custom, UInt32(ZN_WIDGET_BELOW)) }
                    switch Int.random(in: 0...3, using: &random) {
                    case 0: d.reveal = .onItsLines
                    case 1:
                        let from = max(0, r.location - Int.random(in: 0...9, using: &random))
                        let to = min(p.text.length, NSMaxRange(r) + Int.random(in: 0...9, using: &random))
                        // With at least the decoration in it: the model has no place for an empty range.
                        if d.kind == .hide || d.kind == .widget { d.reveal = .inside(NSRange(location: from, length: to - from)) }
                    default: break
                    }
                    return d
                }
            }
            /// What is drawn on every line. The id of a decoration that is not a widget is not seen.
            func look() -> [[DecorationStore.Placed]] {
                var out = [[DecorationStore.Placed]](repeating: [], count: p.lines.lineCount)
                for var d in p.all {
                    if d.decoration.kind != .widget { d.decoration.id = 0 }
                    // Under its source it is seen only in the last line of that.
                    let isUnder = d.isRevealed && d.decoration.isBelow
                    for l in p.lines.line(at: isUnder ? NSMaxRange(d.decoration.range) - 1 : d.decoration.range.location)...p.lines.line(at: NSMaxRange(d.decoration.range) - 1) {
                        out[l].append(d)
                    }
                }
                return out
            }
            func check(_ message: String) {
                let expected = model.decorations().map {
                    DecorationStore.Placed(layer: $0, decoration: $1, isRevealed: isRevealed($1, selection, p.lines))
                }
                let all = p.all
                guard all != expected else { return }
                let at = zip(all, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(all.count, expected.count)
                XCTFail("""
                \(message), seed \(seed), round \(round), \(all.count) instead of \(expected.count), the first other one is \(at):
                \(all.dropFirst(at).prefix(2))
                \(expected.dropFirst(at).prefix(2))
                """)
            }

            for _ in 0..<20 {
                switch Int.random(in: 0...3, using: &random) {
                case 0:
                    let id = ids.randomElement(using: &random)!
                    // Often a small change of what is there.
                    var layer = randomLayer()
                    if Bool.random(using: &random) {
                        layer = p.all.filter { $0.layer == id }.map(\.decoration)
                        if !layer.isEmpty { layer.remove(at: Int.random(in: 0..<layer.count, using: &random)) }
                    }
                    let before = look()
                    let changed = try p.put(layer, id).lines
                    model.put(id, layer)
                    check("layer")
                    for (l, (a, b)) in zip(before, look()).enumerated() where a != b {
                        let start = p.lines.start(ofLine: l)
                        XCTAssertTrue(changed.contains { NSLocationInRange(start, $0) }, "line \(l) looks different, seed \(seed), round \(round)")
                    }
                case 1, 2:
                    // One edit or several at once, with some text between them.
                    var edits: [TextEdit] = []
                    for r in (0..<[1, 1, 3, 8].randomElement(using: &random)!).map({ _ in randomRange(Bool.random(using: &random) ? 0 : 8) })
                    where edits.allSatisfy({ NSMaxRange($0.range) < r.location || $0.range.location > NSMaxRange(r) }) {
                        edits.append(TextEdit(r, text(Int.random(in: 0...3, using: &random))))
                    }
                    model.note(p.all.map { $0.isRevealed && $0.decoration.isBelow })
                    p.edit(edits)
                    for e in edits.sorted(by: { $0.range.location > $1.range.location }) {
                        model.edit(e.range, length: (e.replacement as NSString).length)
                    }
                    // The editor tells the new selection after every edit.
                    fallthrough
                default:
                    let kind = [PluginSelection.Kind.linear, .multi, .block].randomElement(using: &random)!
                    let ranges = (0..<(kind == .linear ? 1 : 3)).map { _ in randomRange(12) }.sorted { $0.location < $1.location }
                    selection = PluginSelection(kind: kind, ranges: ranges)
                    let before = look()
                    let changed = p.store.select(selection, lines: p.lines)
                    check("selection")
                    // Exactly the lines of what was switched.
                    for (l, (a, b)) in zip(before, look()).enumerated() where p.lines.start(ofLine: l) < p.text.length {
                        let isReported = changed.contains { NSLocationInRange(p.lines.start(ofLine: l), $0) }
                        XCTAssertEqual(isReported, a != b, "line \(l), seed \(seed), round \(round)")
                    }
                    let from = randomRange(0).location, to = randomRange(0).location
                    let hidden = p.all.filter { !$0.isRevealed && ($0.decoration.kind == .hide || $0.decoration.kind == .widget) }.map(\.decoration.range)
                    var expected = to
                    let hides = p.all.filter { !$0.isRevealed && $0.decoration.kind == .hide }.map(\.decoration.range)
                    while hidden.contains(where: { $0.location < expected && NSMaxRange($0) > expected })
                        || hides.contains(where: { NSMaxRange($0) == expected }) && hides.contains(where: { $0.location == expected }) {
                        expected += to >= from ? 1 : -1
                    }
                    XCTAssertEqual(p.store.arrowStop(from: from, to: to), expected, "arrow, seed \(seed), round \(round)")
                    let part = randomRange(30)
                    if part.length > 0 {
                        XCTAssertEqual(p.store.decorations(in: part), p.all.filter { NSIntersectionRange($0.decoration.range, part).length > 0 },
                                       "part, seed \(seed), round \(round)")
                    }
                }
                if let run = testRun, run.totalFailureCount > 0 { return }
            }
        }
    }

    // MARK: Large documents

    func testWorkDoesNotGrowWithTheNumberOfDecorations() throws {
        let p = Page(String(repeating: "some **bold** text\n", count: 5_000)), width = 19
        // 15 000 in all; the first one is a block with the whole text.
        try p.put([Decoration(.block, NSRange(location: 0, length: p.text.length))] + (0..<5_000).flatMap { line -> [Decoration] in
            let at = line * width
            let all = [Decoration(.hide, NSRange(location: at + 5, length: 2), reveal: .onItsLines),
                       bold(NSRange(location: at + 7, length: 4)),
                       Decoration(.hide, NSRange(location: at + 11, length: 2), reveal: .onItsLines)]
            return line == 0 ? Array(all.dropLast()) : all
        })
        XCTAssertEqual(p.all.count, 15_000)
        func examined(_ work: () -> Void) -> Int {
            let before = p.store.examined
            work()
            return p.store.examined - before
        }
        var random = Random(state: 1)
        for place in [0, p.text.length, p.text.length / 2] + (0..<50).map({ _ in Int.random(in: 0...p.text.length, using: &random) }) {
            // 118 chunks and the decorations of a few of them.
            let at = min(place, p.text.length)
            XCTAssertLessThan(examined { p.edit(NSRange(location: at, length: 0), "x") }, 700, "typing")
            XCTAssertLessThan(examined { p.select(.linear, NSRange(location: at + 1, length: 0)) }, 700, "cursor")
            let screen = NSRange(location: at, length: min(60 * width, p.text.length - at))
            var found = 0
            XCTAssertLessThan(examined { found = p.store.decorations(in: screen).count }, 1_000, "screen")
            XCTAssertLessThan(found, 190)
            XCTAssertLessThan(examined { _ = p.store.arrowStop(from: at, to: at + 1) }, 1_000, "arrow")
        }
        XCTAssertGreaterThan(examined { _ = p.all }, 14_000, "the counter counts")
    }

    // MARK: Tables

    private let grid = TableGrid(alignments: [.none, .right], cells: [2, 6, 20, 24].map {
        TableGrid.Cell(place: NSRange(location: $0 - 1, length: 3), range: NSRange(location: $0, length: 1))
    })!

    /// "x\n" + a table 2×2 + "\nend"
    private func tablePage() throws -> (Page, NSRange) {
        let page = Page("x\n| a | b |\n|--|--|\n| 1 | 2 |\nend")
        var d = Decoration(id: 5, .widget, NSRange(location: 2, length: 27))
        d.widgetKind = .table
        d.table = grid
        XCTAssertEqual(try page.put([d]).skipped, 0)
        return (page, d.range)
    }

    func testEditInACellKeepsTheTable() throws {
        let (page, _) = try tablePage()
        XCTAssertEqual(page.edit(NSRange(location: 5, length: 0), "bc"), [], "no line is drawn as the source")
        let id = DecorationStore.WidgetID(layer: main, id: 5)
        var table = try XCTUnwrap(page.store.table(id))
        XCTAssertEqual(page.texts([table.range]), ["| abc | b |\n|--|--|\n| 1 | 2 |"])
        XCTAssertEqual(table.grid.cells.map { page.text.substring(with: NSRange(location: table.range.location + $0.range.location, length: $0.range.length)) },
                       ["abc", "b", "1", "2"])
        // Two places of one cell (bold), and an edit above.
        page.edit([TextEdit(NSRange(location: 4, length: 0), "**"), TextEdit(NSRange(location: 7, length: 0), "**"), TextEdit(NSRange(location: 0, length: 1), "")])
        table = try XCTUnwrap(page.store.table(id))
        XCTAssertEqual(page.texts([table.range]), ["| **abc** | b |\n|--|--|\n| 1 | 2 |"])
        XCTAssertEqual(table.grid.cells[0].range, NSRange(location: 2, length: 7))
    }

    /// The spaces typed at the end of an open row are selected together with its last cell.
    func testSelectionWithSpacesAtTheEndOfARowKeepsTheGrid() throws {
        let page = Page("| a | b\n|--|--\n| 1 | 2  \n| 3 | 4\n")
        var d = Decoration(id: 5, .widget, NSRange(location: 0, length: 32))
        d.widgetKind = .table
        d.table = TableGrid(alignments: [.none, .none], cells: [(2, 3), (6, 2), (17, 3), (21, 2), (27, 3), (31, 2)].map { at, length in
            TableGrid.Cell(place: NSRange(location: at - 1, length: length), range: NSRange(location: at, length: 1))
        })
        XCTAssertEqual(try page.put([d]).skipped, 0)
        let id = DecorationStore.WidgetID(layer: main, id: 5), s = page.text as NSString
        func isRevealed(_ part: String, _ text: NSString?) throws -> Bool {
            _ = page.store.select(PluginSelection(kind: .linear, ranges: [s.range(of: part)]), lines: page.lines, text: text)
            return try XCTUnwrap(page.store.table(id)).isRevealed
        }
        XCTAssertFalse(try isRevealed("2  ", s))
        XCTAssertTrue(try isRevealed("2  ", nil), "nobody knows that they are spaces")
        XCTAssertTrue(try isRevealed("2  \n|", s), "two rows")
        XCTAssertFalse(try isRevealed("2  ", s))
        // A new layer with the same selection.
        _ = try page.store.replace(main, with: [d], revision: page.store.revision, lines: page.lines, text: s)
        XCTAssertEqual(page.store.table(id)?.isRevealed, false)
    }

    func testEditOfTheTableTakesItOff() throws {
        for (r, new) in [(NSRange(location: 5, length: 0), "|"), (NSRange(location: 5, length: 2), ""), (NSRange(location: 14, length: 1), "")] {
            let (page, _) = try tablePage()
            XCTAssertEqual(page.edit(r, new).count, 1)
            XCTAssertNil(page.store.table(.init(layer: main, id: 5)))
            XCTAssertTrue(page.store.hasWidget(.init(layer: main, id: 5)), "the next layer can bring it back")
        }
    }

    // FR-W19, FR-W21, FR-W22
    func testWhatRevealsATable() throws {
        let (page, range) = try tablePage()
        func revealed(_ s: PluginSelection, isMatch: Bool = false, open: Bool = false) -> Bool {
            _ = page.store.select(s, isMatch: isMatch, openTable: open ? .init(layer: main, id: 5) : nil, lines: page.lines)
            return !page.revealed.isEmpty
        }
        func one(_ at: Int, _ length: Int = 0) -> PluginSelection { PluginSelection(kind: .linear, ranges: [NSRange(location: at, length: length)]) }
        XCTAssertFalse(revealed(one(5)), "a cursor is in a cell")
        XCTAssertFalse(revealed(one(4, 1)), "a part of a cell")
        XCTAssertFalse(revealed(one(0, page.text.length)), "the whole table")
        XCTAssertFalse(revealed(one(range.location, range.length)))
        XCTAssertTrue(revealed(one(4, 5)), "two cells")
        XCTAssertTrue(revealed(one(0, 5)), "an end inside")
        XCTAssertTrue(revealed(one(4, 1), isMatch: true))
        XCTAssertFalse(revealed(one(0, 1), isMatch: true))
        XCTAssertTrue(revealed(one(5), open: true))
        XCTAssertFalse(revealed(one(0), open: true), "the cursor has left it")
        XCTAssertTrue(revealed(PluginSelection(kind: .block, ranges: [NSRange(location: 15, length: 0)])))
        XCTAssertTrue(revealed(PluginSelection(kind: .multi, ranges: [NSRange(location: 0, length: 0), NSRange(location: 5, length: 0)])))
    }

    func testTableWithTheSameGridIsNotDrawnAgain() throws {
        let (page, _) = try tablePage()
        page.edit(NSRange(location: 0, length: 0), "yy")
        var same = Decoration(id: 5, .widget, NSRange(location: 4, length: 27))
        same.widgetKind = .table
        same.table = grid
        XCTAssertEqual(try page.put([same]), DecorationStore.Change())
    }
}
