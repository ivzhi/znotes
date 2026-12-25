import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Editing a text that has LF, CR and CRLF: which break new lines get, and that nothing else changes the others.
final class LineBreakEditingTests: XCTestCase {
    private var doc: Document!
    private var tv: ZTextView!
    private var window: NSWindow!
    private var kept: [(Document, NSWindow)] = []
    private lazy var pasteboard = NSPasteboard.withUniqueName()

    override func tearDown() {
        kept.forEach { $0.1.close() }
        kept = []
        pasteboard.releaseGlobally()
    }

    @discardableResult
    private func make(_ text: String, _ ending: LineEnding = .lf, _ selection: NSRange = NSRange(location: 0, length: 0),
                      settings: AppSettings = AppSettings()) -> ZTextView {
        _ = NSApplication.shared
        doc = Document(text: text, untitledNumber: 1, lineEnding: ending)
        let editor = doc.makeEditorIfNeeded(settings: settings)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        editor.scrollView.frame = window.contentView!.bounds
        window.contentView!.addSubview(editor.scrollView)
        window.makeFirstResponder(editor.textView)
        window.layoutIfNeeded()
        kept.append((doc, window))
        tv = editor.textView
        tv.pasteboard = pasteboard
        tv.setSelectedRange(selection)
        return tv
    }

    private func at(_ location: Int, _ length: Int = 0) -> NSRange { NSRange(location: location, length: length) }
    /// `==` of strings with breaks is exact, but a failure prints them as lines.
    private func check(_ expected: String, _ selection: NSRange? = nil, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual((tv.text as String).debugDescription, expected.debugDescription, note, line: line)
        XCTAssertEqual(tv.lineIndex.starts, LineIndex(expected as NSString).starts, note, line: line)
        if let selection { XCTAssertEqual(tv.selectedRange(), selection, note, line: line) }
    }

    /// Undo gives back the text from before `act`, redo the one after it.
    private func history(_ note: String = "", line: UInt = #line, _ act: () -> Void) {
        let before = tv.text as String
        doc.undoManager.groupsByEvent = false
        doc.undoManager.beginUndoGrouping()
        act()
        doc.undoManager.endUndoGrouping()
        let after = tv.text as String
        doc.undoManager.undo()
        XCTAssertEqual((tv.text as String).debugDescription, before.debugDescription, "undo " + note, line: line)
        doc.undoManager.redo()
        XCTAssertEqual((tv.text as String).debugDescription, after.debugDescription, "redo " + note, line: line)
    }

    private func put(_ s: String, fromZnotes: Bool = false) {
        pasteboard.clearContents()
        pasteboard.setString(s, forType: .string)
        if fromZnotes { pasteboard.setString("1", forType: .znotesText) }
    }

    // MARK: New lines

    /// AC-3, FR-9.
    func testNewLinesGetTheKindOfTheTab() {
        for ending in LineEnding.allCases {
            let br = ending.sequence
            make("ab", ending, at(1)).insertNewline(nil)
            check("a\(br)b", at(1 + br.utf16.count))
            make("  ab", ending, at(3)).insertNewline(nil)
            check("  a\(br)  b")
            make("ab", ending, at(1)).insertNewlineIgnoringFieldEditor(nil)
            check("a\(br)b", nil, "⌥Enter")
            make("ab", ending, at(1)).insertText("1\n2\r3\r\n4", replacementRange: at(NSNotFound))
            check("a1\(br)2\(br)3\(br)4b", nil, "typed or dictated")
            make("ab", ending, at(1)).insertText(NSAttributedString(string: "1\n2"), replacementRange: at(1))
            check("a1\(br)2b")
            make("ab\ncd", ending, at(1)).addCaret(at: 4)
            tv.insertNewline(nil)
            check("a\(br)b\nc\(br)d")
            make("- a", ending, at(3)).insertNewline(nil)
            check("- a\(br)- ", nil, "list")
            make("- a", ending, at(3)).keyModifiers = { .shift }
            tv.insertNewline(nil)
            check("- a\(br)  ", nil, "a line of the item")
        }
        make("{}", .crlf, at(1))
        doc.languageOverride = .language("json")
        tv.insertNewline(nil)
        check("{\r\n    \r\n}", at(7))
    }

    /// ⌃O and ⌃Y are AppKit commands of their own.
    func testOpenLineAndYank() {
        make("ab", .crlf, at(1)).doCommand(by: Selector(("insertNewline:")))
        check("a\r\nb")
        make("a\nb\rc", .crlf, at(0, 4)).deleteBackward(nil)
        make("x\ny", .crlf, at(1)).deleteToEndOfParagraph(nil) // removes the LF
        tv.yank(nil)
        check("x\ny", nil, "the removed break comes back as it was")
    }

    // MARK: The rule for a CR next to a LF

    /// AC-23, 24, and the same through every way AppKit changes the text.
    func testABreakIsNeverLost() {
        make("abc\ndef", .cr, at(3)).insertNewline(nil)
        check("abc\n\rdef", at(4))
        make("abc\n\ndef", .cr, at(3)).insertNewline(nil)
        check("abc\n\n\rdef", at(4))
        make("a\r\rb", .lf, at(3)).insertNewline(nil)
        check("a\n\r\rb", at(4))

        let cases: [(String, NSRange, (ZTextView) -> Void)] = [
            ("backspace", at(2, 2), { $0.deleteBackward(nil) }),
            ("delete", at(2, 2), { $0.deleteForward(nil) }),
            ("cut", at(2, 2), { $0.cut(nil) }),
            ("word back", at(4), { $0.deleteWordBackward(nil) }),
            ("word forward", at(2), { $0.deleteWordForward(nil) }),
            ("to the end of the line", at(2), { $0.deleteToEndOfLine(nil) }),
            ("to the end of the paragraph", at(2), { $0.deleteToEndOfParagraph(nil) }),
            ("to the start of the line", at(4), { $0.deleteToBeginningOfLine(nil) }),
            ("typing nothing", at(2, 2), { $0.insertText("", replacementRange: self.at(NSNotFound)) }),
            ("our edit", at(0), { $0.apply([TextEdit(self.at(2, 2), "")]) }),
        ]
        for (name, selection, act) in cases {
            make("a\rXX\nb", .lf, selection)
            history(name) { act(tv) }
            check("a\n\rb", nil, name)
        }
    }

    /// Random edits through AppKit against the rule itself: the text, the lines and the undo.
    func testRandomEditsFollowTheRule() {
        var random = SystemRandomNumberGenerator()
        let pieces = ["\n", "\r", "\r\n", "x", "y\r", "\nz"]
        for _ in 0..<20 {
            make("a\r\nb\nc\rd\r\r\n\n", LineEnding.allCases.randomElement(using: &random)!)
            doc.undoManager.groupsByEvent = false
            var texts = [tv.text as String]
            for _ in 0..<60 {
                let location = Int.random(in: 0...tv.text.length, using: &random)
                tv.setSelectedRange(at(location, Int.random(in: 0...min(3, tv.text.length - location), using: &random)))
                let selection = tv.selectedRange(), text = tv.text.copy() as! NSString
                let deletes = selection.length > 0 && Bool.random(using: &random)
                let piece = deletes ? "" : pieces.randomElement(using: &random)!
                let new = TextCodec.convertLineEndings(piece, to: tv.lineEnding)!
                let model = NSMutableString(string: text)
                for e in LineBreakRule.adjust([TextEdit(selection, new)], in: text).reversed() { model.replaceCharacters(in: e.range, with: e.replacement) }
                doc.undoManager.beginUndoGrouping()
                if deletes { tv.deleteBackward(nil) } else { tv.insertText(piece, replacementRange: at(NSNotFound)) }
                doc.undoManager.endUndoGrouping()
                // As the app does after every event. Without it TextKit may ask for the text of a paragraph that is gone.
                tv.layoutViewport()
                let note = "\(piece.debugDescription) at \(selection) in \((text as String).debugDescription)"
                check(model as String, nil, note)
                guard (tv.text as String).utf8.elementsEqual((model as String).utf8) else { return }
                texts.append(tv.text as String)
            }
            for text in texts.dropLast().reversed() {
                doc.undoManager.undo()
                tv.layoutViewport()
                guard (tv.text as String).utf8.elementsEqual(text.utf8) else { return XCTFail("undo gives \((tv.text as String).debugDescription), not \(text.debugDescription)") }
            }
        }
    }

    func testCaretStaysOnItsLineWhenBreaksChangePlaces() {
        make("a\rX\nb", .lf, at(3)).deleteBackward(nil)
        check("a\n\rb", at(2))
        XCTAssertEqual(tv.lineIndex.line(at: tv.selectedRange().location), 1)
    }

    /// An input method: it ends with text, with nothing, or with a break, between a CR and a LF.
    func testInputMethod() {
        func compose(_ name: String, _ expected: String, _ end: (ZTextView) -> Void) {
            for (text, selection) in [("a\r\nb", at(0)), ("a\rXX\nb", at(2, 2))] {
                make(text, .lf, selection)
                guard selection.length > 0 else { continue }
                history(name) {
                    tv.setMarkedText("ж", selectedRange: at(1), replacementRange: at(NSNotFound))
                    XCTAssertTrue(tv.hasMarkedText())
                    tv.setMarkedText("жж", selectedRange: at(2), replacementRange: at(NSNotFound))
                    end(tv)
                }
                XCTAssertFalse(tv.hasMarkedText())
                check(expected, nil, name)
            }
        }
        compose("cancelled", "a\n\rb") { $0.setMarkedText("", selectedRange: self.at(0), replacementRange: self.at(NSNotFound)); $0.unmarkText() }
        compose("cancelled with an empty text", "a\n\rb") { $0.insertText("", replacementRange: self.at(NSNotFound)) }
        compose("committed", "a\rя\nb") { $0.insertText("я", replacementRange: self.at(NSNotFound)) }
        compose("kept", "a\rжж\nb") { $0.unmarkText() }
        compose("a line", "a\n\n\rb") { $0.insertText("\n", replacementRange: self.at(NSNotFound)) }
    }

    /// The text changes for another reason while "´" waits for its letter (⌥E): the input ends there, breaks stay whole.
    func testTextChangesDuringInput() {
        let original = "a\r\nbcd\r\ne\r\nf"
        func start(_ caret: Int, line: UInt = #line) {
            make(original, .crlf, at(caret))
            doc.undoManager.groupsByEvent = false
            doc.undoManager.beginUndoGrouping()
            tv.setMarkedText("´", selectedRange: at(1), replacementRange: at(NSNotFound))
            doc.undoManager.endUndoGrouping()
            XCTAssertTrue(tv.hasMarkedText(), line: line)
        }
        func type(_ s: String) {
            doc.undoManager.beginUndoGrouping()
            tv.insertText(s, replacementRange: at(NSNotFound))
            doc.undoManager.endUndoGrouping()
        }
        for caret in [0, 1, 3, 4, 6, 8, 9, 11, 12] {
            let note = "caret \(caret)"
            let marked = (original as NSString).replacingCharacters(in: at(caret), with: "´")

            start(caret)
            doc.undoManager.undo()
            check(original, nil, "undo, " + note)
            XCTAssertFalse(tv.hasMarkedText(), note)
            doc.undoManager.redo()
            check(marked, nil, "redo, " + note)

            start(caret)
            doc.apply(DecodedText(text: "a\r\nb\r\nc\r\nd", encoding: .utf8, hasBOM: false, lineEnding: .crlf))
            check("a\r\nb\r\nc\r\nd", nil, "reload, " + note)
            type("Q")
            XCTAssertEqual(tv.lineIndex.lineCount, 4, "typing after a reload, " + note)
            XCTAssertFalse(tv.lineIndex.hasBreaks(otherThan: .crlf), note)

            start(caret)
            doc.undoManager.beginUndoGrouping()
            doc.pluginApply([(at(0), "xy")], undoName: "")
            doc.undoManager.endUndoGrouping()
            check("xy" + marked, nil, "plugin, " + note)
            let typed = ("xy" + marked as NSString).replacingCharacters(in: tv.selectedRange(), with: "Q")
            type("Q")
            check(typed, nil, "typing after a plugin, " + note)
            doc.undoManager.undo()
            doc.undoManager.undo()
            doc.undoManager.undo()
            check(original, nil, "all undone, " + note)
        }

        start(4)
        history { tv.moveLineUp(nil) }
        check("b´cd\r\na\r\ne\r\nf")
        type("Q")
        check("b´Qcd\r\na\r\ne\r\nf")

        // An insertion somewhere else, and a command of AppKit.
        start(8)
        history { tv.insertText("QQ", replacementRange: at(0)) }
        check("QQa\r\nbcd\r\n´e\r\nf")
        start(8)
        history {
            tv.setMarkedText("жж", selectedRange: at(2), replacementRange: at(0))
            tv.insertText("QQ", replacementRange: at(NSNotFound))
        }
        check("QQa\r\nbcd\r\n´e\r\nf")
        start(4)
        history { tv.deleteToBeginningOfLine(nil) }
        XCTAssertEqual(tv.lineIndex.lineCount, 4)
        XCTAssertFalse(tv.lineIndex.hasBreaks(otherThan: .crlf))
    }

    /// FR-19: ⌃T swaps a CRLF as one character, with the caret where AppKit puts it for a LF.
    func testTranspose() {
        for br in LineEnding.allCases.map(\.sequence) {
            let n = br.utf16.count
            func swap(_ text: String, _ caret: Int, _ expected: String, _ end: Int, line: UInt = #line) {
                make(text, .lf, at(caret))
                history("caret \(caret)", line: line) { tv.transpose(nil) }
                check(expected, nil, "caret \(caret) in \(text.debugDescription)", line: line)
                make(text, .lf, at(caret)).transpose(nil)
                check(expected, at(end), "caret \(caret) in \(text.debugDescription)", line: line)
            }
            swap("a\(br)b\(br)c", 1, "a\(br)b\(br)c", 1) // one character before the caret: nothing to swap
            swap("a\(br)b\(br)c", 1 + n, "ab\(br)\(br)c", 2 + n)
            swap("a\(br)b\(br)c", 2 + n, "ab\(br)\(br)c", 2 + n)
            swap("ab\(br)c", 2, "ba\(br)c", 2)
            swap("a\(br)\(br)b", 1 + n, "\(br)a\(br)b", 1 + n)
            swap("a\(br)", 1 + n, "\(br)a", 1 + n)
            swap("a\(br)👍c", 1 + n, "a👍\(br)c", 3 + n)
            swap("\(br)a", 0, "\(br)a", 0)
        }
        // A lone CR and a lone LF do not become one break.
        for (text, caret) in [("a\rx\nb", 2), ("a\rx\nb", 3), ("a\n\r\nb", 2), ("a\r\n\rb", 3), ("a\r\r\nb", 2), ("\nx\r\n", 2)] {
            make(text, .lf, at(caret)).transpose(nil)
            XCTAssertEqual(tv.lineIndex.lineCount, LineIndex(text as NSString).lineCount, text.debugDescription)
        }
    }

    /// FR-9: dictation programs insert text through accessibility.
    func testAccessibilityInsertion() {
        for ending in LineEnding.allCases {
            make("ab", ending, at(1))
            history { tv.setAccessibilitySelectedText("1\n2\r\n3") }
            check("a1\(ending.sequence)2\(ending.sequence)3b")
        }
    }

    /// AppKit code that changes the storage without asking.
    func testUnannouncedEdit() {
        make("a\rXX\nb")
        tv.textStorage!.replaceCharacters(in: at(2, 2), with: "")
        tv.didChangeText()
        check("a\n\rb")
    }

    // MARK: Pasteboard, dragging, services

    /// AC-7, FR-10.
    func testPasteFromAnotherProgram() {
        put("1\n2")
        make("", .crlf).paste(nil)
        check("1\r\n2", at(4))
        make("", .cr).paste(nil)
        check("1\r2")
    }

    /// AC-8, FR-11, FR-12.
    func testCutAndPasteInsideZnotesKeepsTheBreaks() {
        let original = "a\nb\r\nc-end"
        make(original, .cr, at(0, 6))
        doc.undoManager.groupsByEvent = false
        doc.undoManager.beginUndoGrouping(); tv.cut(nil); doc.undoManager.endUndoGrouping()
        check("-end")
        XCTAssertEqual(pasteboard.string(forType: .string)?.debugDescription, "a\nb\r\nc".debugDescription, "other programs get the breaks as they are")
        tv.setSelectedRange(at(4))
        doc.undoManager.beginUndoGrouping(); tv.paste(nil); doc.undoManager.endUndoGrouping()
        check("-enda\nb\r\nc")
        doc.undoManager.undo()
        doc.undoManager.undo()
        check(original)
        // Another tab.
        make("", .crlf).paste(nil)
        check("a\nb\r\nc")
    }

    func testCopiedCaretsAndBlockAreJoinedWithTheKindOfTheTab() {
        make("ab\ncd", .crlf, at(0, 1)).addCaret(at: 3)
        tv.setSelections([at(0, 1), at(3, 1)])
        tv.copy(nil)
        XCTAssertEqual(pasteboard.string(forType: .string)?.debugDescription, "a\r\nc".debugDescription)
        make("ab\ncd", .cr).setBlock(BlockSelection(anchorLine: 0, anchorColumn: 0, headLine: 1, headColumn: 1))
        tv.copy(nil)
        XCTAssertEqual(pasteboard.string(forType: .string)?.debugDescription, "a\rc".debugDescription)
        // Back as a block; lines that were not there get the kind of the tab.
        make("xy", .lf, at(1)).paste(nil)
        check("xay\n c")
        // One line per caret.
        make("1\r2", .lf).setSelections([at(1), at(3)])
        put("a\r\nb")
        tv.paste(nil)
        check("1a\r2b")
        // A part with a CR at its end.
        make("a\rb c", .lf).setSelections([at(0, 2), at(4, 1)])
        tv.copy(nil)
        XCTAssertEqual(LineIndex(pasteboard.string(forType: .string)! as NSString).lineCount, 3)
    }

    /// What services and dropped text call.
    func testServicesReadAndWriteTheSelection() {
        put("1\n2\r\n3")
        make("ab", .cr, at(1))
        history { XCTAssertTrue(tv.readSelection(from: pasteboard, type: .string)) }
        check("a1\r2\r3b")
        make("x\ny\r\nz", .cr, at(0, 6))
        XCTAssertTrue(tv.writeSelection(to: pasteboard, types: tv.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string)?.debugDescription, "x\ny\r\nz".debugDescription)
        make("ab", .cr, at(1))
        XCTAssertTrue(tv.readSelection(from: pasteboard, type: .string))
        check("ax\ny\r\nzb", nil, "text of znotes")
        // Between a CR and a LF, as the service removes the selection.
        put("")
        make("a\rXX\nb", .lf, at(2, 2))
        _ = tv.readSelection(from: pasteboard, type: .string)
        if tv.text.length == 4 { check("a\n\rb") }
    }

    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingLocation: NSPoint
        let draggingSource: Any?
        weak var draggingDestinationWindow: NSWindow?
        let draggingSourceOperationMask: NSDragOperation
        init(_ pb: NSPasteboard, _ p: NSPoint, _ window: NSWindow, source: Any?, _ mask: NSDragOperation) {
            (draggingPasteboard, draggingLocation, draggingSource, draggingDestinationWindow, draggingSourceOperationMask) = (pb, p, source, window, mask)
        }
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSequenceNumber: Int { 1 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    private func drop(at location: Int, source: Any?, _ operation: NSDragOperation = [.move, .copy, .generic]) {
        window.displayIfNeeded()
        let rect = tv.caretRect(at: location)!
        let info = Drag(pasteboard, tv.convert(NSPoint(x: rect.minX + 0.5, y: rect.midY), to: nil), window, source: source, operation)
        XCTAssertNotEqual(tv.draggingEntered(info), [])
        XCTAssertNotEqual(tv.draggingUpdated(info), [])
        XCTAssertTrue(tv.prepareForDragOperation(info))
        XCTAssertTrue(tv.performDragOperation(info))
        tv.concludeDragOperation(info)
    }

    /// Drops the selected text. AppKit keeps the range it takes away from the moment the drag starts, and only the
    /// system can start one.
    private func move(to location: Int) {
        XCTAssertTrue(tv.writeSelection(to: pasteboard, types: tv.writablePasteboardTypes))
        tv.perform(NSSelectorFromString("_setDragAndDropCharRanges:"), with: [NSValue(range: tv.selectedRange())])
        drop(at: location, source: tv)
    }

    func testDropFromAnotherProgram() {
        put("1\n2")
        make("ab\ncd", .crlf)
        history { drop(at: 1, source: nil) }
        check("a1\r\n2b\ncd", at(5))
        put("1\r2")
        make("a\rb", .lf)
        history { drop(at: 2, source: nil) }
        check("a\r1\n2b", at(5))
        put("\n1")
        make("a\rb", .lf)
        history { drop(at: 2, source: nil) }
        check("a\n\r1b", at(4), "a LF after a CR")
    }

    /// Moving text inside the window: the breaks go with it, and those left behind do not become one.
    func testDragInsideTheWindow() {
        for (text, target, expected, caret) in [
            ("a\nXX\nb", 6, "a\n\nbXX", 6), ("a\nXX\nb", 0, "XXa\n\nb", 2), // nothing to separate: AppKit alone
            ("a\rXX\nb", 6, "a\n\rbXX", 6), ("a\rXX\nb", 0, "XXa\n\rb", 2),
        ] {
            make(text, .crlf, at(2, 2))
            history("to \(target)") { move(to: target) }
            check(expected, at(caret), "to \(target)")
        }
        make("one\r\ntwo\nx", .cr, at(0, 5))
        move(to: 10)
        check("two\nxone\r\n")
        // The dropped text itself separates or meets breaks.
        make("\nx\ra\r\nb", .cr, at(0, 1))
        move(to: 3)
        XCTAssertEqual(tv.lineIndex.lineCount, 4)
    }

    // MARK: Commands on lines, plugins

    /// AC-9, 25, 31.
    func testLineCommands() {
        make("a\r\nb\nc", .lf, at(5)).moveLineUp(nil)
        check("a\r\nc\nb", at(3))
        make("a\r\nb\nc", .lf, at(0)).duplicateLine(nil)
        check("a\r\na\r\nb\nc")
        make("a\rb\n\nc", .lf, at(2)).moveLineUp(nil)
        check("b\na\n\rc", at(0))
        make("a\nb\r\nc", .lf, at(5)).deleteLine(nil)
        check("a\nb")
        make("a", .crlf, at(0)).duplicateLine(nil)
        check("a\r\na")
        make("a\rb\r\nc", .lf, at(0, 6)).indentLines(nil)
        check("    a\r    b\r\n    c")
        make("a\rb\r\nc", .lf, at(0, 6)).makeUpperCase(nil)
        check("A\rB\r\nC")
        make("ab\r\nc", .lf, at(1, 3)).duplicateLine(nil)
        check("ab\r\nab\r\nc", nil, "a selected break is not a piece of one line")
    }

    /// The selection had the break of its last line: it still has all of it.
    func testListButtonKeepsTheSelectedBreak() {
        for ending in LineEnding.allCases {
            let br = ending.sequence
            make("a\(br)b\(br)c", .lf, at(0, 2 + 2 * br.utf16.count)).performListCommand(.toggle(.bulleted))
            check("- a\(br)- b\(br)c", at(0, 6 + 2 * br.utf16.count))
            make("a\(br)b\(br)c", .lf, at(0, 2 + br.utf16.count)).performListCommand(.toggle(.bulleted))
            check("- a\(br)- b\(br)c", at(0, 6 + br.utf16.count))
        }
    }

    /// FR-15.
    func testPluginText() {
        make("a\r\nb", .crlf)
        doc.pluginApply([(range: at(4), text: "1\n2\r3\r\n4")], undoName: "x")
        check("a\r\nb1\r\n2\r3\r\n4")
        make("a\rXX\nb")
        history { doc.pluginApply([(range: at(2, 2), text: "")], undoName: "x") }
        check("a\n\rb")
    }

    // MARK: CRLF is one character

    /// AC-12, FR-19.
    func testCaretAndDeletePassAPairAtOnce() {
        make("ab\r\ncd", .lf, at(2)).moveRight(nil)
        XCTAssertEqual(tv.selectedRange(), at(4))
        tv.moveLeft(nil)
        XCTAssertEqual(tv.selectedRange(), at(2))
        tv.moveRight(nil)
        tv.deleteBackward(nil)
        check("abcd", at(2))
        make("ab\r\ncd", .lf, at(2)).deleteForward(nil)
        check("abcd", at(2))
        make("ab\r\ncd", .lf, at(3))
        XCTAssertEqual(tv.selectedRange(), at(2), "never between CR and LF")

        for (text, stops) in [("ab\r\ncd\nef\rgh", [0, 1, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12]), ("\r\n\r\n\n\r\r\n", [0, 2, 4, 5, 6, 8])] {
            make(text)
            var seen = [0]
            while seen.count < 30 { tv.moveRight(nil); if tv.selectedRange().location == seen.last { break }; seen.append(tv.selectedRange().location) }
            XCTAssertEqual(seen, stops)
            var back = [tv.selectedRange().location]
            while back.count < 30 { tv.moveLeft(nil); if tv.selectedRange().location == back.last { break }; back.append(tv.selectedRange().location) }
            XCTAssertEqual(back, stops.reversed())
        }
    }

    /// FR-20.
    func testSelectingOneBreak() {
        for (text, size) in [("ab\ncd", 1), ("ab\rcd", 1), ("ab\r\ncd", 2)] {
            make(text, .lf, at(2)).moveRightAndModifySelection(nil)
            XCTAssertEqual(tv.selectedRange(), at(2, size))
            XCTAssertEqual(doc.editor!.caretPosition().selected, size)
            tv.moveLeftAndModifySelection(nil)
            XCTAssertEqual(tv.selectedRange(), at(2))
            tv.setSelectedRange(at(2 + size))
            tv.moveLeftAndModifySelection(nil)
            XCTAssertEqual(tv.selectedRange(), at(2, size))
            tv.moveLeftAndModifySelection(nil)
            XCTAssertEqual(tv.selectedRange(), at(1, size + 1))
            tv.moveRightAndModifySelection(nil)
            tv.moveRightAndModifySelection(nil)
            XCTAssertEqual(tv.selectedRange(), at(2 + size), "shorter from the left")
            tv.setSelectedRange(at(0, 2 + size))
        }
    }
}
