import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Drives the real editor (ZTextView on TextKit 2 + EditorController) the way key events and menu commands do.
final class EditorTests: XCTestCase {
    var doc: Document!
    var editor: EditorController!
    var tv: ZTextView { editor.textView }
    var pasteboard: NSPasteboard!
    var window: NSWindow!

    private func make(_ text: String, settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        doc = Document(text: text)
        doc.undoManager.groupsByEvent = false
        editor = doc.makeEditorIfNeeded(settings: settings)
        pasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        tv.pasteboard = pasteboard
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
    }

    override func tearDown() {
        pasteboard?.releaseGlobally()
        window?.close()
        super.tearDown()
    }

    private var text: String { tv.string }

    /// Keyboard typing goes through insertText(_:replacementRange:) with NSNotFound, like interpretKeyEvents.
    private func type(_ s: String) {
        doc.undoManager.beginUndoGrouping()
        for ch in s { tv.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        doc.undoManager.endUndoGrouping()
    }

    private func undo() { doc.undoManager.undo() }

    // MARK: TextKit 2

    func testStaysOnTextKit2() {
        make("hello\nworld")
        XCTAssertNotNil(tv.textLayoutManager, "the line-number ruler or other code must not downgrade the view to TextKit 1")
    }

    // MARK: Undo is a change of the text

    func testUndoAndRedoAreReportedOnce() {
        make("on disk")
        type(" edited")
        var changes = 0
        let token = NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: tv, queue: nil) { _ in changes += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        for (step, expected) in [(doc.undoManager.undo, "on disk"), (doc.undoManager.redo, "on disk edited")] as [(() -> Void, String)] {
            changes = 0
            doc.isDirty = false
            let version = doc.contentVersion
            step()
            XCTAssertEqual(text, expected)
            XCTAssertTrue(doc.isDirty)
            XCTAssertEqual(doc.contentVersion, version + 1)
            XCTAssertEqual(changes, 1)
        }
    }

    func testUndoWithoutATextChangeLeavesTheTabUnchanged() {
        make("on disk")
        doc.undoManager.beginUndoGrouping()
        doc.undoManager.registerUndo(withTarget: tv) { $0.setSelectedRange(NSRange(location: 0, length: 0)) }
        doc.undoManager.endUndoGrouping()
        let version = doc.contentVersion
        undo()
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(doc.contentVersion, version)
    }

    // MARK: Block selection

    func testTypingIntoBlockTypesOnEveryLine() {
        make("alpha\nbeta\ngamma\ndelta")
        tv.setBlock(BlockSelection(lines: 0...2, column: 1))
        type("XY")
        XCTAssertEqual(text, "aXYlpha\nbXYeta\ngXYamma\ndelta")
        XCTAssertEqual(tv.block, BlockSelection(lines: 0...2, column: 3), "carets stay on every row")
        type("!")
        XCTAssertEqual(text, "aXY!lpha\nbXY!eta\ngXY!amma\ndelta")
    }

    func testTypingOverBlockReplacesIt() {
        make("0123456789\n0123456789\n0123456789")
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 1, headColumn: 7))
        type("-")
        XCTAssertEqual(text, "01-789\n01-789\n0123456789")
    }

    func testBlockVirtualSpacesWhenTyping() {
        make("long line\nab\nlong line")
        tv.setBlock(BlockSelection(lines: 0...2, column: 6))
        type("#")
        XCTAssertEqual(text, "long l#ine\nab    #\nlong l#ine")
    }

    func testCopyBlock() {
        make("0123456789\n01\n0123456789")
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 3, headLine: 2, headColumn: 6))
        tv.copy(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), "345\n\n345")
        XCTAssertEqual(text, "0123456789\n01\n0123456789", "copy does not change the text")
    }

    func testCutBlock() {
        make("abcdef\nabcdef")
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 1, headColumn: 3))
        tv.cut(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), "bc\nbc")
        XCTAssertEqual(text, "adef\nadef")
    }

    func testPasteNLinesIntoNLineBlock() {
        make("a = ;\nbb = ;\nccc = ;")
        pasteboard.clearContents()
        pasteboard.setString("1\n2\n3", forType: .string)
        tv.setBlock(BlockSelection(lines: 0...2, column: 8))
        tv.paste(nil)
        XCTAssertEqual(text, "a = ;   1\nbb = ;  2\nccc = ; 3")
        undo()
        XCTAssertEqual(text, "a = ;\nbb = ;\nccc = ;", "the block paste is one undo step")
    }

    func testPasteNLinesReplacingBlockContents() {
        make("x[aa]x\nx[bb]x\nx[cc]x")
        pasteboard.clearContents()
        pasteboard.setString("10\n20\n30\n", forType: .string)
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 2, headColumn: 4))
        tv.paste(nil)
        XCTAssertEqual(text, "x[10]x\nx[20]x\nx[30]x")
    }

    func testCopiedBlockPastesBackAsBlock() {
        make("ab\ncd\n\nxy\nzw")
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 0, headLine: 1, headColumn: 2))
        tv.copy(nil)
        tv.setSelectedRange(NSRange(location: 8, length: 0)) // line 3 ("xy"), column 1
        XCTAssertNil(tv.block, "moving the caret ends the block")
        tv.paste(nil)
        XCTAssertEqual(text, "ab\ncd\n\nxaby\nzcdw")
    }

    func testDeleteBackwardInBlock() {
        make("abc\nabc\nabc")
        tv.setBlock(BlockSelection(lines: 0...2, column: 2))
        tv.deleteBackward(nil)
        XCTAssertEqual(text, "ac\nac\nac")
        undo()
        XCTAssertEqual(text, "abc\nabc\nabc")
    }

    func testOptionShiftArrowsBuildBlock() throws {
        make("abcd\nabcd\nabcd")
        tv.setSelectedRange(NSRange(location: 1, length: 0))
        for code: UInt16 in [125, 125, 124, 124] { // down, down, right, right
            tv.keyDown(with: try XCTUnwrap(Self.arrow(code, [.option, .shift])))
        }
        XCTAssertEqual(tv.block, BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 2, headColumn: 3))
        type("_")
        XCTAssertEqual(text, "a_d\na_d\na_d")
    }

    func testEscapeAndArrowsEndBlock() {
        make("ab\ncd")
        tv.setBlock(BlockSelection(lines: 0...1, column: 1))
        tv.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(tv.block)
    }

    static func arrow(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent? {
        let chars: [UInt16: Int] = [123: NSLeftArrowFunctionKey, 124: NSRightArrowFunctionKey,
                                    125: NSDownArrowFunctionKey, 126: NSUpArrowFunctionKey]
        let s = String(Character(UnicodeScalar(chars[keyCode]!)!))
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags.union(.numericPad).union(.function),
                                timestamp: 0, windowNumber: 0, context: nil, characters: s,
                                charactersIgnoringModifiers: s, isARepeat: false, keyCode: keyCode)
    }

    // MARK: Multiple carets

    func testMultipleCaretsTyping() {
        make("one\ntwo\nthree")
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.addCaret(at: 4)
        tv.addCaret(at: 8)
        type("> ")
        XCTAssertEqual(text, "> one\n> two\n> three")
        tv.deleteBackward(nil)
        XCTAssertEqual(text, ">one\n>two\n>three")
    }

    // MARK: Typing over a selection

    func testTypingOverSelectionReplacesIt() {
        make("hello world")
        tv.setSelectedRange(NSRange(location: 0, length: 5))
        type("bye")
        XCTAssertEqual(text, "bye world")
    }

    // MARK: Find and replace

    func testRegexReplaceAllIsOneUndoStep() throws {
        make("date 2024-01-31\nand 1999-12-01\nend")
        let bar = FindBar(frame: .zero)
        bar.editor = editor
        bar.regexBox.state = .on
        bar.findField.stringValue = "(\\d{4})-(\\d{2})-(\\d{2})"
        bar.replaceField.stringValue = "$3.$2.$1"
        bar.replaceAll(nil)
        XCTAssertEqual(text, "date 31.01.2024\nand 01.12.1999\nend")
        XCTAssertTrue(doc.isDirty)
        undo()
        XCTAssertEqual(text, "date 2024-01-31\nand 1999-12-01\nend", "one undo restores everything")
        XCTAssertFalse(doc.undoManager.canUndo)
    }

    func testReplaceAllInSelection() {
        make("a a a\na a a\na a a")
        tv.setSelectedRange(NSRange(location: 6, length: 5))
        let bar = FindBar(frame: .zero)
        bar.editor = editor
        bar.selectionBox.state = .on
        bar.selectionBox.performClick(nil) // off
        bar.selectionBox.performClick(nil) // on → captures the selection
        bar.findField.stringValue = "a"
        bar.replaceField.stringValue = "b"
        bar.replaceAll(nil)
        XCTAssertEqual(text, "a a a\nb b b\na a a")
    }

    @MainActor
    func testFindNextAndReplaceOne() async {
        make("cat dog cat dog")
        let bar = FindBar(frame: .zero)
        bar.editor = editor
        bar.findField.stringValue = "dog"
        bar.replaceField.stringValue = "fox"
        await bar.find(forward: true)?.value // in the background if there was no time for it in place
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 4, length: 3))
        await bar.replaceCurrent()?.value
        await bar.pendingSearch?.value
        XCTAssertEqual(text, "cat fox cat dog")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 12, length: 3), "moves on to the next match")
    }

    // MARK: Line commands

    func testLineCommandsAreUndoable() {
        make("one\ntwo\nthree")
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        tv.duplicateLine(nil)
        XCTAssertEqual(text, "one\ntwo\ntwo\nthree")
        tv.moveLineUp(nil)
        XCTAssertEqual(text, "one\ntwo\ntwo\nthree")
        tv.deleteLine(nil)
        XCTAssertEqual(text, "one\ntwo\nthree")
        tv.makeUpperCase(nil)
        XCTAssertEqual(text, "one\nTWO\nthree")
        undo(); undo(); undo(); undo()
        XCTAssertEqual(text, "one\ntwo\nthree")
    }

    func testTabIndentsSelectedLines() {
        make("a\nb\nc")
        tv.setSelectedRange(NSRange(location: 0, length: 3))
        tv.insertTab(nil)
        XCTAssertEqual(text, "    a\n    b\nc", "the default indent is 4 spaces")
        tv.insertBacktab(nil)
        XCTAssertEqual(text, "a\nb\nc")
    }

    func testTabInsertsSpacesWhenConfigured() {
        var s = AppSettings()
        s.indentWithSpaces = true
        s.tabWidth = 4
        make("ab", settings: s)
        tv.setSelectedRange(NSRange(location: 1, length: 0))
        doc.undoManager.beginUndoGrouping()
        tv.insertTab(nil)
        doc.undoManager.endUndoGrouping()
        XCTAssertEqual(text, "a   b", "spaces up to the next tab stop")
    }

    // MARK: Invisibles, line index

    func testInvisibleColors() throws {
        _ = NSApplication.shared
        func luminance(_ color: NSColor) -> CGFloat {
            func linear(_ v: CGFloat) -> CGFloat {
                v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                guard let ink = Theme.invisible.usingColorSpace(.sRGB) else { return XCTFail("Missing ink") }
                let tokens: [TokenKind] = [.keyword, .string, .comment, .number]
                for color in tokens.map({ Theme.color(for: $0) }) + [Theme.bracket, Theme.searchMatch, .systemOrange] {
                    XCTAssertNotEqual(ink, color.withAlphaComponent(1).usingColorSpace(.sRGB))
                }
                var backgrounds = [NSColor.textBackgroundColor]
                if name == .darkAqua {
                    backgrounds.append(NSColor(srgbRed: 46 / 255, green: 52 / 255, blue: 64 / 255, alpha: 1))
                }
                for background in backgrounds {
                    let a = luminance(ink)
                    guard let rgb = background.usingColorSpace(.sRGB) else { return XCTFail("Missing background") }
                    let b = luminance(rgb)
                    XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5)
                }
            }
        }
    }

    func testEnableInvisiblesInOpenUnwrappedDocument() throws {
        var settings = AppSettings()
        settings.wrapLines = false
        settings.showInvisibles = false
        settings.fontSize = 20
        make(String(repeating: "x", count: 200) + "\nlast", settings: settings)
        doc.lineEnding = .crlf
        window.display()
        let manager = try XCTUnwrap(tv.textLayoutManager)
        let right = tv.textContainerOrigin.x + manager.usageBoundsForTextContainer.maxX
        XCTAssertGreaterThan(right, editor.scrollView.contentSize.width)
        let original = tv.frame.width

        for _ in 0..<2 {
            settings.showInvisibles = true
            editor.apply(settings: settings)
            // Measure before the test can trigger another layout or resize.
            let width = tv.frame.width
            XCTAssertGreaterThan(tv.lineEndingMargin, 0)
            XCTAssertGreaterThanOrEqual(width, right + tv.lineEndingMargin)
            settings.showInvisibles = false
            editor.apply(settings: settings)
            XCTAssertEqual(tv.frame.width, original)
        }
    }

    func testUnwrappedLineReservesSpaceForEnding() throws {
        var settings = AppSettings()
        settings.wrapLines = false
        settings.showInvisibles = true
        settings.fontSize = 20
        make(String(repeating: "x", count: 200) + "\nlast", settings: settings)
        doc.lineEnding = .crlf
        let manager = try XCTUnwrap(tv.textLayoutManager)

        func checkWidth() throws -> CGFloat {
            window.layoutIfNeeded()
            manager.ensureLayout(for: manager.documentRange)
            tv.sizeToFit()
            let fragment = try XCTUnwrap(manager.textLayoutFragment(for: manager.documentRange.location)
                as? InvisiblesLayoutFragment)
            let labelWidth = try XCTUnwrap(fragment.flag).labelWidth
            let right = tv.textContainerOrigin.x + fragment.layoutFragmentFrame.maxX
            XCTAssertGreaterThanOrEqual(tv.frame.width, right + labelWidth)
            let width = tv.frame.width
            tv.setFrameSize(tv.frame.size)
            XCTAssertEqual(tv.frame.width, width)
            return width
        }

        let original = try checkWidth()
        settings.fontSize = 32
        editor.apply(settings: settings)
        let enlarged = try checkWidth()
        XCTAssertGreaterThan(enlarged, original)
        settings.showInvisibles = false
        editor.apply(settings: settings)
        XCTAssertLessThan(tv.frame.width, enlarged)
        settings.showInvisibles = true
        settings.wrapLines = true
        editor.apply(settings: settings)
        XCTAssertLessThan(tv.frame.width, enlarged)
        settings.wrapLines = false
        settings.fontSize = 20
        editor.apply(settings: settings)
        XCTAssertEqual(try checkWidth(), original)
    }

    func testLineEndingSnapshotsChangeAndRoundTrip() throws {
        var settings = AppSettings()
        settings.showInvisibles = true
        make("first\n\nlast", settings: settings)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        func snapshot() throws -> Data {
            window.displayIfNeeded()
            TestHooks.snapshot(editor.scrollView, to: file.path)
            return try Data(contentsOf: file)
        }
        let lf = try snapshot()
        doc.lineEnding = .crlf
        XCTAssertNotEqual(try snapshot(), lf)
        doc.lineEnding = .lf
        XCTAssertEqual(try snapshot(), lf)
    }

    func testInvisibleLabelsFollowDocumentAndReload() throws {
        var settings = AppSettings()
        settings.showInvisibles = true
        settings.fontSize = 32
        let first = Document(text: "a\n\nlast", lineEnding: .cr)
        let second = Document(text: "b\n", lineEnding: .lf)
        func flag(_ document: Document) throws -> InvisiblesFlag {
            let editor = document.makeEditorIfNeeded(settings: settings)
            let manager = try XCTUnwrap(editor.textView.textLayoutManager)
            manager.ensureLayout(for: manager.documentRange)
            let fragment = manager.textLayoutFragment(for: manager.documentRange.location)
            return try XCTUnwrap((fragment as? InvisiblesLayoutFragment)?.flag)
        }
        let state = try flag(first)
        XCTAssertEqual(state.lineEnding, .cr)
        XCTAssertLessThan(state.labelFont.pointSize, 32)
        XCTAssertGreaterThan(state.labelWidth, 12)
        first.lineEnding = .crlf
        XCTAssertEqual(state.lineEnding, .crlf)
        XCTAssertEqual(try flag(second).lineEnding, .lf)
        first.apply(try TextCodec.decode(Data("a\nb".utf8)))
        XCTAssertEqual(try flag(first).lineEnding, .lf)
    }

    func testInvisiblesFollowSettingsAndViewMenu() {
        make("a b")
        let menu = MenuBuilder.viewMenu()
        let item = menu.items.first { $0.action == Selector(("toggleInvisibles:")) }
        XCTAssertNotNil(item, "View menu has the Show Invisibles command")
        XCTAssertFalse(item?.keyEquivalent.isEmpty ?? true)
        var s = AppSettings()
        s.showInvisibles = true
        editor.apply(settings: s)
        XCTAssertTrue(editor.invisiblesShown)
        s.showInvisibles = false
        editor.apply(settings: s)
        XCTAssertFalse(editor.invisiblesShown)
    }

    func testLineIndexFollowsEdits() {
        make("a\nb\nc")
        tv.setSelectedRange(NSRange(location: 1, length: 0))
        type("\n\n")
        XCTAssertEqual(editor.lineIndex.lineCount, 5)
        XCTAssertEqual(editor.caretPosition().line, 3)
        editor.goTo(line: 5)
        XCTAssertEqual(tv.selectedRange().location, (text as NSString).length - 1)
    }
}

extension EditorTests {
    @MainActor
    func testScrollToUnwrappedLineOutsideInitialViewport() async throws {
        var settings = AppSettings()
        settings.wrapLines = false
        let rows = String(repeating: "row\n", count: 500)
        make(rows + String(repeating: "x", count: 300) + "\n" + rows, settings: settings)
        window.display()
        let manager = try XCTUnwrap(tv.textLayoutManager)
        for show in [false, true, false] {
            editor.goTo(line: 1)
            window.display()
            settings.showInvisibles = show
            settings.fontSize += 2
            editor.apply(settings: settings)
            window.display()
            if show {
                let bar = FindBar(frame: .zero)
                bar.editor = editor
                bar.findField.stringValue = "xxx"
                // On a slow machine the search does not fit into its time in place and goes to the background.
                await bar.find(forward: true)?.value
                XCTAssertEqual(tv.selectedRange().location, rows.count)
            } else {
                editor.goTo(line: 501)
            }
            window.display()
            let width = tv.frame.width
            let start = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: rows.count))
            let fragment = try XCTUnwrap(manager.textLayoutFragment(for: start))
            let right = tv.textContainerOrigin.x + fragment.layoutFragmentFrame.maxX
            XCTAssertGreaterThan(right, editor.scrollView.contentSize.width)
            XCTAssertGreaterThanOrEqual(width, right + tv.lineEndingMargin)
            let y = tv.visibleRect.minY
            tv.scroll(NSPoint(x: width, y: y))
            window.display()
            XCTAssertGreaterThanOrEqual(tv.visibleRect.maxX, right + tv.lineEndingMargin)
            XCTAssertEqual(tv.visibleRect.minY, y, accuracy: 1)
            XCTAssertEqual(tv.frame.width, width)
        }
    }

    func testScrollAndRestoreLastUnwrappedLine() throws {
        var settings = AppSettings()
        settings.wrapLines = false
        settings.showInvisibles = true
        let rows = String(repeating: "row\n", count: 500)
        make(rows + String(repeating: "x", count: 300) + "\n", settings: settings)
        doc.lineEnding = .crlf
        window.display()
        let manager = try XCTUnwrap(tv.textLayoutManager)
        let start = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: rows.count))
        tv.scroll(NSPoint(x: 0, y: tv.frame.height))
        window.display()
        let width = tv.frame.width
        let fragment = try XCTUnwrap(manager.textLayoutFragment(for: start))
        let right = tv.textContainerOrigin.x + fragment.layoutFragmentFrame.maxX + tv.lineEndingMargin
        XCTAssertGreaterThan(right, editor.scrollView.contentSize.width)
        XCTAssertGreaterThanOrEqual(width, right)
        doc.restoredScrollY = tv.visibleRect.minY
        for _ in 0..<2 {
            tv.scroll(.zero)
            window.display()
            tv.scroll(NSPoint(x: 0, y: doc.restoredScrollY))
            window.display()
            XCTAssertEqual(tv.frame.width, width)
            XCTAssertEqual(tv.visibleRect.minY, doc.restoredScrollY, accuracy: 1)
        }
        for _ in 0..<2 {
            tv.scroll(.zero)
            window.display()
            window.contentView = NSView(frame: editor.scrollView.frame)
            window.contentView = editor.scrollView
            editor.restoreViewState()
            window.display()
            XCTAssertEqual(tv.visibleRect.minY, doc.restoredScrollY, accuracy: 1)
            XCTAssertEqual(tv.frame.width, width)
            XCTAssertGreaterThanOrEqual(tv.frame.width, right)
        }
    }

    func testWrappingResetsHorizontalScroll() {
        var settings = AppSettings()
        settings.wrapLines = false
        settings.showInvisibles = true
        make(String(repeating: "x", count: 300) + String(repeating: "\nlast", count: 500), settings: settings)
        window.display()
        let clip = editor.scrollView.contentView
        tv.scroll(NSPoint(x: 500, y: 0))
        XCTAssertGreaterThan(clip.bounds.minX, 0)

        // AppKit sometimes clamps the offset as a side effect of shrinking the frame.
        // Check that the editor returns to the leading edge before reflow starts.
        var resetBeforeReflow = false
        editor.onScroll = { [weak tv] in
            if tv?.enclosingScrollView?.hasHorizontalScroller == true && clip.bounds.minX == -clip.contentInsets.left {
                resetBeforeReflow = true
            }
        }
        settings.wrapLines = true
        editor.apply(settings: settings)
        window.display()
        editor.onScroll = nil
        XCTAssertTrue(resetBeforeReflow)
        XCTAssertEqual(clip.bounds.minX, -clip.contentInsets.left)
    }
}

// Unwrapped text: the width the line numbers cover is not part of the visible area.
extension EditorTests {
    private var clip: NSClipView { editor.scrollView.contentView }

    /// As in the app: the editor does not touch the window's rounded corners, where AppKit adds insets of its own.
    private func embedEditor() {
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = host
        editor.scrollView.frame = host.bounds.insetBy(dx: 20, dy: 20)
        editor.scrollView.autoresizingMask = [.width, .height]
        host.addSubview(editor.scrollView)
        window.layoutIfNeeded()
    }

    /// Nothing to scroll sideways, and the first characters are not under the line numbers.
    private func assertNoHorizontalScroll(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
        window.layoutIfNeeded()
        window.display()
        let insets = clip.contentInsets
        XCTAssertLessThanOrEqual(tv.frame.width, clip.bounds.width - insets.left - insets.right, step, file: file, line: line)
        let start = tv.frame.minX - insets.left
        XCTAssertEqual(clip.bounds.minX, start, step, file: file, line: line)
        tv.scroll(NSPoint(x: 10_000, y: tv.visibleRect.minY))
        XCTAssertEqual(clip.bounds.minX, start, "scrolled right: \(step)", file: file, line: line)
    }

    func testShortUnwrappedLinesDoNotScrollSideways() {
        for (numbers, invisibles) in [(true, false), (true, true), (false, false), (false, true)] {
            var settings = AppSettings()
            settings.showLineNumbers = numbers
            settings.showInvisibles = invisibles
            make("abc\ndef", settings: settings)
            embedEditor()
            settings.wrapLines = false
            editor.apply(settings: settings)
            assertNoHorizontalScroll("wrap off, numbers \(numbers), invisibles \(invisibles)")
            // Twice in a row, with no layout pass in between.
            settings.wrapLines = true
            editor.apply(settings: settings)
            settings.wrapLines = false
            editor.apply(settings: settings)
            assertNoHorizontalScroll("wrap off again, numbers \(numbers), invisibles \(invisibles)")
            window.setContentSize(NSSize(width: 1400, height: 800))
            assertNoHorizontalScroll("larger window, numbers \(numbers), invisibles \(invisibles)")
            window.setContentSize(NSSize(width: 500, height: 300))
            assertNoHorizontalScroll("smaller window, numbers \(numbers), invisibles \(invisibles)")
            window.close()
        }
    }

    /// The editor of the first launch: AppKit puts the text view under the numbers, at minus their width.
    func testLineStartsStayClearWhenTheTextViewStartsUnderTheNumbers() {
        make(String(repeating: "row\n", count: 500))
        embedEditor()
        window.display()
        let width = clip.contentInsets.left
        XCTAssertGreaterThan(width, 0)
        tv.setFrameOrigin(NSPoint(x: -width, y: 0))
        var settings = AppSettings()
        for wrap in [false, true, false] {
            settings.wrapLines = wrap
            editor.apply(settings: settings)
            window.display()
            XCTAssertEqual(tv.frame.minX, -width)
            XCTAssertEqual(clip.bounds.minX, -2 * width, "wrap \(wrap)")
        }
        doc.restoredScrollY = 200
        editor.restoreViewState()
        XCTAssertEqual(clip.bounds.minX, -2 * width, "restored")
    }

    func testRestoredScrollKeepsLineStartsClearOfNumbers() {
        var settings = AppSettings()
        settings.wrapLines = false
        make(String(repeating: "row\n", count: 500), settings: settings)
        embedEditor()
        window.display()
        doc.restoredScrollY = 200
        editor.restoreViewState()
        XCTAssertEqual(clip.bounds.minY, 200, accuracy: 1)
        assertNoHorizontalScroll("restored")
    }

    func testDeletingOrShorteningTheLongLineRemovesTheScroll() {
        for invisibles in [false, true] {
            var settings = AppSettings()
            settings.wrapLines = false
            settings.showInvisibles = invisibles
            let long = String(repeating: "x", count: 300)
            make("abc\n\(long)\nlast", settings: settings)
            embedEditor()
            window.display()
            XCTAssertGreaterThan(tv.frame.width, clip.bounds.width)
            tv.scroll(NSPoint(x: 10_000, y: 0))
            XCTAssertGreaterThan(clip.bounds.minX, 0)
            // Back to the first character.
            tv.scroll(NSPoint(x: -10_000, y: 0))
            XCTAssertEqual(clip.bounds.minX, -clip.contentInsets.left)
            tv.scroll(NSPoint(x: 10_000, y: 0))
            // Shorter, but still wider than the window.
            let before = tv.frame.width
            func delete(_ count: Int) {
                doc.undoManager.beginUndoGrouping()
                tv.insertText("", replacementRange: NSRange(location: 4, length: count))
                doc.undoManager.endUndoGrouping()
            }
            delete(150)
            window.layoutIfNeeded()
            window.display()
            XCTAssertLessThan(tv.frame.width, before)
            XCTAssertGreaterThan(tv.frame.width, clip.bounds.width)
            delete(150)
            tv.scroll(NSPoint(x: -10_000, y: 0))
            assertNoHorizontalScroll("long line deleted, invisibles \(invisibles)")
            window.close()
        }
    }
}

extension EditorTests {
    /// An edit far from a long line that was seen before makes TextKit lay the text out again.
    func testEditingAwayFromALongLineKeepsThePlaceInTheText() {
        var settings = AppSettings()
        settings.wrapLines = false
        let rows = String(repeating: "row\n", count: 2000)
        make(String(repeating: "x", count: 300) + "\n" + rows, settings: settings)
        window.display()
        editor.goTo(line: 1500)
        window.display()
        let y = tv.visibleRect.minY, caret = tv.selectedRange().location
        for _ in 0..<3 {
            doc.undoManager.beginUndoGrouping()
            tv.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
            doc.undoManager.endUndoGrouping()
            window.layoutIfNeeded()
            window.display()
            XCTAssertEqual(tv.visibleRect.minY, y, accuracy: 1)
        }
        XCTAssertEqual(tv.selectedRange().location, caret + 3)
        // The long line brings its scroll back as soon as it is on the screen again.
        editor.goTo(line: 1)
        window.layoutIfNeeded()
        window.display()
        XCTAssertGreaterThan(tv.frame.width, editor.scrollView.contentView.bounds.width)
    }
}

extension EditorTests {
    /// Typing and deleting at `location` lays out a few paragraphs per key, not the text.
    private func assertEditsLayOutFewParagraphs(at location: Int, _ name: String,
                                                file: StaticString = #filePath, line: UInt = #line) {
        tv.setSelectedRange(NSRange(location: location, length: 0))
        tv.scrollRangeToVisible(tv.selectedRange())
        window.layoutIfNeeded()
        window.display()
        func edit(_ step: String, _ change: () -> Void) {
            let before = InvisiblesLayoutFragment.layouts, measured = tv.paragraphsMeasured
            doc.undoManager.beginUndoGrouping()
            change()
            doc.undoManager.endUndoGrouping()
            window.layoutIfNeeded()
            window.display()
            XCTAssertLessThanOrEqual(InvisiblesLayoutFragment.layouts - before, 200, "\(name), \(step)", file: file, line: line)
            XCTAssertLessThanOrEqual(tv.paragraphsMeasured - measured, 4, "measured: \(name), \(step)", file: file, line: line)
        }
        let here = NSRange(location: NSNotFound, length: 0)
        for i in 0..<4 { edit("type \(i)") { tv.insertText("a", replacementRange: here) } }
        for i in 0..<8 { edit("delete \(i)") { tv.deleteBackward(nil) } }
        edit("enter") { tv.insertText("\n", replacementRange: here) }
    }

    func testEditingAFileOfOneLineDoesNotLayTheWholeTextOutAgain() {
        var settings = AppSettings()
        settings.wrapLines = false
        let line = String(repeating: "lorem ipsum dolor, sit amet. ", count: 10_000_000 / 29)
        make(line, settings: settings)
        embedEditor()
        window.display()
        XCTAssertGreaterThan(tv.frame.width, clip.bounds.width)
        let length = (line as NSString).length
        for (name, location) in [("start", 20), ("middle", length / 2), ("end", length - 20)] {
            assertEditsLayOutFewParagraphs(at: location, name)
        }
        XCTAssertGreaterThan(tv.paragraphsMeasured, 0, "the lines to be edited are measured")
    }

    /// A long line that was on screen must not make edits elsewhere lay the whole text out again.
    func testEditsAwayFromALongLineDoNotLayTheWholeTextOutAgain() {
        for longLineFirst in [true, false] {
            var settings = AppSettings()
            settings.wrapLines = false
            let long = String(repeating: "x", count: 300)
            let rows = String(repeating: "row\n", count: 2000)
            make(longLineFirst ? long + "\n" + rows : rows + long, settings: settings)
            window.isReleasedWhenClosed = false
            embedEditor()
            window.display()
            editor.goTo(line: longLineFirst ? 1 : 2001)
            window.layoutIfNeeded()
            window.display()
            let width = tv.frame.width
            XCTAssertGreaterThan(width, clip.bounds.width)
            let middle = (tv.string as NSString).length / 2
            assertEditsLayOutFewParagraphs(at: middle, "long line first \(longLineFirst)")
            // Its scroll stays while it is off the screen.
            XCTAssertEqual(tv.frame.width, width, accuracy: 64)
            // Deleting it later, while it is off the screen, removes the scroll.
            doc.undoManager.beginUndoGrouping()
            tv.insertText("", replacementRange: (tv.string as NSString).range(of: long))
            doc.undoManager.endUndoGrouping()
            window.layoutIfNeeded()
            window.display()
            XCTAssertLessThanOrEqual(tv.frame.width, clip.bounds.width - clip.contentInsets.left)
            // Undo brings the line back; the width returns when it is on the screen.
            doc.undoManager.undo()
            editor.goTo(line: longLineFirst ? 1 : 2001)
            window.layoutIfNeeded()
            window.display()
            XCTAssertGreaterThan(tv.frame.width, clip.bounds.width)
            window.close()
        }
    }

    func testSmallerFontNarrowsTheUnwrappedView() {
        var settings = AppSettings()
        settings.wrapLines = false
        settings.fontSize = 32
        make("abc\n" + String(repeating: "x", count: 100), settings: settings)
        embedEditor()
        window.display()
        let wide = tv.frame.width
        settings.fontSize = 10
        editor.apply(settings: settings)
        window.layoutIfNeeded()
        window.display()
        XCTAssertLessThan(tv.frame.width, wide / 2)
        XCTAssertGreaterThan(tv.frame.width, clip.bounds.width - clip.contentInsets.left)
    }
}

extension EditorTests {
    /// ⌘Z brings the long line back with its scroll, ⇧⌘Z removes both again.
    func testUndoAndRedoOfALongLineBringItsScrollBackAndRemoveIt() {
        for invisibles in [false, true] {
            var settings = AppSettings()
            settings.wrapLines = false
            settings.showInvisibles = invisibles
            let long = String(repeating: "x", count: 300)
            make("abc\n\(long)\nlast", settings: settings)
            embedEditor()
            window.display()
            func settle() {
                window.layoutIfNeeded()
                window.display()
            }
            doc.undoManager.beginUndoGrouping()
            tv.insertText("", replacementRange: NSRange(location: 4, length: 300))
            doc.undoManager.endUndoGrouping()
            settle()
            tv.scroll(NSPoint(x: -10_000, y: 0))
            assertNoHorizontalScroll("deleted, invisibles \(invisibles)")
            for round in 1...2 {
                doc.undoManager.undo()
                settle()
                XCTAssertEqual(tv.string, "abc\n\(long)\nlast")
                let used = tv.textLayoutManager?.usageBoundsForTextContainer.maxX ?? 0
                XCTAssertGreaterThanOrEqual(tv.frame.width, used + tv.textContainerInset.width, "undo \(round)")
                XCTAssertGreaterThan(tv.frame.width, clip.bounds.width, "undo \(round)")
                tv.scroll(NSPoint(x: 10_000, y: 0))
                XCTAssertGreaterThan(clip.bounds.minX, 0, "undo \(round)")
                doc.undoManager.redo()
                settle()
                XCTAssertEqual(tv.string, "abc\n\nlast")
                assertNoHorizontalScroll("redo \(round), invisibles \(invisibles)")
            }
            window.close()
        }
    }
}

extension EditorTests {
    /// Repeats the same "random" edits on every run.
    private struct FixedRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state ^ (state >> 29)
        }
    }

    /// Whatever is edited without wrapping, the text on the screen is laid out and fits the view, and the view is not
    /// wider than the longest line.
    func testRandomUnwrappedEditsKeepTheTextOnScreenAndTheWidthRight() {
        for seed in 1...4 {
            var random = FixedRandom(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15)
            func number(_ range: Range<Int>) -> Int { Int.random(in: range, using: &random) }
            var settings = AppSettings()
            settings.wrapLines = false
            settings.showInvisibles = seed % 2 == 0
            let lines = (0..<400).map { _ in String(repeating: "x", count: number(0..<20) == 0 ? number(100..<500) : number(0..<30)) }
            make(lines.joined(separator: "\n"), settings: settings)
            window.isReleasedWhenClosed = false
            embedEditor()
            window.display()
            defer { window.close() }
            for step in 0..<150 {
                let length = tv.text.length, at = number(0..<length + 1), caret = NSRange(location: at, length: 0)
                doc.undoManager.beginUndoGrouping()
                switch number(0..<8) {
                case 0, 1:
                    tv.setSelectedRange(caret)
                    tv.scrollRangeToVisible(caret)
                    tv.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
                case 2: tv.insertText(String(repeating: "z", count: number(1..<400)), replacementRange: caret)
                case 3, 4: tv.insertText("", replacementRange: (tv.string as NSString).lineRange(for: caret))
                case 5: tv.insertText("\n", replacementRange: caret)
                case 6: tv.insertText("", replacementRange: NSRange(location: at, length: min(length - at, 60)))
                default:
                    tv.setSelectedRange(caret)
                    tv.scrollRangeToVisible(caret)
                }
                doc.undoManager.endUndoGrouping()
                if number(0..<6) == 0, doc.undoManager.canUndo { doc.undoManager.undo() }
                window.layoutIfNeeded()
                window.display()
                let place = "seed \(seed), step \(step)"
                guard let manager = tv.textLayoutManager, let viewport = manager.textViewportLayoutController.viewportRange
                else { return XCTFail("nothing is laid out on the screen: \(place)") }
                var right: CGFloat = 0
                manager.enumerateTextLayoutFragments(from: viewport.location) { fragment in
                    guard fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending else { return false }
                    right = max(right, fragment.layoutFragmentFrame.maxX)
                    return true
                }
                let margin = tv.textContainerInset.width + tv.lineEndingMargin
                XCTAssertGreaterThanOrEqual(tv.frame.width + 0.5, right + margin, "text is cut off: \(place)")
                let longest = tv.string.components(separatedBy: "\n").map(\.count).max() ?? 0
                let widest = CGFloat(longest) * tv.font!.maximumAdvancement.width + 10 + margin
                XCTAssertLessThanOrEqual(tv.frame.width, max(tv.visibleWidth, widest + 64) + 1, "extra scroll: \(place)")
            }
        }
    }
}
