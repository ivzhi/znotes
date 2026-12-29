import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Colors are changed only where they differ, and they are still the right ones after every change. What TextKit has is
/// compared with a highlighter that sees the text for the first time.
final class HighlightUpdateTests: XCTestCase {
    private var doc: Document!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }
    private var window: NSWindow!

    private static let html = (0..<9_000).map { i in
        String(repeating: "  ", count: i % 7) + "<div class=\"c\(i)\">" + String(repeating: "word \(i % 13) ", count: i * 7 % 29) + "</div>\n"
    }.joined()
    private static let code = (0..<3_000).map { "let a\($0) = f(\($0), \"s\"); // note\n" }.joined()

    private func make(_ text: String, name: String = "a.js", settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        doc = Document(text: text, fileURL: URL(fileURLWithPath: "/tmp/\(name)"), untitledNumber: nil)
        editor = doc.makeEditorIfNeeded(settings: settings)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        editor.willShow()
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
        doc.undoManager.groupsByEvent = false
        settle()
    }

    override func tearDown() {
        window?.close()
        super.tearDown()
    }

    /// Everything scheduled so far, and what it schedules, is done.
    private func settle() {
        for _ in 0..<3 {
            var done = false
            DispatchQueue.main.async { done = true }
            while !done { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            window.displayIfNeeded()
        }
    }

    private func grouped(_ action: () -> Void) {
        doc.undoManager.beginUndoGrouping()
        action()
        doc.undoManager.endUndoGrouping()
    }

    private func replace(_ r: NSRange, _ s: String) { grouped { tv.insertText(s, replacementRange: r) } }

    private func scroll(by dy: CGFloat) {
        let clip = editor.scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + dy))
        editor.scrollView.reflectScrolledClipView(clip)
    }

    private func recolored(_ action: () -> Void) -> Int {
        let before = EditorController.recolored
        action()
        settle()
        return EditorController.recolored - before
    }

    // MARK: What TextKit has

    private func attributes(_ key: NSAttributedString.Key, in r: NSRange) -> [NSColor?] {
        var out = [NSColor?](repeating: nil, count: r.length)
        guard let tlm = tv.textLayoutManager, let start = tlm.location(tlm.documentRange.location, offsetBy: r.location) else { return out }
        tlm.enumerateRenderingAttributes(from: start, reverse: false) { _, attributes, range in
            let a = tlm.offset(from: start, to: range.location), b = tlm.offset(from: start, to: range.endLocation)
            guard a < r.length else { return false }
            if let color = attributes[key] as? NSColor { for i in max(0, a)..<min(r.length, b) { out[i] = color } }
            return true
        }
        return out
    }

    private func paragraphsOnScreen() -> [InvisiblesLayoutFragment] {
        guard let tlm = tv.textLayoutManager, let first = tv.visibleRows().first, let last = tv.visibleRows().last,
              let start = tlm.location(tlm.documentRange.location, offsetBy: first.paragraph.location) else { return [] }
        var out: [InvisiblesLayoutFragment] = []
        tlm.enumerateTextLayoutFragments(from: start, options: []) { fragment in
            guard let f = fragment as? InvisiblesLayoutFragment, f.characterRange!.location <= last.range.location else { return false }
            out.append(f)
            return true
        }
        return out
    }

    private func check(_ what: String, brackets: [Int] = [], file: StaticString = #filePath, line: UInt = #line) {
        settle()
        guard let r = editor.visibleCharacterRange(margin: 0) else { return XCTFail("nothing on the screen", file: file, line: line) }
        var wanted = [NSColor?](repeating: nil, count: r.length)
        if editor.settings.syntaxHighlighting, let language = doc.language {
            for t in SyntaxHighlighter(language: language).tokens(in: tv.text, range: r) {
                for i in t.range.location..<NSMaxRange(t.range) { wanted[i - r.location] = Theme.color(for: t.kind) }
            }
        }
        let shown = attributes(.foregroundColor, in: r)
        if let i = shown.indices.first(where: { shown[$0] != wanted[$0] }) {
            let near = NSIntersectionRange(NSRange(location: r.location + i - 10, length: 30), NSRange(location: 0, length: tv.text.length))
            XCTFail("\(what): wrong color at \(r.location + i), near \(tv.text.substring(with: near).debugDescription)", file: file, line: line)
        }
        let backgrounds = attributes(.backgroundColor, in: r)
        XCTAssertEqual(backgrounds.indices.filter { backgrounds[$0] != nil }.map { $0 + r.location }, brackets, "\(what): brackets", file: file, line: line)
    }

    // MARK: Only what differs is changed

    func testTypingRecolorsOnlyTheChangedCharacters() {
        for wrap in [true, false] {
            var s = AppSettings()
            s.wrapLines = wrap
            make(Self.html, name: "a.html", settings: s)
            editor.goTo(line: 4_500)
            settle()
            // Inside the text of a line, inside a value of an attribute and in the name of a tag.
            for part in ["word", "class=\"c", "div"] {
                let line = editor.lineIndex.contentRange(ofLine: 4_499)
                let place = tv.text.range(of: part, options: [], range: line)
                tv.setSelectedRange(NSRange(location: NSMaxRange(place), length: 0))
                settle()
                let counts = (0..<10).map { _ in
                    recolored { grouped { tv.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0)) } }
                }
                XCTAssertLessThanOrEqual(counts.max()!, 20, "after \(part), wrap \(wrap): \(counts)")
                check("typing after \(part), wrap \(wrap)")
            }
        }
    }

    func testScrollingColorsOnlyTheNewLines() {
        make(Self.html, name: "a.html")
        editor.goTo(line: 4_500)
        settle()
        let first = tv.visibleRows().first!.range.location
        let steps = (0..<60).map { _ in recolored { scroll(by: 48) } }
        let passed = tv.visibleRows().last!.range.location - first
        XCTAssertGreaterThan(steps.filter { $0 == 0 }.count, 30, "nothing to do while the screen is inside the colored text: \(steps)")
        XCTAssertLessThan(steps.reduce(0, +), passed + 2 * 3_000, "no character twice: \(steps)")
        check("scrolled down")
        XCTAssertEqual(recolored { for _ in 0..<60 { scroll(by: -48); settle() } }, 0, "these lines have their colors")
        check("scrolled back")
    }

    func testMovingTheCaretRecolorsNothing() {
        make(Self.code)
        XCTAssertEqual(recolored {
            for i in 0..<20 { tv.setSelectedRange(NSRange(location: i * 7, length: 0)); settle() }
        }, 0)
    }

    /// Colors of the places passed long ago are removed, and the ones around the screen stay.
    func testALongWayDownKeepsTheColorsRight() {
        make(Self.html, name: "a.html")
        for i in 0..<120 {
            scroll(by: 1_500)
            if i % 10 == 0 { check("step \(i)") } else { settle() }
        }
        check("at the end")
        editor.goTo(line: 1)
        check("back at the start")
    }

    // MARK: The colors are right

    func testColorsAfterEditsAndTheirUndo() {
        make(Self.code)
        editor.goTo(line: 1_500)
        settle()
        check("start")
        let start = editor.lineIndex.start(ofLine: 1_499)
        let edits: [(String, NSRange, String)] = [
            ("a letter in a keyword", NSRange(location: start + 1, length: 0), "x"),
            ("a letter after a keyword", NSRange(location: start + 3, length: 0), "x"),
            ("a quote", NSRange(location: start, length: 0), "\""),
            ("a line break", NSRange(location: start + 2, length: 0), "\n"),
            ("a pasted block", NSRange(location: start, length: 0), "/* one\ntwo */ let x = 1;\nif (x) { return \"a\" }\n"),
            ("a deleted block", NSRange(location: start - 20, length: 200), ""),
            ("an opened comment", NSRange(location: start, length: 0), "/*"),
            ("a comment opened above the screen", NSRange(location: 0, length: 0), "/*"),
            ("a much shorter text", NSRange(location: 40, length: tv.text.length - 80), "/*"),
        ]
        for (name, range, text) in edits {
            replace(range, text)
            check(name)
            doc.undoManager.undo()
            check(name + ", undone")
            doc.undoManager.redo()
            check(name + ", done again")
            doc.undoManager.undo()
            check(name + ", undone again")
            if tv.selectedRange().location < start - 500 || tv.selectedRange().location > start + 500 { editor.goTo(line: 1_500) }
        }
    }

    func testCommentOpenedAndClosedAboveTheScreen() {
        make(Self.code)
        editor.goTo(line: 1_500)
        settle()
        let storage = tv.textStorage!
        // As another window or a plugin would do it: the caret and the screen stay where they are.
        func edit(_ r: NSRange, _ s: String) {
            grouped {
                XCTAssertTrue(tv.shouldChangeText(in: r, replacementString: s))
                storage.replaceCharacters(in: r, with: s)
                tv.didChangeText()
            }
        }
        func isComment() -> Bool { attributes(.foregroundColor, in: tv.visibleRows().first!.range)[0] == Theme.color(for: .comment) }
        edit(NSRange(location: 0, length: 0), "/*")
        check("opened")
        XCTAssertTrue(isComment())
        edit(NSRange(location: 2, length: 0), "*/")
        check("closed")
        XCTAssertFalse(isComment())
        edit(NSRange(location: 2, length: 2), "")
        check("opened again")
        XCTAssertTrue(isComment())
        edit(NSRange(location: 0, length: 2), "")
        check("removed")
        XCTAssertFalse(isComment())
    }

    func testPasteAndCut() {
        make(Self.code)
        let board = NSPasteboard(name: NSPasteboard.Name("znotes-colors-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        tv.pasteboard = board
        board.clearContents()
        board.setString("return `a\nb` /* let\n", forType: .string)
        tv.setSelectedRange(NSRange(location: 4, length: 0))
        for i in 0..<3 {
            grouped { tv.paste(nil) }
            check("paste \(i)")
        }
        tv.setSelectedRange(NSRange(location: 4, length: 30))
        grouped { tv.cut(nil) }
        check("cut")
    }

    func testLanguageSettingsThemeAndReload() {
        make(Self.code)
        editor.goTo(line: 1_500)
        check("start")
        for id in ["sql", "python", "javascript"] {
            doc.languageOverride = .language(id)
            check(id)
            scroll(by: 900)
            check("\(id), scrolled")
        }
        doc.languageOverride = .plainText
        check("plain text")
        scroll(by: -900)
        check("plain text, scrolled back")
        doc.languageOverride = nil
        check("the language of the file")

        var s = editor.settings
        let changes: [(String, (inout AppSettings) -> Void)] = [
            ("off", { $0.syntaxHighlighting = false }), ("on", { $0.syntaxHighlighting = true }), ("font", { $0.fontSize = 17 }),
            ("invisibles", { $0.showInvisibles = true }), ("no wrap", { $0.wrapLines = false }), ("wrap", { $0.wrapLines = true }),
            ("text color", { $0.colors.light.editorText = HexColor(rgb: 0x102030) }),
        ]
        for (name, change) in changes {
            change(&s)
            editor.apply(settings: s)
            check(name)
        }
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let paragraphs = paragraphsOnScreen()
            XCTAssertGreaterThan(paragraphs.count, 5)
            paragraphs.forEach { $0.forgetDrawing() }
            window.appearance = NSAppearance(named: appearance)
            check(appearance.rawValue)
            // The colors themselves follow the theme, but the text already drawn has to be drawn again.
            // TextKit may have made new paragraphs instead. macOS draws them itself, some turns of the run loop later.
            func notDrawn() -> Int { paragraphsOnScreen().filter { $0.shownMatches == nil }.count }
            let deadline = Date().addingTimeInterval(2)
            while notDrawn() > 0, Date() < deadline { settle() }
            XCTAssertGreaterThan(paragraphsOnScreen().count, 5)
            XCTAssertEqual(notDrawn(), 0, "\(appearance.rawValue)")
        }
        doc.text = "/* " + Self.code
        check("reload")
        doc.text = Self.code
        check("reload again")
        doc.text = "let a = 1;"
        check("a short text")
        doc.text = ""
        settle()
        doc.text = Self.code
        check("a long text")
    }

    func testRandomEditsWithAllLineEndings() {
        make("")
        let pieces = ["let ", "a", "/*", "*/", "\"", "'", "`", "\n", "\r", "\r\n", "//", "(", ")", "{ return 12 }", " ", "é", "🙂", "x = 1;\r\nif (a) {}\r"]
        var seed: UInt64 = 42
        func random(_ n: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % max(1, n)
        }
        editor.apply(settings: { var s = editor.settings; s.highlightBrackets = false; return s }())
        doc.text = (0..<400).map { "let a\($0) = f(\"s\");" + ["\n", "\r", "\r\n"][$0 % 3] }.joined()
        for i in 0..<250 {
            let r = editor.visibleCharacterRange(margin: 0)!
            switch random(10) {
            case 0: doc.undoManager.canUndo ? doc.undoManager.undo() : ()
            case 1: doc.undoManager.canRedo ? doc.undoManager.redo() : ()
            case 2: scroll(by: CGFloat(random(400) - 200))
            default:
                let at = r.location + random(r.length)
                let length = random(3) == 0 ? min(random(40), tv.text.length - at) : 0
                replace(tv.text.rangeOfComposedCharacterSequences(for: NSRange(location: at, length: length)), pieces[random(pieces.count)])
            }
            // Several changes before the colors are updated, too.
            if i % 3 != 0 { check("step \(i)") }
        }
    }

    // MARK: The colors are drawn

    /// What is in TextKit is not yet on the screen: a paragraph drawn before it got its colors has to be drawn again.
    private func checkDrawnAgain(_ what: String, lines: [Int]? = nil, file: StaticString = #filePath, line: UInt = #line, _ action: () -> Void) {
        window.displayIfNeeded()
        CATransaction.flush() // the frame is drawn now, and not after the next turn of the run loop
        let before = paragraphsOnScreen().filter { $0.drawings > 0 }.map { ($0, $0.drawings) }
        XCTAssertGreaterThan(before.count, 2, "\(what): paragraphs are drawn", file: file, line: line)
        action()
        let deadline = Date().addingTimeInterval(5)
        func left() -> [Int] {
            before.compactMap { f, n in
                // Another paragraph took its place: that one is drawn anew.
                guard f.drawings == n, let at = f.characterRange?.location, paragraphsOnScreen().contains(where: { $0 === f }) else { return nil }
                let l = editor.lineIndex.line(at: at)
                return editor.lineIndex.contentRange(ofLine: l).length > 0 && lines?.contains(l) ?? true ? l : nil
            }
        }
        repeat { settle() } while !left().isEmpty && Date() < deadline
        XCTAssertEqual(left(), [], "\(what): lines drawn with the old colors", file: file, line: line)
    }

    /// IVZH-304: the window is drawn before the colors are found, and nothing is scrolled, clicked or typed after that.
    func testColorsOfAnOpenedFileAreDrawnWithoutScrolling() {
        let small = "<html>\n<style>\nb { margin: 0 }\n</style>\n<script>\nlet a = 1;\n</script>\n<b id=\"x\">b</b>\n</html>\n"
        for (name, text) in [("small.html", small), ("big.html", Self.html), ("a.js", Self.code)] {
            _ = NSApplication.shared
            window?.close()
            doc = Document(text: text, fileURL: URL(fileURLWithPath: "/tmp/\(name)"), untitledNumber: nil)
            editor = doc.makeEditorIfNeeded(settings: AppSettings())
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = editor.scrollView
            editor.willShow()
            window.layoutIfNeeded()
            checkDrawnAgain(name) {}
            check(name)
        }
    }

    func testColorsChangedFromOutsideOfALineAreDrawn() {
        make(Self.code)
        checkDrawnAgain("a comment opened above") { replace(NSRange(location: 0, length: 0), "/*") }
        checkDrawnAgain("closed") { doc.undoManager.undo() }
        checkDrawnAgain("no language") { doc.languageOverride = .plainText }
        checkDrawnAgain("the language of the file") { doc.languageOverride = nil }
    }

    func testBracketPairIsDrawn() {
        make("f(a,\nb,\nc,\nd);\ne;\n")
        checkDrawnAgain("a pair", lines: [0, 3]) { tv.setSelectedRange(NSRange(location: 2, length: 0)) }
        checkDrawnAgain("no pair", lines: [0, 3]) { tv.setSelectedRange(NSRange(location: tv.text.length, length: 0)) }
    }

    /// Only the lines whose colors change are drawn again.
    /// Temporary: what is drawn before the first measurement, without any action, and after the caret moves.
    func testZDrawingAfterOpen() {
        var tally: [String: Int] = [:], first: [String] = []
        for i in 0..<600 {
            window?.close()
            let start = Date()
            make("f(a,\nb,\nc,\nd);\ne;\n")
            let paragraphs = paragraphsOnScreen(), before = paragraphs.map(\.drawings)
            InvisiblesLayoutFragment.trace = []
            settle()
            let idle = paragraphs.map(\.drawings)
            tv.setSelectedRange(NSRange(location: 2, length: 0))
            settle()
            let key = "before \(before) idle \(idle) after \(paragraphs.map(\.drawings))"
            tally[key, default: 0] += 1
            if first.isEmpty, before != [1, 1, 1, 1, 1] || idle != before {
                first = ["iteration \(i), \(Date().timeIntervalSince(start)) s: \(key)"] + InvisiblesLayoutFragment.trace!
            }
            InvisiblesLayoutFragment.trace = nil
        }
        XCTFail("DIAG\n" + (tally.map { "\($0.value) x \($0.key)" } + first).joined(separator: "\n"))
    }

    func testNothingElseIsDrawnAgain() {
        make("f(a,\nb,\nc,\nd);\ne;\n")
        let before = paragraphsOnScreen().map { ($0, $0.drawings) }
        tv.setSelectedRange(NSRange(location: 2, length: 0))
        settle()
        XCTAssertEqual(before.filter { [1, 2].contains(editor.lineIndex.line(at: $0.0.characterRange!.location)) }.map { $0.0.drawings - $0.1 }, [0, 0])
    }

    // MARK: Brackets and matches

    func testBracketPairMovesWithTheCaretAndEdits() {
        make("f(a, [1, 2]);\ng(b);\n")
        tv.setSelectedRange(NSRange(location: 2, length: 0))
        check("after the first bracket", brackets: [1, 11])
        replace(tv.selectedRange(), "xy")
        tv.setSelectedRange(NSRange(location: 2, length: 0))
        check("typed after the bracket", brackets: [1, 13])
        replace(NSRange(location: 1, length: 0), "q")
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        check("typed before the bracket", brackets: [2, 14])
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        check("no bracket at the caret")
        tv.setSelectedRange(NSRange(location: 19, length: 0))
        check("another pair", brackets: [18, 20])
        grouped { tv.deleteBackward(nil) }
        check("deleted")
    }

    /// Paragraphs drawn before the search was opened and scrolled away since were laid out again on every key.
    func testTypingWithTheFindBarLaysOutOnlyTheLine() throws {
        make(Self.html, name: "a.html")
        editor.goTo(line: 4_500)
        settle()
        for _ in 0..<30 { scroll(by: 48); settle() }
        editor.goTo(line: 4_500)
        settle()
        let place = tv.text.range(of: "word", options: [], range: editor.lineIndex.contentRange(ofLine: 4_499))
        tv.setSelectedRange(NSRange(location: NSMaxRange(place), length: 0))
        editor.searchHighlight = try TextSearch(pattern: "class", options: SearchOptions())
        settle()
        settle()
        let counts = (0..<10).map { _ -> Int in
            let before = InvisiblesLayoutFragment.layouts
            grouped { tv.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            editor.searchHighlight = editor.searchHighlight // as the find bar does after an edit
            settle()
            return InvisiblesLayoutFragment.layouts - before
        }
        XCTAssertLessThanOrEqual(counts.max()!, 5, "\(counts)")
    }

    // MARK: Spelling

    /// AppKit read all of the visible text and its colors after every key, with every check off.
    func testTheSystemGetsTheTextToCheckOnlyWhenACheckIsOn() throws {
        make("let wrongg = 1; // hte wordd\n" + Self.code)
        XCTAssertEqual(tv.visibleTextsToCheck, 0)
        for i in 0..<5 { replace(NSRange(location: 20 + i, length: 0), "a"); settle(); scroll(by: 48); settle() }
        XCTAssertEqual(tv.visibleTextsToCheck, 0, "typing and scrolling")
        scroll(by: -1_000)
        settle()

        // The commands of the context menu work without the checks while typing.
        var actual = NSRange()
        let text = try XCTUnwrap(tv.annotatedSubstring(forProposedRange: NSRange(location: 4, length: 6), actualRange: &actual))
        XCTAssertEqual(text.string, tv.text.substring(with: actual))
        XCTAssertTrue(actual.contains(NSRange(location: 4, length: 6)))

        // Switched on in the context menu, the check gets the text again.
        let before = tv.visibleTextsToCheck
        tv.isContinuousSpellCheckingEnabled = true
        replace(NSRange(location: 0, length: 0), " ")
        settle()
        XCTAssertGreaterThan(tv.visibleTextsToCheck, before)
    }

    /// The check starts with the text from the last layout, so it has to get one while it is off, too.
    func testSpellingSwitchedOnMarksTheTextOnTheScreenWithoutAnEdit() throws {
        let line = "helllo wordd, this sentense has mistakkes\n"
        try XCTSkipIf(NSSpellChecker.shared.checkSpelling(of: line, startingAt: 0).length == 0, "no dictionary finds these mistakes")
        make(String(repeating: line, count: 400), name: "a.txt")
        func marks() -> Int {
            guard let r = editor.visibleCharacterRange(margin: 0), let tlm = tv.textLayoutManager,
                  let start = tlm.location(tlm.documentRange.location, offsetBy: r.location) else { return 0 }
            var n = 0
            tlm.enumerateRenderingAttributes(from: start, reverse: false) { _, attributes, range in
                guard tlm.offset(from: start, to: range.location) < r.length else { return false }
                if attributes[.spellingState] != nil { n += 1 }
                return true
            }
            return n
        }
        func waitForMarks() -> Int {
            let deadline = Date().addingTimeInterval(10)
            while marks() < 10, Date() < deadline {
                settle()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            return marks()
        }
        XCTAssertEqual(marks(), 0)
        tv.isContinuousSpellCheckingEnabled = true
        XCTAssertGreaterThanOrEqual(waitForMarks(), 10, "the text already on the screen")
        scroll(by: 2_000)
        settle()
        XCTAssertGreaterThanOrEqual(waitForMarks(), 10, "after a scroll")
    }

    // MARK: Changes

    func testChangesBetweenLists() {
        func runs(_ s: String) -> [ColorRun] {
            s.enumerated().compactMap { i, c in
                ["r": NSColor.red, "g": .green][String(c)].map { ColorRun(range: NSRange(location: i, length: 1), color: $0) }
            }
        }
        func changes(_ a: String, _ b: String) -> String {
            var out = [Character](repeating: ".", count: max(a.count, b.count))
            var last = -1
            for c in ColorRun.changes(from: runs(a), to: runs(b)) {
                XCTAssertGreaterThanOrEqual(c.range.location, last)
                last = NSMaxRange(c.range)
                for i in c.range.location..<last { out[i] = c.color == nil ? "0" : c.color == .red ? "r" : "g" }
            }
            return String(out)
        }
        XCTAssertEqual(changes("rr--gg", "rr--gg"), "......")
        XCTAssertEqual(changes("", "-rr-g"), ".rr.g")
        XCTAssertEqual(changes("-rr-g", ""), ".00.0")
        XCTAssertEqual(changes("rrrr--", "rggr-r"), ".gg..r")
        XCTAssertEqual(changes("--rrrr", "rr--gg"), "rr00gg")
        let one = ColorRun.changes(from: [], to: runs("rrrg"))
        XCTAssertEqual(one.map(\.range), [NSRange(location: 0, length: 3), NSRange(location: 3, length: 1)], "neighbors of one color are one change")
    }
}
