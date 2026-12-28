import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Only what is on the screen is laid out, it stays in place when the settings change, and the line numbers match it.
/// The text on the screen is taken from the views it is drawn into (`TestHooks.linesOnScreen`).
final class ViewportTests: XCTestCase {
    var support: URL!
    var app: AppController!
    var wc: MainWindowController!

    /// Lines of different lengths, about 1.2 MB: wrapped, they take from one to several rows.
    static let html = (0..<9_000).map { i in
        String(repeating: "  ", count: i % 7) + "<div class=\"c\(i)\">" + String(repeating: "word \(i % 13) ", count: i * 7 % 29) + "</div>\n"
    }.joined()
    static let big = (0..<110_000).map { i in "line \(i) " + String(repeating: "abc def ", count: i * 7 % 13) + "\n" }.joined()

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-viewport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        EditorToolbarTests.keepAlive.append(wc!)
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    @discardableResult
    private func add(_ text: String, to window: MainWindowController? = nil) -> EditorController {
        let d = app.makeUntitledDocument(text: text)
        EditorToolbarTests.keepAlive.append(d)
        (window ?? wc).addDocument(d)
        (window ?? wc).showWindow(nil)
        settle()
        return d.editor!
    }

    /// Lets the window draw and TextKit correct its estimates.
    private func settle(_ seconds: Double = 0.03) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        for w in app.windowControllers { w.window?.displayIfNeeded() }
    }

    /// On macOS 15 AppKit corrects the height of the text, and with it the scroll position, after the layout. The row that
    /// gets on the screen by that is drawn, together with its number, in one of the next turns of the run loop.
    private func waitUntilDrawn(_ e: EditorController, _ what: String, file: StaticString, line: UInt) {
        let deadline = Date().addingTimeInterval(5)
        while !TestHooks.isScreenDrawn(e), Date() < deadline { settle(0.01) }
        XCTAssertTrue(TestHooks.isScreenDrawn(e), "\(what): a part of the screen has no text", file: file, line: line)
    }

    private func scroll(_ e: EditorController, to y: CGFloat) {
        let clip = e.scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        e.scrollView.reflectScrolledClipView(clip)
    }

    private func jump(_ e: EditorController, to part: Double) {
        scroll(e, to: (e.textView.frame.height - e.scrollView.contentView.bounds.height) * part)
    }

    private func topLine(_ e: EditorController) -> Int { TestHooks.linesOnScreen(e).first?.line ?? -1 }

    /// Every line that starts on the screen has its number next to it, and there are no other numbers.
    private func checkNumbers(_ e: EditorController, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        // `visibleLines()` lays out what is missing: its numbers would be newer than the text read before it.
        waitUntilDrawn(e, what, file: file, line: line)
        let visible = e.textView.visibleRect
        // Views are placed at whole pixels: a row with less than 2 points on the screen may count as visible or not.
        func inside(_ y: Double) -> Bool { y > visible.minY - 12 && y < visible.maxY - 2 }
        let text = Dictionary(uniqueKeysWithValues: TestHooks.linesOnScreen(e).map { ($0.line, $0.y) })
        let numbers = Dictionary(uniqueKeysWithValues: e.ruler.visibleLines().map {
            ($0.line, Double($0.row.minY))
        })
        XCTAssertGreaterThan(text.count, 2, what, file: file, line: line)
        for (l, y) in text where inside(y) {
            guard let n = numbers[l] else { return XCTFail("\(what): line \(l + 1) has no number", file: file, line: line) }
            if abs(n - y) > 1 { return XCTFail("\(what): number \(l + 1) is \(n - y) points away from its line", file: file, line: line) }
        }
        // A click goes to the line under the pointer.
        for (l, y) in text where inside(y) && y > visible.minY {
            let clicked = e.lineIndex.line(at: e.textView.characterIndexForInsertion(at: NSPoint(x: 8, y: y + 6)))
            XCTAssertEqual(clicked, l, "\(what): a click at line \(l + 1)", file: file, line: line)
        }
        for (l, y) in numbers where inside(y) && text[l] == nil {
            return XCTFail("\(what): number \(l + 1) stands next to another line", file: file, line: line)
        }
    }

    private func median(_ v: [Int]) -> Int { v.sorted()[v.count / 2] }

    /// Paragraphs laid out by each of `count` switches of line wrapping.
    private func layoutsPerWrap(_ count: Int = 8) -> [Int] {
        (0..<count).map { _ in
            let before = InvisiblesLayoutFragment.layouts
            app.toggleWrapLines(nil)
            settle()
            return InvisiblesLayoutFragment.layouts - before
        }
    }

    // MARK: Only the visible text is laid out

    func testWrapInASmallFileDoesNotLayOutTheBigTab() {
        add(Self.html)
        add("one\n")
        add("abc")
        let counts = layoutsPerWrap()
        XCTAssertLessThanOrEqual(counts.max()!, 100, "\(counts)")
    }

    func testWrapInABigFileLaysOutOnlyTheVisiblePart() {
        for text in [Self.html, Self.big] {
            let e = add(text)
            for part in [0, 0.5] {
                jump(e, to: part)
                settle()
                let counts = layoutsPerWrap()
                XCTAssertLessThanOrEqual(counts.max()!, 2_000, "at \(part): \(counts)")
            }
        }
    }

    func testTypingAndScrollingUnwrappedLayOutOnlyTheVisiblePart() {
        app.toggleWrapLines(nil)
        let e = add(Self.html)
        jump(e, to: 0.5)
        settle()
        e.textView.setSelectedRange(NSRange(location: e.lineIndex.start(ofLine: topLine(e) + 3), length: 0))
        settle()
        func layouts(_ action: () -> Void) -> [Int] {
            (0..<20).map { _ in
                let before = InvisiblesLayoutFragment.layouts
                action()
                settle(0.01)
                return InvisiblesLayoutFragment.layouts - before
            }
        }
        let keys = layouts { e.textView.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        XCTAssertLessThanOrEqual(keys.max()!, 20, "\(keys)")
        // A deletion makes AppKit ask for `textContainerOrigin`, which lays out the whole text in a stock text view.
        let deletions = layouts { e.textView.deleteBackward(nil) }
        XCTAssertLessThanOrEqual(deletions.max()!, 20, "\(deletions)")
        let steps = layouts { scroll(e, to: e.scrollView.contentView.bounds.minY + 48) }
        XCTAssertLessThanOrEqual(steps.max()!, 500, "\(steps)")
    }

    func testFontAndInvisiblesLayOutOnlyTheVisiblePart() {
        for wrap in [true, false] {
            if !wrap { app.toggleWrapLines(nil) }
            let e = add(Self.big)
            jump(e, to: 0.5)
            settle()
            let actions: [() -> Void] = [{ self.app.toggleInvisibles(nil) }, { self.app.changeFontSize(by: 1) },
                                         { self.app.changeFontSize(by: -1) }, { self.app.toggleInvisibles(nil) }]
            let counts = actions.map { action -> Int in
                let before = InvisiblesLayoutFragment.layouts
                action()
                settle()
                return InvisiblesLayoutFragment.layouts - before
            }
            XCTAssertLessThanOrEqual(counts.max()!, 2_000, "wrap \(wrap): \(counts)")
        }
    }

    // MARK: Hidden tabs

    func testHiddenTabAppliesTheLastSettingsWhenShown() {
        let hidden = add(Self.html)
        add("abc")
        let size = hidden.textView.font!.pointSize
        app.changeFontSize(by: 1)
        app.changeFontSize(by: 1)
        app.toggleWrapLines(nil)
        XCTAssertEqual(hidden.textView.font!.pointSize, size, "nobody sees it")
        XCTAssertFalse(hidden.textView.isHorizontallyResizable)
        // A change of the tab itself in between does not bring the old settings back.
        hidden.refreshIndent()
        wc.activate(0)
        XCTAssertEqual(hidden.textView.font!.pointSize, size + 2)
        XCTAssertTrue(hidden.textView.isHorizontallyResizable)
        settle()
        checkNumbers(hidden, "after the return")
    }

    func testHiddenTabKeepsPendingSettingsWhenItsOwnChange() {
        let changes: [(String, (Document) -> Void)] = [
            ("indent", { $0.indentOverride = .tabs }), ("language", { $0.languageOverride = .language("sql") }),
            ("font kind", { $0.monospaced = false }), ("line ending", { $0.chooseLineEnding(.crlf) }),
        ]
        for (name, change) in changes {
            let hidden = add("select 1\nsecond\nthird"), doc = wc.activeDocument!, index = wc.activeIndex
            add("abc")
            app.changeFontSize(by: 1)
            app.toggleWrapLines(nil)
            change(doc)
            wc.activate(index)
            XCTAssertEqual(hidden.textView.font!.pointSize, CGFloat(app.effectiveSettings.fontSize), name)
            XCTAssertEqual(hidden.textView.isHorizontallyResizable, !app.effectiveSettings.wrapLines, name)
            switch name {
            case "indent": XCTAssertEqual(hidden.textView.options.indent, .tabs)
            case "language": XCTAssertEqual(hidden.textView.options.language?.id, "sql")
            case "font kind": XCTAssertEqual(hidden.textView.font!.fontName, EditorController.font(app.effectiveSettings, monospaced: false).fontName)
            default: break
            }
        }
    }

    func testTabVisibleInAnotherWindowChangesAtOnce() {
        let other = app.makeWindow(frame: NSRect(x: 200, y: 100, width: 500, height: 400))
        EditorToolbarTests.keepAlive.append(other)
        let e = add("first\nsecond\nthird\nfourth", to: other)
        add("abc")
        app.toggleWrapLines(nil)
        app.changeFontSize(by: 2)
        XCTAssertTrue(e.textView.isHorizontallyResizable)
        XCTAssertEqual(e.textView.font!.pointSize, CGFloat(app.effectiveSettings.fontSize))
    }

    // MARK: The text stays in place

    func testTopLineStaysWhenTheSettingsChange() {
        let e = add(Self.html)
        e.goTo(line: 5_000)
        settle()
        let changes: [(String, () -> Void)] = [
            ("no wrap", { self.app.toggleWrapLines(nil) }), ("larger font", { self.app.changeFontSize(by: 3) }),
            ("wrap", { self.app.toggleWrapLines(nil) }), ("smaller font", { self.app.changeFontSize(by: -5) }),
            ("invisibles", { self.app.toggleInvisibles(nil) }),
            ("no wrap with invisibles", { self.app.toggleWrapLines(nil) }), ("invisibles off, no wrap", { self.app.toggleInvisibles(nil) }),
            ("invisibles, no wrap", { self.app.toggleInvisibles(nil) }), ("wrap with invisibles", { self.app.toggleWrapLines(nil) }),
            ("tab width", { let i = NSMenuItem(); i.tag = 8; self.app.setTabWidth(i) }),
        ]
        // The first row on the screen may belong to a line that starts above it: compare the text of that row.
        let top = e.textView.visibleRows().first!.range.location, line = e.lineIndex.line(at: top)
        XCTAssertGreaterThan(line, 4_900)
        for (name, change) in changes {
            change()
            for wait in [0.03, 0.2] {
                settle(wait)
                let row = e.textView.visibleRows().first!
                XCTAssertEqual(e.lineIndex.line(at: row.range.location), line, "\(name), \(wait) s later")
                checkNumbers(e, name)
            }
        }
    }

    func testTopLineStaysInATabThatWasHiddenDuringTheChange() {
        let e = add(Self.html)
        e.goTo(line: 5_000)
        settle()
        let line = topLine(e)
        add("abc")
        app.toggleWrapLines(nil)
        app.changeFontSize(by: 2)
        settle()
        wc.activate(0)
        settle(0.2)
        XCTAssertEqual(Double(topLine(e)), Double(line), accuracy: 1) // the first row may be a wrapped one
        checkNumbers(e, "after the return")
    }

    /// New colors and a reload give the whole text new attributes, and the heights of the rows are estimates again.
    func testTopLineStaysWhenTheColorsChangeOrTheFileIsReadAgain() throws {
        for wrap in [false, true] {
            if app.settings.wrapLines != wrap { app.toggleWrapLines(nil) }
            for text in [Self.html, Self.big] {
                let e = add(text), doc = wc.activeDocument!
                e.goTo(line: e.lineIndex.lineCount / 2)
                settle()
                scroll(e, to: e.scrollView.contentView.bounds.minY + 7)
                settle()
                let start = e.textView.visibleRows().first!, line = e.lineIndex.line(at: start.range.location)
                XCTAssertGreaterThan(line, e.lineIndex.lineCount / 3)
                let above = e.scrollView.contentView.bounds.minY - start.minY
                func check(_ name: String) {
                    for wait in [0.03, 0.2] {
                        settle(wait)
                        let row = e.textView.visibleRows().first!, what = "\(name), wrap \(wrap), \(text.utf16.count), \(wait) s later"
                        XCTAssertEqual(row.range, start.range, what)
                        XCTAssertEqual(e.scrollView.contentView.bounds.minY - row.minY, above, accuracy: 1, what)
                        checkNumbers(e, what)
                    }
                }
                for color in ["#102030", "#203040"] {
                    for theme in ["light", "dark"] { try SettingsStore().change([(["colors", theme, "editorText"], .string(color))]) }
                    app.reloadSettings()
                    check("color \(color)")
                }
                for i in 1...2 {
                    doc.text = text
                    check("reload \(i)")
                }
                doc.text = text + "one more line\n"
                check("a longer file")
            }
        }
    }

    /// The caret is on the screen, far above it or far below it; the replacement makes the text above longer, adds lines to
    /// it or removes them.
    @MainActor
    private func checkReplaceAll(wrap: Bool) throws {
        let text = (0..<9_000).map { "item \($0) of many " + String(repeating: "abc def ", count: $0 * 7 % 13) + "\n(note)\n" }.joined()
        if app.settings.wrapLines != wrap { app.toggleWrapLines(nil) }
        for (name, pattern, replacement) in [("longer", "many", "very very many"), ("shorter", " of many", ""),
                                             ("more lines", "\\n\\(note", "\\nnew\\n\\(note"), ("fewer lines", "\\(note\\)\\n", "")] {
            for caretItem in [100, 5_003, 8_900] {
                let what = "\(name), caret \(caretItem), wrap \(wrap)"
                let e = add(text), tv = e.textView
                func place(_ item: Int) -> Int { tv.text.range(of: "item \(item) ").location }
                func itemAtTop() throws -> String {
                    let row = try XCTUnwrap(tv.visibleRows().first)
                    return tv.text.substring(with: NSRange(location: row.range.location, length: 10))
                }
                tv.setSelectedRange(NSRange(location: place(caretItem) + 3, length: 0))
                // Again when TextKit has corrected its heights.
                for _ in 0..<3 {
                    e.scrollRow(at: place(5_000), by: 7)
                    settle(0.05)
                }
                XCTAssertEqual(try itemAtTop(), "item 5000 ", what)
                let dy = try XCTUnwrap(e.topRow()).dy
                let bar = wc.findBar
                bar.editor = e
                bar.regexBox.state = .on
                bar.findField.stringValue = pattern
                bar.replaceField.stringValue = replacement
                // Not awaited: in an async test the run loop leaves out what the editor puts off to the main queue.
                bar.startReplaceAll()
                let deadline = Date().addingTimeInterval(20)
                while tv.text.isEqual(to: text), Date() < deadline { settle(0.01) }
                XCTAssertFalse(tv.text.isEqual(to: text), what)
                XCTAssertEqual(tv.selectedRange(), NSRange(location: place(caretItem) + 3, length: 0), what)
                for wait in [0.03, 0.3] {
                    settle(wait)
                    XCTAssertEqual(try itemAtTop(), "item 5000 ", "\(what), \(wait) s later")
                    XCTAssertEqual(try XCTUnwrap(e.topRow()).dy, dy, accuracy: 1, "\(what), \(wait) s later")
                }
                checkNumbers(e, what)
                wc.activeDocument?.undoManager.undo()
                XCTAssertTrue(tv.text.isEqual(to: text), "one undo step, \(what)")
            }
        }
    }

    @MainActor
    func testReplaceAllMovesNeitherTheTopLineNorTheCaretWithWrapping() throws { try checkReplaceAll(wrap: true) }
    @MainActor
    func testReplaceAllMovesNeitherTheTopLineNorTheCaretWithoutWrapping() throws { try checkReplaceAll(wrap: false) }

    func testTopLineStaysInAHiddenTabThatIsReadAgain() {
        for wrap in [false, true] {
            if app.settings.wrapLines != wrap { app.toggleWrapLines(nil) }
            let e = add(Self.html), doc = wc.activeDocument!, index = wc.activeIndex
            e.goTo(line: 5_000)
            settle()
            let line = topLine(e)
            add("abc")
            doc.text = Self.html
            app.changeFontSize(by: 1)
            wc.activate(index)
            settle(0.2)
            XCTAssertEqual(Double(topLine(e)), Double(line), accuracy: 1, "wrap \(wrap)") // the first row may be a wrapped one
            checkNumbers(e, "after the return, wrap \(wrap)")
        }
    }

    func testAFileThatBecameShorterShowsItsEnd() {
        for wrap in [false, true] {
            if app.settings.wrapLines != wrap { app.toggleWrapLines(nil) }
            let e = add(Self.html), doc = wc.activeDocument!
            e.goTo(line: 5_000)
            settle()
            for lines in [300, 3, 0] {
                doc.text = (0..<lines).map { "line \($0)\n" }.joined()
                settle(0.1)
                XCTAssertLessThanOrEqual(e.scrollView.contentView.bounds.maxY, max(e.textView.frame.maxY, e.scrollView.contentView.bounds.height) + 1)
                if lines == 0 { continue } // an empty tab has no number
                XCTAssertFalse(e.ruler.visibleLines().isEmpty, "\(lines) lines, wrap \(wrap)")
                checkNumbers(e, "\(lines) lines, wrap \(wrap)")
            }
        }
    }

    /// The narrower ruler of the new text makes AppKit ask for `textContainerOrigin` in the middle of the edit,
    /// and the stock property lays out the range that is already deleted.
    func testAMuchShorterFileIsReadAgainWithoutAnException() throws {
        app.toggleWrapLines(nil)
        XCTAssertTrue(app.effectiveSettings.showLineNumbers)
        let url = support.appendingPathComponent("shrinks.txt")
        for hidden in [false, true] {
            let what = hidden ? "a hidden tab" : "a visible tab"
            try Data(String(repeating: "short\n", count: 12_000).utf8).write(to: url)
            app.open([url], in: wc)
            let doc = try XCTUnwrap(wc.activeDocument), index = wc.activeIndex, e = try XCTUnwrap(doc.editor)
            XCTAssertEqual(doc.fileURL?.lastPathComponent, "shrinks.txt")
            settle()
            // The end of the file is on the screen: all of it is past the end of the new text.
            e.goTo(line: 12_000)
            settle()
            if hidden { add("other") }

            try Data("abc".utf8).write(to: url)
            app.reload(doc, in: wc, encoding: doc.encoding, confirm: false)
            settle()
            if hidden {
                wc.activate(index)
                settle()
            }

            XCTAssertEqual(e.textView.string, "abc", what)
            XCTAssertEqual(TestHooks.linesOnScreen(e).map(\.line), [0], what)
            XCTAssertLessThanOrEqual(NSMaxRange(e.textView.selectedRange()), 3, what)
            XCTAssertEqual(e.ruler.visibleLines().map(\.line), [0], what)
            wc.requestCloseTab(at: index)
            settle()
        }
    }

    // MARK: Line numbers (IVZH-84)

    private func checkNumbersEverywhere(wrap: Bool) {
        if !wrap { app.toggleWrapLines(nil) }
        let e = add(Self.big)
        var seed: UInt64 = 7
        for i in 0..<36 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            jump(e, to: Double(seed >> 40) / Double(1 << 24))
            settle(0.02)
            checkNumbers(e, "jump \(i)")
            guard i % 6 == 0 else { continue }
            for step in [48, 48, -30, 300, -500] as [CGFloat] {
                scroll(e, to: e.scrollView.contentView.bounds.minY + step)
                settle(0.01)
                checkNumbers(e, "jump \(i), scrolled by \(step)")
            }
        }
        add("abc")
        wc.activate(0)
        settle()
        checkNumbers(e, "another tab and back")
        e.textView.insertText("new\nline\n", replacementRange: NSRange(location: e.textView.visibleRows().first!.range.location, length: 0))
        settle()
        checkNumbers(e, "after an edit")
    }

    func testNumbersMatchTheTextWithWrapping() { checkNumbersEverywhere(wrap: true) }
    func testNumbersMatchTheTextWithoutWrapping() { checkNumbersEverywhere(wrap: false) }

    func testWrappedRowsAndPiecesOfALongLineHaveNoNumber() {
        let e = add("first\n" + String(repeating: "word ", count: 20_000) + "\nlast\nend\nend")
        XCTAssertEqual(e.ruler.visibleLines().map(\.line), [0, 1])
        jump(e, to: 0.5)
        settle()
        XCTAssertEqual(e.ruler.visibleLines().map(\.line), [])
        e.goTo(line: 3)
        settle()
        checkNumbers(e, "after the long line")
    }

    func testNoNumberAfterTheLastLineBreak() {
        let e = add("first\nsecond\n")
        XCTAssertEqual(e.ruler.visibleLines().map(\.line), [0, 1])
    }

    // MARK: Places the system asks for

    /// Plugins ask for the visible range while they hear of an edit. TextKit raises an exception when it has to lay text
    /// out at that moment.
    func testVisibleRangeIsReadDuringAnEditWithoutLayingOut() throws {
        let e = add(Self.html)
        jump(e, to: 0.5)
        settle()
        let old = e.onTextEdited
        var asked = 0
        e.onTextEdited = { range, text in
            old?(range, text)
            asked += 1
            XCTAssertNotNil(e.document.pluginVisibleRange())
        }
        let storage = try XCTUnwrap(e.textView.textStorage), top = try XCTUnwrap(e.document.pluginVisibleRange())
        storage.replaceCharacters(in: NSRange(location: top.location, length: 0), with: "one\ntwo\n")
        storage.replaceCharacters(in: NSRange(location: top.location, length: 100_000), with: "")
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "short")
        XCTAssertEqual(asked, 3)
        settle()
        XCTAssertEqual(e.document.pluginVisibleRange(), NSRange(location: 0, length: 5))
    }

    /// Input methods, VoiceOver and drops use screen coordinates: they must be those of the drawn text.
    func testInputMethodsAccessibilityAndDropsUseTheDrawnPlaces() throws {
        for wrap in [true, false] {
            if !wrap { app.toggleWrapLines(nil) }
            let e = add(Self.big), tv = e.textView
            jump(e, to: 0.6)
            settle()
            let lines = TestHooks.linesOnScreen(e), (line, y, _) = lines[lines.count / 2]
            let start = e.lineIndex.start(ofLine: line)
            func onScreen(_ y: Double) -> CGFloat { tv.window!.convertPoint(toScreen: tv.convert(NSPoint(x: 0, y: y), to: nil)).y }

            tv.setSelectedRange(NSRange(location: start, length: 0))
            tv.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            settle()
            XCTAssertEqual(tv.markedRange(), NSRange(location: start, length: 2), "wrap \(wrap)")
            let candidate = tv.firstRect(forCharacterRange: tv.markedRange(), actualRange: nil)
            XCTAssertEqual(candidate.maxY, onScreen(y), accuracy: 3, "the candidate window, wrap \(wrap)")
            tv.insertText("仮名", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertFalse(tv.hasMarkedText())
            XCTAssertEqual(tv.text.substring(with: NSRange(location: start, length: 7)), "仮名line ")
            settle()

            let frame = tv.accessibilityFrame(for: NSRange(location: start, length: 2))
            XCTAssertEqual(frame.maxY, onScreen(y), accuracy: 3, "VoiceOver cursor, wrap \(wrap)")
            let visible = tv.accessibilityVisibleCharacterRange()
            XCTAssertTrue(NSLocationInRange(start, visible), "wrap \(wrap): \(visible)")

            let drop = tv.characterIndexForInsertion(at: NSPoint(x: 5, y: y + 8))
            XCTAssertEqual(e.lineIndex.line(at: drop), line, "wrap \(wrap)")
        }
    }

    // MARK: Width without wrapping

    func testLongestVisibleLineCanBeScrolledToItsEnd() throws {
        app.toggleWrapLines(nil)
        let e = add(String(repeating: "short\n", count: 3_000) + String(repeating: "x", count: 900) + "\n" + String(repeating: "short\n", count: 3_000))
        e.goTo(line: 3_001)
        settle()
        let tv = e.textView, clip = e.scrollView.contentView
        let end = try XCTUnwrap(tv.caretRect(at: e.lineIndex.contentRange(ofLine: 3_000).location + 900)).maxX
        XCTAssertGreaterThan(end, clip.bounds.width)
        XCTAssertGreaterThanOrEqual(tv.frame.maxX, end)
        clip.scroll(to: NSPoint(x: tv.frame.maxX - clip.bounds.width, y: clip.bounds.minY))
        settle()
        XCTAssertGreaterThanOrEqual(clip.bounds.maxX, end)
    }
}
