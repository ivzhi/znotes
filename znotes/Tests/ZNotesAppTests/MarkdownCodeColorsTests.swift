import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Colors of the syntax in blocks of code of the WYSIWYG mode, in a real editor.
final class MarkdownCodeColorsTests: MarkdownEditorTestCase {
    private let size = NSSize(width: 600, height: 900)

    private func color(_ part: String, _ n: Int = 0, file: StaticString = #filePath, line: UInt = #line) -> NSColor? {
        attribute(.foregroundColor, at: range(part, n, file: file, line: line).location, as: NSColor.self)
    }
    private func assert(_ part: String, _ n: Int = 0, is kind: TokenKind?, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let shown = color(part, n, file: file, line: line)
        if let kind { XCTAssertEqual(shown, Theme.color(for: kind), "\(part) \(what)", file: file, line: line) } else {
            for k in [TokenKind.keyword, .string, .comment, .number, .tag, .attribute] { XCTAssertNotEqual(shown, Theme.color(for: k), "\(part) \(what)", file: file, line: line) }
        }
    }
    /// Every line on the screen has the colors a new editor would give it.
    private func assertFresh(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        func colors() -> [String] {
            (0..<editor.lineIndex.lineCount).flatMap { l -> [String] in
                guard let p = paragraph(at: editor.lineIndex.start(ofLine: l)) else { return [] }
                var out: [String] = []
                p.text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: p.text.length)) { c, r, _ in out.append("\(l) \(r) \(c ?? "-")") }
                return out
            }
        }
        let shown = colors()
        guard let tlm = tv.textLayoutManager else { return }
        tv.textStorage?.edited(.editedAttributes, range: NSRange(location: 0, length: tv.text.length), changeInLength: 0)
        tlm.invalidateLayout(for: tlm.documentRange)
        settle()
        XCTAssertEqual(shown, colors(), what, file: file, line: line)
    }

    func testLanguages() throws {
        try open("""
        ```js
        let js = 'q' // w
        ```

        ```py
        def py(): return 7 # w
        ```

        ```rust
        fn rust<'a>() {}
        ```

        ```HTML
        <b class="q">text</b>
        ```

        ``` c++ title="a"
        int cpp = 7;
        ```

        ~~~css
        css { color: "q" } /* w */
        ~~~

        ```nothing
        let none = 'q'
        ```

        ```
        let bare = 'q'
        ```

            let indented = 'q'

        let text = 'q'
        """, size: size)
        select(tv.text.length)
        assert("let js", is: .keyword); assert("'q' // w", is: .string); assert("// w", is: .comment); assert("js =", is: nil)
        assert("def", is: .keyword); assert("7 #", is: .number); assert("# w", is: .comment)
        assert("fn", is: .keyword)
        assert("b class", is: .tag); assert("class=", is: .attribute); assert("\"q\">", is: .string); assert("text<", is: nil)
        assert("int cpp", is: .keyword); assert("7;", is: .number)
        assert("\"q\" }", is: .string); assert("/* w", is: .comment)
        for part in ["let none", "'q'\n```\n\n```\n", "let bare", "let indented", "let text"] { assert(part, is: nil) }
        XCTAssertEqual(color("let none"), color("let text"))
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.undoManager.canUndo)
    }

    /// In both themes the colors are those of a file, and they are seen on the background of the code.
    func testColorsOnTheBackgroundOfCode() throws {
        for (name, page) in [(NSAppearance.Name.aqua, ThemeColors.light), (.darkAqua, .dark)] {
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                func rgb(_ c: NSColor) -> [Double] { let c = c.usingColorSpace(.sRGB)!; return [c.redComponent, c.greenComponent, c.blueComponent].map(Double.init) }
                func luminance(_ c: [Double]) -> Double {
                    let l = c.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
                    return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
                }
                func contrast(_ a: [Double], _ b: [Double]) -> Double { let l = [luminance(a), luminance(b)].sorted(); return (l[1] + 0.05) / (l[0] + 0.05) }
                let back = rgb(Theme.color(page.editorBackground)), soft = Theme.color(token: Decoration.Color.codeBackground.rawValue)!, alpha = Double(soft.usingColorSpace(.sRGB)!.alphaComponent)
                let under = zip(rgb(soft), back).map { $0 * alpha + $1 * (1 - alpha) }
                for kind in [TokenKind.keyword, .string, .comment, .number, .tag, .attribute] {
                    let color = rgb(Theme.color(for: kind)), onCode = contrast(color, under), onPage = contrast(color, back)
                    print("contrast \(name.rawValue) \(kind): \(String(format: "%.2f on code, %.2f in a file", onCode, onPage))")
                    XCTAssertGreaterThan(onCode, 0.85 * onPage, "\(name.rawValue) \(kind)")
                }
            }
        }
    }

    /// The marks of what is around the code are not a part of it, and a quote does not dim it.
    func testCodeInListsQuotesAndAlerts() throws {
        let text = """
        > ```js
        > /* one
        > two */ let a
        > ```

        - item
          ```js
          /* one
          two */ let a
          ```

        > [!NOTE]
        > ```js
        > /* one
        > two */ let a
        > ```

        > quote
        > > - ```js
        > >   /* one
        > >   two */ let a
        > >   ```

        end
        """
        for eol in ["\n", "\r\n"] {
            let source = text.replacingOccurrences(of: "\n", with: eol)
            try open(source, size: size)
            select(tv.text.length)
            for caret in [nil, 0, 1, 2, 3] as [Int?] {
                select(caret.map { range("two", $0).location } ?? tv.text.length)
                for n in 0..<4 {
                    for part in ["/* one", "one", "two", "*/"] { assert(part, n, is: .comment, "\(n), caret in \(caret ?? -1)") }
                    assert("let", n, is: .keyword, "\(n)")
                    XCTAssertEqual(color("a" + eol, n), n == 1 || n == 2 ? color("end") : .secondaryLabelColor, "\(n)")
                }
                // Seen when the caret is there, in the color of the quote.
                assert("> two", is: nil)
            }
            XCTAssertEqual(tv.string, source)
            XCTAssertFalse(doc.isDirty)
        }
    }

    /// A comment that is opened or closed changes the lines below it, also by Undo and with several cursors.
    func testAnEditRecolorsTheLinesBelow() throws {
        try open("```js\nlet a = 1\nlet b = 2 */ 3\nlet c = 4\n```\n\n```js\nlet d = 5\n```\n\nend", size: size)
        select(range("let a").location)
        type("/*")
        for part in ["let a", "let b"] { assert(part, is: .comment) }
        assert("let c", is: .keyword); assert("let d", is: .keyword); assert("3\n", is: .number)
        assertFresh("opened")
        tv.undoManager?.undo(); settle()
        for part in ["let a", "let b", "let c"] { assert(part, is: .keyword) }
        assertFresh("undone")
        tv.undoManager?.redo(); settle()
        assert("let b", is: .comment)
        grouped { tv.doCommand(by: #selector(NSResponder.deleteBackward(_:))) }
        settle()
        assert("let b", is: .keyword)
        assertFresh("deleted")

        tv.undoManager?.undo(); tv.undoManager?.undo(); settle()
        tv.setSelections([range("let a").location, range("let d").location].map { NSRange(location: $0, length: 0) })
        settle()
        type("/*")
        for part in ["let a", "let b", "let d"] { assert(part, is: .comment) }
        assert("let c", is: .keyword)
        assertFresh("several cursors")
    }

    /// The first letter in an empty block, and the last one at the end of the code.
    func testTypingAtTheEdges() throws {
        try open("```js\n\n```\n\nend", caret: 6, size: size)
        type("let a")
        assert("let", is: .keyword)
        type(" = 1")
        assert("1", is: .number)
        type("\n'q'")
        assert("'q'", is: .string)
        assertFresh("typed")
    }

    func testLanguageIsChanged() throws {
        let line = "let a = 1 # def\n"
        try open("```js\n" + String(repeating: line, count: 20) + "```\n\nend", size: size)
        assert("let", 9, is: .keyword); assert("def", 9, is: nil)
        let places = tv.drawnRows.map(\.minY)
        select(3, 2)
        type("python")
        assert("let", 9, is: nil); assert("def", 9, is: .comment); assert("1", 9, is: .number)
        assertFresh("python")
        select(3, 6)
        grouped { tv.doCommand(by: #selector(NSResponder.deleteBackward(_:))) }
        settle()
        for part in ["let", "1", "def"] { assert(part, 9, is: nil) }
        assertFresh("none")
        type("js")
        assert("let", 9, is: .keyword)
        XCTAssertEqual(tv.drawnRows.map(\.minY), places)
        assertFresh("js")
    }

    /// While a name is typed only the lines that get other colors are drawn again.
    func testOnlyLinesWithOtherColorsAreDrawnAgain() throws {
        try open("```c\n" + String(repeating: "plain words\n", count: 25) + "let a\n```\n\nend", size: size)
        func layouts(_ action: () -> Void) -> Int {
            let before = InvisiblesLayoutFragment.layouts
            action()
            return InvisiblesLayoutFragment.layouts - before
        }
        select(4)
        settle()
        assert("let a", is: nil)
        let moved = layouts { type("c") } // `cc` is the same language
        XCTAssertLessThan(moved, 12)
        select(3, 2)
        XCTAssertLessThan(layouts { type("js") }, 12)
        assert("let a", is: .keyword)
        assertFresh("js")
    }

    /// The caret in the block shows its fences and changes no color; an edit of the code or of the language moves no row.
    func testRowsStayInTheirPlaces() throws {
        try open("```js\n" + String(repeating: "let a = 'q' // w\n", count: 8) + "```\n\nend", size: size)
        select(tv.text.length)
        let kinds: [(String, TokenKind)] = [("let", .keyword), ("'q'", .string), ("// w", .comment)]
        for (part, kind) in kinds { assert(part, 5, is: kind) }
        func heights() -> [CGFloat] { tv.drawnRows.map(\.height) }
        select(range("let", 5).location)
        for (part, kind) in kinds { assert(part, 5, is: kind) }
        let inside = heights(), tops = tv.drawnRows.map(\.minY)
        type("/*")
        XCTAssertEqual(heights(), inside)
        XCTAssertEqual(tv.drawnRows.map(\.minY), tops)
        select(3, 2)
        type("sql")
        XCTAssertEqual(heights(), inside)
        XCTAssertEqual(tv.drawnRows.map(\.minY), tops)
    }

    func testSettingTurnsTheColorsOffAndOn() throws {
        try open("```js\nlet a = 1\n```\n\nend", size: size)
        select(tv.text.length)
        for isOn in [false, true, false] {
            var s = AppSettings()
            s.syntaxHighlighting = isOn
            editor.apply(settings: s)
            settle()
            assert("let", is: isOn ? .keyword : nil, "\(isOn)")
            assert("1", is: isOn ? .number : nil, "\(isOn)")
        }
    }

    /// The language of the tab colors what is around the code, not the code.
    func testLanguageOfTheTab() throws {
        try open("let 1\n\n```py\nlet = 2 # w\n```\n\n```nothing\nlet 3\n```", size: size)
        doc.languageOverride = .language("javascript")
        editor.apply(settings: AppSettings())
        settle()
        assert("let = 2", is: nil); assert("2", is: .number); assert("# w", is: .comment)
        assert("let 3", is: nil)
        assertFresh("js around")
    }

    /// Scrolled to, the lines of a long block have their colors, and those of an edit made far above.
    func testLongBlock() throws {
        let line = "let abc = f('q', 1) // note\n"
        try open("```js\n" + String(repeating: line, count: 1_400) + "```\n\nend", caret: 6, size: size)
        tv.scrollRangeToVisible(range("let", 900)); settle()
        assert("let", 900, is: .keyword)
        type("/*")
        tv.scrollRangeToVisible(range("let", 900)); settle()
        assert("let", 900, is: .comment)
        assert("'q'", 900, is: .comment)
        // Longer than the limit: one color.
        select(6, 2)
        type(String(repeating: line, count: 2_200))
        tv.scrollRangeToVisible(range("let", 900)); settle()
        assert("let", 900, is: nil)
    }

    func testWithoutTheCapability() throws {
        let all = PluginRuntime.hostCapabilities
        defer { PluginRuntime.hostCapabilities = all }
        PluginRuntime.hostCapabilities.remove("decorations.syntax")
        try open("```js\nlet a = 1\n```\n\nend", size: size)
        select(tv.text.length)
        assert("let", is: nil)
        XCTAssertTrue(try XCTUnwrap(attribute(.font, at: range("let").location, as: NSFont.self)).isFixedPitch)
    }

    /// The plugin is turned off: the source has no colors of the code.
    func testColorsGoWithTheMode() throws {
        try open("```js\nlet a = 1\n```\n\nend", size: size)
        assert("let", is: .keyword)
        run("mode-source")
        settle()
        assert("let", is: nil)
        run("mode-wysiwyg")
        try until { $0["formatted"] as? Bool == true }
        settle()
        assert("let", is: .keyword)
    }
}
