import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The WYSIWYG mode of the built-in Markdown plugin (plugins/markdown/build.sh) in a real editor: what is hidden, shown and
/// drawn. Numbers in comments are the criteria of the plan; files, menus and the network are in `MarkdownWysiwygE2ETests`.
final class MarkdownWysiwygTests: MarkdownEditorTestCase {
    private func isBold(_ location: Int) -> Bool {
        attribute(.font, at: location, as: NSFont.self)?.fontDescriptor.symbolicTraits.contains(.bold) == true
    }

    private func press(_ s: String) {
        grouped { tv.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        window.displayIfNeeded()
    }

    // MARK: What is shown

    // AC-W1: marks are hidden but on the line of the cursor, where the look stays.
    func testMarksAreShownInTheLineOfTheCaret() throws {
        try open("# A\n\n**b** c")
        XCTAssertEqual(shownText, "# A\n\nb c")
        XCTAssertTrue(isBold(range("b").location))
        let heading = try XCTUnwrap(attribute(.font, at: 2, as: NSFont.self)), text = try XCTUnwrap(attribute(.font, at: range("c").location, as: NSFont.self))
        XCTAssertGreaterThan(heading.pointSize, text.pointSize)
        select(range("c").location)
        XCTAssertEqual(shownText, "A\n\n**b** c")
        XCTAssertTrue(isBold(range("b").location), "the look stays")
        XCTAssertEqual(tv.string, "# A\n\n**b** c")
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.undoManager.canUndo)
        run("mode-source")
        XCTAssertEqual(shownText, tv.string)
        XCTAssertFalse(isBold(range("b").location))
    }

    // Each mode has its font, and the code is monospaced in both. CRLF: the text stays the same to a character.
    func testFontOfEveryMode() throws {
        let text = "# A\r\n\r\nword `c`\r\n\r\n```\r\nk\r\n```\r\n"
        try open(text)
        func isFixed(_ part: String, _ at: Int = 0) -> Bool? { attribute(.font, at: range(part).location + at, as: NSFont.self)?.isFixedPitch }
        for _ in 0..<2 {
            XCTAssertEqual(isFixed("word"), false)
            XCTAssertEqual(isFixed("`c`", 1), true)
            XCTAssertEqual(isFixed("k\r"), true)
            for at in 0...tv.text.length { tv.setSelectedRange(NSRange(location: at, length: 0)) }
            for mode in ["mode-source", "mode-split"] {
                run(mode)
                XCTAssertEqual(isFixed("word"), true, mode)
            }
            run("mode-wysiwyg")
            try until { $0["formatted"] as? Bool == true }
        }
        runtime.disable(id)
        settle()
        XCTAssertEqual(isFixed("word"), true, "without the plugin")
        XCTAssertEqual(tv.string, text)
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.undoManager.canUndo)
    }

    // FR-W4, FR-W6: every construction has its look; the code is monospaced also in a proportional font.
    func testLooks() throws {
        try open("\n~~s~~ *i* `c` [l](u)\n\n> q\n\n```\nk\n```\n\n- [x] d\n\n---\n\n###### h6\n\n##### h5\n")
        XCTAssertEqual(shownText, "\ns i c l\n\nq\n\n\nk\n\n\n▢ d\n\n▢\n\nh6\n\nh5\n")
        XCTAssertEqual(attribute(.strikethroughStyle, at: range("s").location, as: Int.self), NSUnderlineStyle.single.rawValue)
        let italic = range("*i*").location + 1
        XCTAssertTrue(attribute(.font, at: italic, as: NSFont.self)?.fontDescriptor.symbolicTraits.contains(.italic) == true || attribute(.obliqueness, at: italic, as: Double.self) != nil)
        XCTAssertEqual(attribute(.foregroundColor, at: range("[l]").location + 1, as: NSColor.self), .linkColor)
        for code in [range("`c`").location + 1, range("k").location] {
            XCTAssertEqual(attribute(.font, at: code, as: NSFont.self)?.isFixedPitch, true)
        }
        XCTAssertEqual(paragraph(at: range("q").location)?.look?.blocks.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(attribute(.font, at: range("h5").location, as: NSFont.self)).pointSize,
                             try XCTUnwrap(attribute(.font, at: range("h6").location, as: NSFont.self)).pointSize)
    }

    // A highlight is hidden marks and a color. The term of a definition is bold, its `:` is hidden. `~` is not a mark of a definition.
    func testHighlightsAndDefinitions() throws {
        try open("\n==h== a==b and c==d\n\nterm\n: > one\n  > two\n\nlength\n~ 5 km\n")
        XCTAssertEqual(shownText, "\nh a==b and c==d\n\nterm\none\n  two\n\nlength\n~ 5 km\n")
        let backgrounds = try XCTUnwrap(paragraph(at: range("h").location)?.look?.backgrounds)
        XCTAssertEqual(backgrounds.map(\.color), [Decoration.Color.highlight.rawValue])
        XCTAssertEqual(backgrounds.map(\.range), [NSRange(location: 0, length: 5)], "with its hidden marks")
        XCTAssertTrue(isBold(range("term").location))
        XCTAssertFalse(isBold(range("one").location) || isBold(range("length").location))
        select(range("h").location)
        XCTAssertTrue(shownText.hasPrefix("\n==h== a==b"), shownText)
        XCTAssertFalse(doc.isDirty)
    }

    // Emoji by name: in the font of its line, the line is as high with the cursor in it as without, copying gives the name.
    func testEmojiByName() throws {
        let text = "# :tent: A\n\n:tent:\n\nx :cat: a:b:c\n\nplain"
        try open(text, caret: (text as NSString).range(of: "plain").location)
        XCTAssertEqual(shownText, "▢ A\n\n▢\n\nx ▢ a:b:c\n\nplain")
        let size = { (line: Int) in
            let shown = self.paragraph(at: self.editor.lineIndex.start(ofLine: line))?.look?.widgets.first?.text
            return (shown?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
        }
        XCTAssertGreaterThan(size(0), size(2), "large in a heading")
        let rows = (0..<7).map { y(ofLine: $0) }
        for line in [0, 2, 4] {
            select(editor.lineIndex.start(ofLine: line))
            for (l, row) in rows.enumerated() { XCTAssertEqual(y(ofLine: l), row, accuracy: 1, "caret in \(line), line \(l)") }
        }
        select(range("plain").location)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        tv.setSelectedRange(NSRange(location: 0, length: tv.text.length))
        XCTAssertTrue(tv.writeSelection(to: board, types: tv.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), text)
        XCTAssertFalse(doc.isDirty)
    }

    // Indexes: hidden marks, and the line is as high with the cursor in it as without. One `~` does not strike out.
    func testIndexes() throws {
        for eol in ["\n", "\r\n"] {
            let text = "H~2~O and x^2^\nplain\n~~s~~ 2^10 and 3^4, ~5 min and ~10\n".replacingOccurrences(of: "\n", with: eol)
            try open(text, caret: (text as NSString).range(of: "plain").location)
            let shown = "H2O and x2\nplain\ns 2^10 and 3^4, ~5 min and ~10\n".replacingOccurrences(of: "\n", with: eol)
            XCTAssertEqual(shownText, shown)
            XCTAssertLessThan(try XCTUnwrap(attribute(.baselineOffset, at: 2, as: CGFloat.self)), 0)
            XCTAssertGreaterThan(try XCTUnwrap(attribute(.baselineOffset, at: range("^2^").location + 1, as: CGFloat.self)), 0)
            XCTAssertNil(attribute(.strikethroughStyle, at: 2, as: Int.self))
            XCTAssertEqual(attribute(.strikethroughStyle, at: range("s~~").location, as: Int.self), 1)
            func height(_ at: Int) throws -> CGFloat {
                let tlm = try XCTUnwrap(tv.textLayoutManager)
                tlm.ensureLayout(for: tlm.documentRange)
                let place = try XCTUnwrap(tlm.location(tlm.documentRange.location, offsetBy: at))
                return try XCTUnwrap(tlm.textLayoutFragment(for: place)).layoutFragmentFrame.height
            }
            let line = try height(range("plain").location)
            XCTAssertEqual(try height(0), line, accuracy: 0.01)
            select(0)
            XCTAssertTrue(shownText.hasPrefix("H~2~O and x^2^"), shownText)
            XCTAssertEqual(try height(0), line, accuracy: 0.01)
            for mode in ["mode-source", "mode-wysiwyg"] { run(mode) }
            for at in 0...tv.text.length { tv.setSelectedRange(NSRange(location: at, length: 0)) }
            settle()
            XCTAssertEqual(tv.string, text)
            XCTAssertFalse(doc.isDirty)
        }
    }

    // IVZH-284: the name of a footnote is raised and has the color of a link, `{#id}` of a heading is hidden. Reading changes
    // nothing in the file.
    func testFootnotesAndNamesOfHeadings() throws {
        for eol in ["\n", "\r\n"] {
            let lines = { (s: String) in s.replacingOccurrences(of: "\n", with: eol) }
            let text = lines("plain\na[^имя] [^нет]\n\n[^имя]: > b\n    > c\n\n## Head {#id}\n\n## Other {a=b}\n")
            try open(text, caret: 0)
            XCTAssertEqual(shownText, lines("plain\naимя [^нет]\n\nимя b\n    c\n\nHead\n\nOther {a=b}\n"))
            for name in [range("[^имя]").location + 2, range("[^имя]:").location + 2] {
                XCTAssertEqual(attribute(.foregroundColor, at: name, as: NSColor.self), .linkColor)
                XCTAssertGreaterThan(try XCTUnwrap(attribute(.baselineOffset, at: name, as: CGFloat.self)), 0)
            }
            select(range("Head").location)
            XCTAssertTrue(shownText.contains("## Head {#id}"), shownText)
            for mode in ["mode-source", "mode-wysiwyg"] { run(mode) }
            for at in 0...tv.text.length { tv.setSelectedRange(NSRange(location: at, length: 0)) }
            settle()
            XCTAssertEqual(tv.string, text)
            XCTAssertFalse(doc.isDirty)
        }
    }

    // IVZH-285: the name of an alert in place of `[!NOTE]`, a bar of its color, a title in bold. Reading changes nothing in the file.
    func testAlerts() throws {
        let kinds: [(String, Decoration.Color, NSColor)] = [("[!NOTE]", .link, .linkColor), ("[!Tip]", .success, .systemGreen), ("[!important]", .important, .systemPurple),
                                                            ("[!WARNING]", .warning, .systemOrange), ("[!CAUTION]", .error, .systemRed)]
        let names = [L("Примечание", "Note"), L("Совет", "Tip"), L("Важно", "Important"), L("Предупреждение", "Warning"), L("Осторожно", "Caution")]
        for eol in ["\n", "\r\n"] {
            let lines = { (s: String) in s.replacingOccurrences(of: "\n", with: eol) }
            let text = lines("plain\n\n" + kinds.map { "> \($0.0)\n> \($0.0.lowercased()) text\n\n" }.joined()
                + "- item\n  > [!TIP]\n  > > quote\n  >\n  > - [ ] b\n\n> [!NOTE] Own **title**\n> x\n\n> [!NOPE]\n> y\n")
            try open(text, size: NSSize(width: 600, height: 900))
            let shown = "plain\n\n" + kinds.map { "▢\n\($0.0.lowercased()) text\n\n" }.joined()
            XCTAssertEqual(shownText, lines(shown + "▢ item\n  ▢\n  quote\n  \n  ▢ b\n\nOwn **title**\nx\n\n[!NOPE]\ny\n"))
            for (i, kind) in kinds.enumerated() {
                let at = range(kind.0).location, look = try XCTUnwrap(paragraph(at: at)?.look), label = try XCTUnwrap(look.widgets.first?.text)
                XCTAssertEqual(look.blocks.map(\.bar), [kind.1.rawValue], kind.0)
                XCTAssertEqual(label.string, names[i])
                XCTAssertEqual(label.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, kind.2)
                XCTAssertEqual((label.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold), true)
                XCTAssertEqual(paragraph(at: at + kind.0.utf16.count + eol.utf16.count + 2)?.look?.blocks.map(\.bar), [kind.1.rawValue], "the next line")
            }
            XCTAssertEqual(paragraph(at: range("quote").location)?.look?.blocks.map(\.bar), [Decoration.Color.success.rawValue, Decoration.Color.quoteBar.rawValue])
            XCTAssertTrue(isBold(range("Own").location))
            XCTAssertEqual(attribute(.foregroundColor, at: range("title").location, as: NSColor.self), .linkColor)
            XCTAssertEqual(paragraph(at: range("[!NOPE]").location)?.look?.blocks.map(\.bar), [Decoration.Color.quoteBar.rawValue])
            select(range("Own").location)
            XCTAssertTrue(shownText.contains("> [!NOTE] Own"), shownText)
            select(range("[!Tip]").location)
            XCTAssertTrue(shownText.contains("> [!Tip]"), shownText)
            for mode in ["mode-source", "mode-wysiwyg"] { run(mode) }
            for at in 0...tv.text.length { tv.setSelectedRange(NSRange(location: at, length: 0)) }
            settle()
            XCTAssertEqual(tv.string, text)
            XCTAssertFalse(doc.isDirty)
            XCTAssertFalse(doc.undoManager.canUndo)
        }
    }

    // znotes from before either capability: a quote with its source.
    func testAlertsWithoutTheCapabilities() throws {
        let all = PluginRuntime.hostCapabilities
        defer { PluginRuntime.hostCapabilities = all }
        for name in ["decorations.widget.text", "decorations.color.alerts"] {
            PluginRuntime.hostCapabilities = all.subtracting([name])
            try open("plain\n\n> [!NOTE]\n> a\n\n> [!TIP] Own\n\n---\n")
            XCTAssertEqual(shownText, "plain\n\n[!NOTE]\na\n\n[!TIP] Own\n\n▢\n", name)
            for part in ["[!NOTE]", "[!TIP]"] {
                XCTAssertEqual(paragraph(at: range(part).location)?.look?.blocks.map(\.bar), [Decoration.Color.quoteBar.rawValue], name)
            }
            XCTAssertFalse(isBold(range("Own").location), name)
        }
    }

    // An alert typed letter by letter; the button "Quote" takes its mark away.
    func testAlertFromTheKeyboard() throws {
        try open("")
        for c in "> [!TIP]\n> a\n\nb" { type(String(c)) }
        try until { $0["formatted"] as? Bool == true }
        XCTAssertEqual(shownText, "▢\na\n\nb")
        XCTAssertEqual(paragraph(at: 0)?.look?.widgets.first?.text?.string, L("Совет", "Tip"))
        select(range("a").location)
        run("quote")
        try until { $0["formatted"] as? Bool == true }
        XCTAssertEqual(tv.string, "> [!TIP]\na\n\nb")
    }

    // znotes from before the capability: the index is only smaller.
    func testIndexesWithoutTheCapability() throws {
        let all = PluginRuntime.hostCapabilities
        defer { PluginRuntime.hostCapabilities = all }
        PluginRuntime.hostCapabilities.remove("decorations.style.script")
        try open("H~2~O\nplain", caret: 7)
        XCTAssertEqual(shownText, "H2O\nplain")
        XCTAssertNil(attribute(.baselineOffset, at: 2, as: CGFloat.self))
        let plain = try XCTUnwrap(attribute(.font, at: 0, as: NSFont.self))
        XCTAssertEqual(try XCTUnwrap(attribute(.font, at: 2, as: NSFont.self)).pointSize, 0.7 * plain.pointSize, accuracy: 0.01)
    }

    // `~` typed over a word goes around it: an index. The second one makes it struck out.
    func testTildesFromTheKeyboard() throws {
        try open("x word y\nnext")
        tv.setSelectedRange(range("word"))
        press("~")
        settle()
        XCTAssertEqual(tv.string, "x ~word~ y\nnext")
        XCTAssertLessThan(try XCTUnwrap(attribute(.baselineOffset, at: range("word").location, as: CGFloat.self)), 0)
        press("~")
        settle()
        XCTAssertEqual(tv.string, "x ~~word~~ y\nnext")
        XCTAssertNil(attribute(.baselineOffset, at: range("word").location, as: CGFloat.self))
        XCTAssertEqual(attribute(.strikethroughStyle, at: range("word").location, as: Int.self), 1)
    }

    // `=` typed twice over a word goes around it both times: a highlight.
    func testHighlightFromTheKeyboard() throws {
        try open("one word here\nnext\n")
        tv.setSelectedRange(range("word"))
        for _ in 0..<2 { tv.insertText("=", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        settle()
        XCTAssertEqual(tv.string, "one ==word== here\nnext\n")
        XCTAssertEqual(tv.selectedRange(), range("word"))
        select(range("next").location)
        XCTAssertEqual(shownText, "one word here\nnext\n")
        XCTAssertEqual(paragraph(at: 0)?.look?.backgrounds.map(\.range), [NSRange(location: 4, length: 8)])
    }

    // 6, FR-W2: a block of code as a whole, every line of a block selection and of several cursors, the ends of a selection
    // (the current match of a search is one).
    func testWhatTheCaretReveals() throws {
        try open("*a*\n*b*\n*c*\n\n```\none\ntwo\n```\n*d*")
        func hidden() -> Bool { isHidden(range("```").location) && isHidden(range("```", 1).location) }
        XCTAssertTrue(hidden())
        for line in ["```", "one", "two"] {
            select(range(line).location + 1)
            XCTAssertFalse(isHidden(range("```").location) || isHidden(range("```", 1).location), line)
            XCTAssertTrue(isHidden(0))
        }
        select(range("*d*").location)
        XCTAssertTrue(hidden())

        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 2, headColumn: 1))
        settle()
        XCTAssertTrue(shownText.hasPrefix("*a*\n*b*\n*c*\n"), shownText)
        select(range("*d*").location)
        XCTAssertTrue(shownText.hasPrefix("a\nb\nc\n"), shownText)
        select(1)
        tv.addCaret(at: 9)
        settle()
        XCTAssertTrue(shownText.hasPrefix("*a*\nb\n*c*\n"), shownText)
        select(1, 9) // from the first line to the third
        XCTAssertTrue(shownText.hasPrefix("*a*\nb\n*c*\n"), shownText)
    }

    // 7, FR-W1: without the keyboard the last line of the cursor stays as it is.
    func testLineStaysRevealedWithoutTheKeyboard() throws {
        try open("*a*\n\n*b*", caret: 1)
        let search = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20)), terminal = NSTextView(frame: NSRect(x: 0, y: 30, width: 100, height: 20))
        for other in [search, terminal] as [NSView] {
            tv.addSubview(other)
            XCTAssertTrue(window.makeFirstResponder(other))
            settle()
            XCTAssertFalse(window.firstResponder === tv)
            XCTAssertEqual(shownText, "*a*\n\nb")
            window.makeFirstResponder(tv)
            other.removeFromSuperview()
        }
        settle()
        XCTAssertEqual(shownText, "*a*\n\nb")
    }

    // 9: a bold word stays bold in every frame while it is typed in, also when the parser is slow.
    func testBoldTextDoesNotBlink() throws {
        for slow in [false, true] {
            try open("one\n\nsome **bold** text", caret: 14)
            if slow { run("test-slow:200") }
            var plain = 0, frames = 0
            tv.onLayout = { [unowned self] in
                frames += 1
                if !isBold(12) || !isBold(14) { plain += 1 }
            }
            for letter in ["x", "y", " ", "z"] { press(letter) }
            for _ in 0..<2 {
                grouped { tv.deleteBackward(nil) }
                window.displayIfNeeded()
            }
            XCTAssertGreaterThanOrEqual(frames, 6)
            XCTAssertEqual(plain, 0, "slow: \(slow)")
            tv.onLayout = nil
            try until { $0["formatted"] as? Bool == true }
            let parsed = try XCTUnwrap(state()["parsed"] as? [Int])
            XCTAssertGreaterThan(slow ? parsed[1] : parsed[0], 0, "\(parsed)")
            XCTAssertEqual(tv.string, "one\n\nsome **boxyld** text")
            select(0)
            XCTAssertEqual(shownText, "one\n\nsome boxyld text")
            run("test-slow:0")
        }
    }

    // 10, NFR-7: a very long line is plain, its neighbors are not.
    func testVeryLongLine() throws {
        let long = "**b** " + String(repeating: "x", count: 10_001)
        try open("\n**a**\n\n\(long)\n\n**c**")
        XCTAssertNil(paragraph(at: range("**b**").location)?.look)
        XCTAssertFalse(isHidden(range("**b**").location))
        XCTAssertTrue(isHidden(range("**a**").location))
        XCTAssertTrue(isHidden(range("**c**").location))
        XCTAssertFalse(isBold(range("**b**").location + 2))
        XCTAssertTrue(isBold(range("**c**").location + 2))
    }

    // AC-W11, FR-W5: what is not finished and what is not Markdown stays as it is.
    func testWhatIsNotRecognizedIsShown() throws {
        for text in ["\n**not closed", "\n```\nnot closed", "\n<div>\n**x**\n</div>", "\n[a]: http://b", "\n| a | b |\n|---|\n| c | d |", "---\na: *b*\n---\n"] {
            try open(text)
            XCTAssertEqual(shownText, text)
            window.close()
        }
        try open("\n**not closed")
        select(range("closed").location + 6)
        type("**")
        select(0)
        XCTAssertEqual(shownText, "\nnot closed", "it is finished now")
    }

    // FR-W7, FR-W21, AC-W10: a block over a hidden mark works with the columns of the source.
    func testBlockSelectionTypesByTheSource() throws {
        let text = "abcdef\na**b**\nabcdef\n\nend"
        try open(text, caret: (text as NSString).length)
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 2, headColumn: 4))
        settle()
        type("x")
        XCTAssertEqual(tv.string, "abxef\na*x**\nabxef\n\nend")
    }

    // MARK: Images

    private func picture(_ name: String, _ width: Int, _ height: Int) throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 3,
                                                 hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: support.appendingPathComponent(name))
    }

    private func images() -> [NSView] { tv.subviews.filter { !$0.isHidden && $0.className.contains("ZNMarkdownImage") } }

    // 17, FR-W9: not wider than the text, not higher than its visible part, not larger than itself, also in another window.
    func testSizeOfImages() throws {
        try picture("small.png", 40, 30)
        try picture("wide.png", 1000, 100)
        try picture("high.png", 100, 2000)
        try open("\n![s](small.png)\n\n![w](wide.png)\n\n![h](high.png)\n", size: NSSize(width: 600, height: 700))
        try until { ($0["images"] as? [String: String])?.values.filter { $0.hasPrefix("image") }.count == 3 }
        func check(line: UInt = #line) throws {
            settle()
            let clip = editor.scrollView.contentView
            let width = tv.visibleWidth - 2 * tv.textContainerInset.width - 2 * (tv.textContainer?.lineFragmentPadding ?? 0)
            let height = clip.bounds.height - clip.contentInsets.top - clip.contentInsets.bottom
            let images = try XCTUnwrap(state()["images"] as? [String: String])
            func size(_ name: String) throws -> NSSize {
                let numbers = try XCTUnwrap(images[name]).components(separatedBy: "(").last?.dropLast().components(separatedBy: ", ").compactMap(Double.init) ?? []
                return NSSize(width: numbers[0], height: numbers[1])
            }
            XCTAssertEqual(try size("small.png"), NSSize(width: 40, height: 30), line: line)
            XCTAssertEqual(try size("wide.png").width, min(1000, width), accuracy: 1.5, line: line)
            XCTAssertEqual(try size("wide.png").height, min(1000, width) / 10, accuracy: 1.5, line: line)
            XCTAssertEqual(try size("high.png").height, height, accuracy: 1.5, line: line)
            for i in self.images() { XCTAssertLessThanOrEqual(i.frame.width, width + 1, line: line) }
        }
        tv.scrollToEndOfDocument(nil)
        try check()
        window.setContentSize(NSSize(width: 400, height: 500))
        runtime.scrolled(doc) // the window controller tells it about every change of the size
        settle()
        // TextKit lays an image out when it comes to the screen.
        tv.scrollToBeginningOfDocument(nil)
        try until { ($0["images"] as? [String: String])?["wide.png"]?.contains("(3") == true }
        tv.scrollToEndOfDocument(nil)
        try check()
    }

    // Text and images keep the margins of the settings; the plugin hears of new ones.
    func testMarginsOfTheEditor() throws {
        try picture("wide.png", 3000, 100)
        try open("text\n\n![w](wide.png)\n", size: NSSize(width: 600, height: 400))
        for margin in [9, 60] {
            var s = AppSettings()
            s.textMargin = margin
            editor.apply(settings: s)
            runtime.hostSettingChanged("host.text_margin")
            settle()
            XCTAssertEqual(try XCTUnwrap(tv.caretRect(at: 0)).minX, CGFloat(margin), accuracy: 0.01)
            let width = tv.visibleWidth - 2 * CGFloat(margin)
            try until { _ in self.images().first.map { abs($0.frame.width - width) <= 2 && abs($0.frame.minX - CGFloat(margin)) <= 2 } == true }
        }
    }

    // An image is made for the size it is shown at. In a larger window it is made again, unless its file is gone.
    func testImagesAreSharp() throws {
        try picture("wide.png", 3000, 300)
        try picture("gone.png", 3000, 300)
        try picture("high.png", 300, 6000)
        try open("\n![w](wide.png)\n\n![g](gone.png)\n\n![h](high.png)\n", size: NSSize(width: 400, height: 700))
        func pixels(_ state: [String: Any], _ name: String) -> [Double] { (state["pixels"] as? [String: [Double]])?[name] ?? [0, 0] }
        func shown(_ state: [String: Any], _ name: String) -> [Double] {
            let what = (state["images"] as? [String: String])?[name] ?? ""
            let numbers = what.components(separatedBy: "(").last?.dropLast().components(separatedBy: ", ").compactMap(Double.init) ?? []
            return numbers.count == 2 ? numbers : [.infinity, .infinity]
        }
        let scale = window.backingScaleFactor
        /// Enough pixels, and not many more than needed.
        func isSharp(_ state: [String: Any], _ name: String) -> Bool {
            zip(pixels(state, name), shown(state, name)).allSatisfy { $0 >= $1 * scale && $0 <= ($1 + 2) * scale }
        }
        try until { isSharp($0, "wide.png") && isSharp($0, "gone.png") }
        tv.scrollToEndOfDocument(nil)
        try until { isSharp($0, "high.png") }
        tv.scrollToBeginningOfDocument(nil)
        let before = try state()
        try FileManager.default.removeItem(at: support.appendingPathComponent("gone.png"))
        window.setContentSize(NSSize(width: 900, height: 700))
        runtime.scrolled(doc)
        settle()
        try until { shown($0, "wide.png")[0] > 600 && isSharp($0, "wide.png") }
        let after = try state()
        XCTAssertGreaterThan(pixels(after, "wide.png")[0], pixels(before, "wide.png")[0])
        XCTAssertEqual(pixels(after, "gone.png"), pixels(before, "gone.png"), "the one for a smaller window stays")
        XCTAssertGreaterThan(shown(after, "gone.png")[0], 600)
    }

    // 8 of the plan: an image keeps its view while the text above it changes, and gets another one with another address.
    func testImageKeepsItsView() throws {
        try picture("a.png", 40, 30)
        try picture("b.png", 50, 30)
        try open("x\n\n![a](a.png)\n\nend")
        try until { ($0["images"] as? [String: String])?["a.png"]?.hasPrefix("image (40") == true }
        let view = try XCTUnwrap(images().first)
        type("yy\n")
        XCTAssertTrue(images().first === view)
        try until { ($0["images"] as? [String: String])?["a.png"]?.hasPrefix("image (40") == true }
        select(range("a.png").location)
        XCTAssertTrue(images().isEmpty, "the source")
        select(0)
        XCTAssertTrue(images().first === view)
        select(range("a.png").location, 1)
        type("b")
        select(0)
        try until { ($0["images"] as? [String: String])?["b.png"]?.hasPrefix("image (50") == true }
        XCTAssertFalse(images().first === view)
    }

    /// A click on an image is one on its text: the source is shown.
    func testClickOnAnImageShowsItsSource() throws {
        try picture("a.png", 80, 60)
        try open("x\n\n![a](a.png)\n\nend")
        try until { ($0["images"] as? [String: String])?["a.png"]?.hasPrefix("image (80") == true }
        let image = try XCTUnwrap(images().first)
        XCTAssertNil(image.hitTest(image.superview!.convert(NSPoint(x: image.frame.midX, y: image.frame.midY), to: image.superview)))
        drag([NSPoint(x: image.frame.midX, y: image.frame.midY)])
        XCTAssertEqual(shownText, "x\n\n![a](a.png)\n\nend")
    }

    // MARK: Editing

    // 14, FR-W10: one character, the selection and the scroll position stay, one step of Undo.
    func testClickOnACheckBox() throws {
        let items = (0..<60).map { "- [\($0 % 2 == 0 ? " " : "x")] item \($0)" }.joined(separator: "\n")
        try open(items + "\n\nend", caret: 0)
        select((items as NSString).length + 4)
        tv.scrollRangeToVisible(range("item 45"))
        settle()
        let place = tv.visibleRect.minY, box = range("item 45").location - 4
        XCTAssertEqual(paragraph(at: box)?.look?.widgets.count, 1)
        drag([point(box, dx: 5)])
        XCTAssertEqual((tv.string as NSString).substring(with: NSRange(location: box, length: 3)), "[ ]")
        XCTAssertEqual((tv.string as NSString).replacingCharacters(in: NSRange(location: box, length: 3), with: "[x]"), items + "\n\nend")
        XCTAssertEqual(tv.selectedRange().location, (items as NSString).length + 4)
        XCTAssertEqual(tv.visibleRect.minY, place)
        drag([point(box, dx: 5)])
        XCTAssertEqual(tv.string, items + "\n\nend", "and back")
        doc.undoManager.undo()
        settle()
        XCTAssertEqual((tv.string as NSString).substring(with: NSRange(location: box, length: 3)), "[ ]")
    }

    /// One more digit in the line numbers makes the text narrower; the place on the screen stays.
    func testEnterThatAddsADigitToTheLineNumbers() throws {
        let paragraph = "**bold** and *italic* " + String(repeating: "some words ", count: 12)
        try open((0..<999).map { $0 % 10 == 0 ? "## Heading \($0)" : $0 % 2 == 0 ? "" : "\($0) " + paragraph }.joined(separator: "\n"))
        let editor = doc.editor!
        editor.goTo(line: 500)
        settle()
        let top = try XCTUnwrap(tv.visibleRows().first).range.location, width = editor.ruler.ruleThickness
        press("\n")
        for _ in 0..<5 {
            settle()
            window.displayIfNeeded()
            let row = try XCTUnwrap(tv.visibleRows().first).range
            XCTAssertTrue(NSLocationInRange(top, row), "\(row) instead of \(top)")
            XCTAssertTrue(tv.visibleRows().contains { NSLocationInRange(tv.selectedRange().location, $0.range) }, "the caret")
        }
        XCTAssertEqual(editor.lineIndex.lineCount, 1_000)
        XCTAssertGreaterThan(editor.ruler.ruleThickness, width)
    }
}
