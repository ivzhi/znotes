import AppKit
import CSoftText
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Gives the view the test's own mouse events. The application's queue is no good: it converts the coordinates of posted
/// events through the position of the window on the screen, and differently on macOS 15 and 26.
private final class EventWindow: NSWindow {
    var events: [NSEvent] = []

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?, inMode mode: RunLoop.Mode,
                            dequeue: Bool) -> NSEvent? {
        guard let first = events.first else { return super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: dequeue) }
        guard mask.contains(NSEvent.EventTypeMask(type: first.type)) else { return nil }
        if dequeue { events.removeFirst() }
        return first
    }
}

/// The editor with a very long line: TextKit gets it in pieces, the user must not notice.
final class LongLineTests: XCTestCase {
    private var doc: Document!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }
    private var pasteboard: NSPasteboard!
    private var window: EventWindow!

    private func make(_ text: String, name: String = "a.txt", settings: AppSettings = AppSettings(), undoByEvent: Bool = true) {
        _ = NSApplication.shared
        doc = Document(text: text, fileURL: URL(fileURLWithPath: "/tmp/\(name)"))
        doc.undoManager.groupsByEvent = undoByEvent
        editor = doc.makeEditorIfNeeded(settings: settings)
        pasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        tv.pasteboard = pasteboard
        // Not deferred: a window without a number gets events without a window, and AppKit guesses their coordinates.
        window = EventWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
    }

    override func tearDown() {
        pasteboard?.releaseGlobally()
        window?.close()
        super.tearDown()
    }

    /// One user action, for tests that turn off the grouping by events.
    private func undoGroup(_ action: () -> Void) {
        doc.undoManager.beginUndoGrouping()
        action()
        doc.undoManager.endUndoGrouping()
    }

    private var boundaries: [Int] { (tv.textStorage as! ZSoftTextStorage).boundaries.map(\.intValue) }

    private static let words = String(repeating: "alpha beta, gamma delta (epsilon) don't stop; ", count: 1_000)

    private func spin(_ seconds: Double = 0.03) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func show(_ location: Int) {
        tv.setSelectedRange(NSRange(location: location, length: 0))
        tv.scrollRangeToVisible(tv.selectedRange())
        window.display()
        spin(0.01)
        window.display()
    }

    /// What ⌘C puts on the clipboard (the system command would use the user's one).
    private func copied() -> String? {
        XCTAssertTrue(tv.writeSelection(to: pasteboard, types: tv.writablePasteboardTypes))
        return pasteboard.string(forType: .string)
    }

    /// The window's coordinates of the middle of the character at `location`.
    private func point(_ location: Int, file: StaticString = #filePath, line: UInt = #line) throws -> NSPoint {
        let r = try XCTUnwrap(tv.caretRect(at: location), file: file, line: line)
        XCTAssertTrue(tv.visibleRect.contains(NSPoint(x: r.minX, y: r.midY)), "on the screen", file: file, line: line)
        return tv.convert(NSPoint(x: r.minX + 2, y: r.midY), to: nil)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: NSPoint, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    /// Presses at `from`, drags through the rest and releases there; the view gets the later events from its window.
    private func drag(_ from: NSPoint, _ rest: [NSPoint] = [], clicks: Int = 1) throws {
        window.events = try rest.map { try mouse(.leftMouseDragged, $0, clicks: clicks) }
        window.events.append(try mouse(.leftMouseUp, rest.last ?? from, clicks: clicks))
        tv.mouseDown(with: try mouse(.leftMouseDown, from, clicks: clicks))
        XCTAssertEqual(window.events, [], "the view read all events")
    }

    // MARK: Words and mouse

    func testWordsAtABoundaryStayWhole() throws {
        make(Self.words)
        try checkWords(at: boundaries[4])
        // The same after an edit that brings another word to the boundary.
        let b = boundaries[4]
        tv.apply([TextEdit(NSRange(location: b - 30, length: 3), "")])
        try checkWords(at: boundaries.min { abs($0 - b) < abs($1 - b) }!)
        // Typing right before the boundary joins the words around it.
        let c = boundaries[6]
        tv.apply([TextEdit(NSRange(location: c - 1, length: 1), "x")])
        XCTAssertFalse(boundaries.contains(c), "the boundary left the word")
    }

    private func checkWords(at b: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let text = tv.text.copy() as! NSString // `tv.string as NSString` would be the live text
        // Words around the boundary, found in a plain copy.
        var found: [NSRange] = []
        text.enumerateSubstrings(in: NSRange(location: b - 100, length: 200), options: [.byWords, .substringNotRequired]) { _, r, _, _ in found.append(r) }
        let i = try XCTUnwrap(found.firstIndex { NSMaxRange($0) > b }, file: file, line: line)
        let before = found[i - 1], after = found[i]
        XCTAssertGreaterThanOrEqual(after.location, b, "the boundary is between words", file: file, line: line)

        show(before.location)
        tv.moveWordRight(nil)
        XCTAssertEqual(tv.selectedRange().location, NSMaxRange(before), "⌥→", file: file, line: line)
        tv.moveWordRight(nil)
        XCTAssertEqual(tv.selectedRange().location, NSMaxRange(after), "⌥→ over the boundary", file: file, line: line)
        tv.moveWordLeft(nil)
        XCTAssertEqual(tv.selectedRange().location, after.location, "⌥←", file: file, line: line)
        tv.moveWordLeft(nil)
        XCTAssertEqual(tv.selectedRange().location, before.location, "⌥← over the boundary", file: file, line: line)
        for word in [before, after] {
            show(word.location)
            try drag(point(word.location + 1), clicks: 2)
            XCTAssertEqual(tv.selectedRange(), word, "double click", file: file, line: line)
            tv.setSelectedRange(NSRange(location: NSMaxRange(word), length: 0))
            tv.deleteWordBackward(nil)
            XCTAssertEqual(tv.string, text.replacingCharacters(in: word, with: ""), "⌥⌫", file: file, line: line)
            tv.insertText(text.substring(with: word), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(tv.string, text as String, file: file, line: line)
        }
    }

    func testDraggingAcrossABoundarySelectsAndCopiesTheText() throws {
        make(Self.words)
        let b = boundaries[3]
        show(b)
        window.display() // the first drawing shows the scroller, which narrows the text and moves the rows
        spin(0.05)
        let y = try point(b).y
        let from = NSPoint(x: 200, y: y + 40), to = NSPoint(x: 300, y: y - 40) // window coordinates: y goes up
        try drag(from)
        let start = tv.selectedRange().location
        try drag(to)
        let end = tv.selectedRange().location
        XCTAssertLessThan(start, b)
        XCTAssertGreaterThan(end, b)
        spin(NSEvent.doubleClickInterval) // the next click is a new one
        try drag(from, [NSPoint(x: 250, y: y + 20), NSPoint(x: 100, y: y), to])
        XCTAssertEqual(tv.selectedRange(), NSRange(location: start, length: end - start))
        XCTAssertEqual(copied(), (Self.words as NSString).substring(with: tv.selectedRange()))
    }

    /// The restored position is checked again a moment later; the tab may be closed by then.
    func testTabClosedRightAfterRestoring() {
        var document: Document? = Document(text: Self.words)
        document!.restoredSelection = NSRange(location: 8000, length: 0)
        document!.restoredScrollY = 2000
        let editor = document!.makeEditorIfNeeded(settings: AppSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        editor.restoreViewState()
        XCTAssertGreaterThan(editor.scrollView.contentView.bounds.minY, 0)
        window.close()
        weak var closed = document
        document = nil
        XCTAssertNil(closed)
        spin(0.1) // used to crash
    }

    /// A click in right-to-left text of a long line finds the same place as in a short line with the same text, and
    /// typing goes there.
    func testRightToLeftTextInALongLine() throws {
        let text = String(repeating: "שלום עולם מה שלומך היום, ", count: 1_000)
        make(text)
        let from = boundaries[2], to = boundaries[3]
        func clicks(at first: Int) throws -> [Int] {
            show(first)
            let top = try XCTUnwrap(tv.caretRect(at: first)).midY
            return try [0, 1, 2].flatMap { row in
                try [60, 170, 280, 390, 500].map { x in
                    try drag(tv.convert(NSPoint(x: CGFloat(x), y: top + CGFloat(row) * 16), to: nil))
                    XCTAssertEqual(tv.selectedRange().length, 0)
                    return tv.selectedRange().location - first
                }
            }
        }
        let long = try clicks(at: from)
        let caret = tv.selectedRange().location
        tv.insertText("א", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(tv.string, (text as NSString).replacingCharacters(in: NSRange(location: caret, length: 0), with: "א"))
        window.close()
        make((text as NSString).substring(with: NSRange(location: from, length: to - from)))
        XCTAssertEqual(boundaries, [])
        XCTAssertEqual(long, try clicks(at: 0))
        XCTAssertGreaterThan(Set(long).count, 10)
    }

    /// Text composed by an input method at a boundary: inserted once, or not at all after Esc.
    func testInputMethodAtABoundary() {
        make(Self.words)
        let b = boundaries[3], none = NSRange(location: NSNotFound, length: 0)
        show(b)
        for marked in ["に", "にほ", "にほん"] {
            tv.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0), replacementRange: none)
            XCTAssertEqual(tv.markedRange(), NSRange(location: b, length: (marked as NSString).length))
        }
        tv.insertText("日本", replacementRange: none)
        XCTAssertFalse(tv.hasMarkedText())
        XCTAssertEqual(tv.string, (Self.words as NSString).replacingCharacters(in: NSRange(location: b, length: 0), with: "日本"))
        tv.deleteBackward(nil)
        tv.deleteBackward(nil)
        tv.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: none)
        tv.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: none)
        XCTAssertFalse(tv.hasMarkedText())
        XCTAssertEqual(tv.string, Self.words)
    }

    /// What VoiceOver reads: nothing is lost or repeated at the boundaries.
    func testAccessibilityReadsTheWholeText() throws {
        make(Self.words + "\nnext")
        XCTAssertEqual(tv.accessibilityNumberOfCharacters(), (tv.string as NSString).length)
        XCTAssertEqual(tv.accessibilityValue() as? String, tv.string)
        let b = boundaries[2], around = NSRange(location: b - 50, length: 100)
        XCTAssertEqual(tv.accessibilityString(for: around), (Self.words as NSString).substring(with: around))
        // Row by row through a boundary.
        show(b)
        var read = "", at = b - 300
        let first = tv.accessibilityRange(forLine: tv.accessibilityLine(for: at))
        at = first.location
        while at < b + 300 {
            let r = tv.accessibilityRange(forLine: tv.accessibilityLine(for: at))
            guard r.length > 0, r.location == at else { return XCTFail("row \(r) does not continue at \(at)") }
            read += tv.accessibilityString(for: r) ?? ""
            at = NSMaxRange(r)
        }
        XCTAssertEqual(read, (Self.words as NSString).substring(with: NSRange(location: first.location, length: at - first.location)))
    }

    // MARK: Whole lines

    func testLineCommandsUseTheRealLine() throws {
        make("first\n" + Self.words + "\nthird", undoByEvent: false)
        let start = 6, end = start + (Self.words as NSString).length, middle = start + 20_000
        show(middle)
        tv.moveToBeginningOfParagraph(nil) // ⌃A
        XCTAssertEqual(tv.selectedRange(), NSRange(location: start, length: 0))
        show(middle)
        tv.moveToEndOfParagraph(nil) // ⌃E
        XCTAssertEqual(tv.selectedRange(), NSRange(location: end, length: 0))
        show(middle)
        tv.moveToBeginningOfParagraphAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: start, length: middle - start))
        show(middle)
        tv.moveToEndOfParagraphAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: middle, length: end - middle))
        show(middle)
        try drag(point(middle), clicks: 3)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: start, length: end + 1 - start), "triple click")
        show(middle)
        undoGroup { tv.deleteToEndOfParagraph(nil) } // ⌃K
        XCTAssertEqual(tv.string, "first\n" + (Self.words as NSString).substring(to: 20_000) + "\nthird")
        doc.undoManager.undo()
        XCTAssertEqual(tv.string, "first\n" + Self.words + "\nthird")
        // Short lines keep the system behavior.
        show(2)
        tv.moveToEndOfParagraph(nil)
        XCTAssertEqual(tv.selectedRange().location, 5)
        try drag(point(2), clicks: 3)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 6))
    }

    /// Typing, deleting and replacing a selection: the caret stays at the edit although boundaries around it move, and
    /// TextKit's paragraphs and rows are those of the text.
    func testCaretAndLayoutAfterRandomEdits() {
        make(Self.words + "\nshort\n" + Self.words)
        show(20_000)
        var random = TestRandom()
        for step in 0..<120 {
            let old = tv.text.copy() as! NSString
            let at = Int.random(in: 0...min(old.length, 60_000), using: &random)
            let length = min([0, 0, 1, 300, 5_000, 15_000].randomElement(using: &random)!, old.length - at)
            let r = NSRange(location: at, length: length)
            let new = ["", "x", "\n", "word ", String(repeating: "long text, ", count: 500)].randomElement(using: &random)!
            if step % 3 == 0 { show(at) }
            tv.setSelectedRange(r)
            if new.isEmpty {
                guard length > 0 else { continue }
                tv.deleteBackward(nil)
            } else {
                tv.insertText(new, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            let note = "step \(step): \(r) -> \(new.count)"
            XCTAssertTrue(tv.string == old.replacingCharacters(in: r, with: new), note)
            XCTAssertEqual(tv.selectedRange(), NSRange(location: at + (new as NSString).length, length: 0), note)
            if step % 4 == 0 { window.display() }
            guard paragraphsMatchTheText(note) else { return }
        }
        let rows = fragments(tv)
        let text = tv.string, fresh = Document(text: text), other = fresh.makeEditorIfNeeded(settings: AppSettings()).textView
        XCTAssertEqual(fragments(other).map(\.length).reduce(0, +), rows.map(\.length).reduce(0, +))
        var bottom: CGFloat = 0
        for row in rows {
            XCTAssertEqual(row.frame.minY, bottom, accuracy: 0.01, "no gaps or overlaps")
            bottom = row.frame.maxY
        }
    }

    private func fragments(_ tv: ZTextView) -> [(start: Int, length: Int, frame: NSRect)] {
        guard let tlm = tv.textLayoutManager, let tcm = tlm.textContentManager else { return [] }
        var out: [(start: Int, length: Int, frame: NSRect)] = []
        tlm.ensureLayout(for: tlm.documentRange)
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { f in
            let start = tcm.offset(from: tcm.documentRange.location, to: f.rangeInElement.location)
            out.append((start, tcm.offset(from: f.rangeInElement.location, to: f.rangeInElement.endLocation), f.layoutFragmentFrame))
            return true
        }
        return out
    }

    private func paragraphsMatchTheText(_ note: String) -> Bool {
        guard let tcm = tv.textLayoutManager?.textContentManager else { return false }
        var starts: [Int] = [], end = 0
        tcm.enumerateTextElements(from: nil, options: []) { element in
            guard let r = element.elementRange, let p = element as? NSTextParagraph else { return true }
            let start = tcm.offset(from: tcm.documentRange.location, to: r.location)
            XCTAssertEqual(start, end, note)
            end = tcm.offset(from: tcm.documentRange.location, to: r.endLocation)
            XCTAssertEqual(p.attributedString.string, self.tv.text.substring(with: NSRange(location: start, length: end - start)), note)
            starts.append(start)
            return true
        }
        let lines = (0..<editor.lineIndex.lineCount).map { editor.lineIndex.start(ofLine: $0) }.filter { $0 < tv.text.length }
        let expected = (lines + boundaries).sorted()
        XCTAssertEqual(end, tv.text.length, note)
        XCTAssertEqual(starts, expected, note)
        return starts == expected
    }

    /// A line that is not long but has a very long character is in pieces, too: the same commands see the whole line.
    func testLineCommandsInALineWithAVeryLongCharacter() throws {
        let line = "alpha " + String(repeating: "क्", count: 1_500) + " omega", text = "first\n" + line + "\nthird"
        make(text, name: "a.swift", undoByEvent: false)
        let start = 6, end = start + (line as NSString).length, caret = start + 2
        XCTAssertGreaterThan(boundaries.count, 3)
        show(caret)
        tv.moveToEndOfParagraph(nil) // ⌃E
        XCTAssertEqual(tv.selectedRange(), NSRange(location: end, length: 0))
        tv.moveToBeginningOfParagraph(nil) // ⌃A
        XCTAssertEqual(tv.selectedRange(), NSRange(location: start, length: 0))
        show(caret)
        tv.moveParagraphForwardAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: caret, length: end - caret))
        show(caret)
        try drag(point(caret), clicks: 3)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: start, length: end + 1 - start), "triple click")
        show(0)
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line).prefix(2), [0, 1])
        XCTAssertEqual(Set(editor.ruler.visibleLines().map(\.line)).count, editor.ruler.visibleLines().count, "one number")
        XCTAssertTrue(paragraphsMatchTheText("in pieces"))
        show(caret)
        XCTAssertTrue(editor.caretLineHasNoColors)
        undoGroup { tv.deleteToEndOfParagraph(nil) } // ⌃K
        XCTAssertEqual(tv.string, "first\nal\nthird")
        XCTAssertFalse(editor.caretLineHasNoColors)
        doc.undoManager.undo()
        XCTAssertEqual(tv.string, text)
        XCTAssertTrue(paragraphsMatchTheText("undone"))
    }

    /// The first screen of such a text and a key typed in it.
    func testTextOfOneVeryLongCharacterIsShown() {
        let text = String(repeating: "क्", count: 200_000), start = ProcessInfo.processInfo.systemUptime
        make(text)
        window.display()
        show(1)
        tv.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        window.display()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 5)
        XCTAssertEqual(tv.text.length, 400_001)
    }

    /// Lines of marks without letters: the first screen, a key, the next pages.
    func testLinesOfMarksAreShown() {
        let line = "x" + String(repeating: "\u{94d}\u{200c}", count: 4_998), start = ProcessInfo.processInfo.systemUptime
        make(Array(repeating: line, count: 30).joined(separator: "\n"))
        window.display()
        show(1)
        tv.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
        window.display()
        for _ in 0..<3 {
            tv.scrollPageDown(nil)
            window.display()
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 5)
        XCTAssertTrue(paragraphsMatchTheText("lines of marks"))
    }

    /// ⌃Y brings back what ⌃K deleted last, not something older.
    func testYankAfterKillingALongLine() {
        let text = "first\n" + Self.words + "\nthird", length = (Self.words as NSString).length
        for toEnd in [true, false] {
            make(text, undoByEvent: false)
            show(0)
            undoGroup { tv.deleteToEndOfParagraph(nil) }
            doc.undoManager.undo()
            XCTAssertEqual(tv.string, text)
            show(6 + 20_000)
            undoGroup { if toEnd { tv.deleteToEndOfParagraph(nil) } else { tv.deleteToBeginningOfParagraph(nil) } }
            XCTAssertEqual(tv.text.length, 12 + (toEnd ? 20_000 : length - 20_000))
            XCTAssertEqual(tv.selectedRange(), NSRange(location: toEnd ? 6 + 20_000 : 6, length: 0))
            undoGroup { tv.yank(nil) }
            XCTAssertTrue(tv.string == text, "to the end: \(toEnd)")
            doc.undoManager.undo()
            doc.undoManager.undo()
            XCTAssertTrue(tv.string == text, "undone, to the end: \(toEnd)")
            window.close()
        }
    }

    /// ⌥⇧↓ and ⌥⇧↑ again and again: from the edge of a long line on to its neighbor, as between short lines.
    func testExtendingTheSelectionByLines() {
        make("a\nfirst\n" + Self.words + "\nthird\n" + Self.words)
        let length = (Self.words as NSString).length, start = 8, end = start + length, middle = start + 20_000
        show(middle)
        for expected in [end, end + 6, end + 7 + length, end + 7 + length] {
            tv.moveParagraphForwardAndModifySelection(nil)
            XCTAssertEqual(tv.selectedRange(), NSRange(location: middle, length: expected - middle))
        }
        show(middle)
        for expected in [start, 2, 0, 0] {
            tv.moveParagraphBackwardAndModifySelection(nil)
            XCTAssertEqual(tv.selectedRange(), NSRange(location: expected, length: middle - expected))
        }
        show(4) // from a short line into the long one
        for expected in [7, end] {
            tv.moveParagraphForwardAndModifySelection(nil)
            XCTAssertEqual(tv.selectedRange(), NSRange(location: 4, length: expected - 4))
        }
    }

    func testLineNumbers() {
        make("first\n" + Self.words + "\nthird\nfourth")
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [0, 1], "one number for the long line")
        show(20_000)
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [], "none in its middle")
        editor.goTo(line: 3)
        XCTAssertEqual(tv.selectedRange().location, 6 + (Self.words as NSString).length + 1, "⌘L")
        XCTAssertEqual(editor.caretPosition().line, 3)
        tv.textLayoutManager?.textViewportLayoutController.layoutViewport()
        XCTAssertEqual(editor.ruler.visibleLines().map(\.line), [2, 3])
    }

    func testWithoutWrapping() throws {
        var s = AppSettings()
        s.wrapLines = false
        let text = String(repeating: Self.words, count: 10 * 1_048_576 / (Self.words as NSString).length)
        make(text, settings: s)
        window.display()
        let rows = editor.ruler.visibleLines()
        XCTAssertEqual(rows.map(\.line), [0])
        XCTAssertGreaterThan(tv.frame.width, 10 * editor.scrollView.contentSize.width, "scrolls sideways")
        var lengths: [Int] = []
        let tlm = try XCTUnwrap(tv.textLayoutManager)
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { f in
            XCTAssertEqual(f.textLineFragments.count, 1)
            lengths.append(f.textLineFragments[0].characterRange.length)
            return lengths.count < 10
        }
        XCTAssertTrue(lengths.allSatisfy { (1_800...2_000).contains($0) }, "\(lengths)")
        s.wrapLines = true
        editor.apply(settings: s)
        window.display()
        XCTAssertTrue(tv.text.isEqual(to: text), "switching does not change the text")
    }

    // MARK: Colors

    private func hasColor(_ location: Int) -> Bool {
        guard let tlm = tv.textLayoutManager, let loc = tlm.location(tlm.documentRange.location, offsetBy: location) else { return false }
        // From `paragraphColors` characters on, colors are a part of the paragraph.
        if let p = tlm.textLayoutFragment(for: loc)?.textElement as? ColoredParagraph, let start = p.elementRange?.location {
            let i = tlm.offset(from: start, to: loc)
            return p.tokens.contains { NSLocationInRange(i, $0.range) }
        }
        var found = false
        tlm.enumerateRenderingAttributes(from: loc, reverse: false) { _, attributes, range in
            found = range.contains(loc) && attributes[.foregroundColor] != nil
            return false
        }
        return found
    }

    /// Colors are applied in a later turn of the run loop, which a slow machine may not reach within one `spin`.
    private func waitForColor(_ location: Int, _ expected: Bool) {
        let deadline = Date().addingTimeInterval(5)
        while hasColor(location) != expected, Date() < deadline { spin() }
    }

    func testSyntaxColorsStopAtTheLimit() {
        let long = "let a = 1; " + String(repeating: "x", count: 9_989)
        XCTAssertEqual(long.count, 10_000)
        make("let b = 2\n" + long + "\n", name: "a.swift")
        let start = 10
        show(0)
        waitForColor(start, true)
        waitForColor(0, true)
        XCTAssertTrue(hasColor(0))
        XCTAssertTrue(hasColor(start), "10 000 characters still have colors")
        tv.insertText("y", replacementRange: NSRange(location: start + 11, length: 0))
        waitForColor(start, false)
        XCTAssertFalse(hasColor(start), "a longer line has none")
        waitForColor(0, true)
        XCTAssertTrue(hasColor(0), "a short line of the same file has")
        tv.insertText("", replacementRange: NSRange(location: start + 11, length: 1))
        waitForColor(start, true)
        XCTAssertTrue(hasColor(start), "colors are back")
    }

    func testNoColorsInALineWithAVeryLongCharacter() {
        let long = "let a = \"" + String(repeating: "क्", count: 1_000) + "\"; let c = 3"
        make("let b = 2\n" + long + "\n", name: "a.swift")
        show(0)
        waitForColor(0, true)
        XCTAssertTrue(hasColor(0))
        XCTAssertFalse(hasColor(10))
        let before = EditorController.recolored
        editor.colorsChanged()
        spin()
        XCTAssertEqual(EditorController.recolored, before)
        tv.insertText("", replacementRange: NSRange(location: 19, length: 1_900))
        XCTAssertEqual(boundaries, [])
        waitForColor(10, true)
        XCTAssertTrue(hasColor(10), "colors are back")
    }

    // MARK: Search, clipboard, replacing

    @MainActor
    func testSearchAndCopyAcrossABoundary() async throws {
        for copies in [2, 50] { // below and above the 2 000 000 characters where the search takes another path
            let text = String(repeating: Self.words, count: copies)
            make(text)
            let b = boundaries[5], needle = (text as NSString).substring(with: NSRange(location: b - 12, length: 24))
            let bar = FindBar(frame: .zero)
            bar.isHidden = false
            bar.editor = editor
            bar.findField.stringValue = needle
            tv.setSelectedRange(NSRange(location: b - 13, length: 0))
            bar.find(forward: true)
            if let task = bar.pendingSearch { await task.value }
            XCTAssertEqual(tv.selectedRange(), NSRange(location: b - 12, length: 24))
            XCTAssertEqual(copied(), needle)
            let search = try TextSearch(pattern: needle, replacement: "", options: SearchOptions())
            let count = text.components(separatedBy: needle).count - 1
            XCTAssertGreaterThan(count, 100)
            XCTAssertEqual(search.tally(in: tv.text, range: nil, selection: tv.selectedRange()).count, count)
            window.close()
        }
    }

    func testPastedBreaksGetTheKindOfTheTab() {
        make(Self.words)
        pasteboard.clearContents()
        pasteboard.setString("a\r\nb\rc", forType: .string)
        tv.setSelectedRange(NSRange(location: boundaries[3], length: 0))
        tv.paste(nil)
        XCTAssertFalse(tv.string.utf16.contains(0x0D))
        XCTAssertEqual(editor.lineIndex.lineCount, 3)
    }

    /// Formatting a 10 MB JSON written as one line replaces the whole text; one undo brings it back.
    func testReplacingOneLineJSONAndUndo() {
        let item = #"{"id":12345,"name":"слово","tags":["a","b"]},"#
        let count = 10 * 1_048_576 / item.utf8.count
        let compact = "[" + String(repeating: item, count: count) + "0]"
        let pretty = "[\n" + String(repeating: "  " + item + "\n", count: count) + "  0\n]"
        make(compact, name: "a.json", undoByEvent: false)
        tv.apply([TextEdit(NSRange(location: 0, length: tv.text.length), pretty)])
        XCTAssertTrue(tv.text.isEqual(to: pretty))
        XCTAssertEqual(editor.lineIndex.lineCount, count + 3)
        XCTAssertEqual(boundaries, [])
        doc.undoManager.undo()
        XCTAssertTrue(tv.text.isEqual(to: compact))
        XCTAssertGreaterThan(boundaries.count, 1_000)
        XCTAssertFalse(doc.undoManager.canUndo)
    }

    /// Plugins are told exactly what was typed, not the whole piece laid out again.
    func testReportedEditIsExact() {
        make(Self.words)
        var edits: [(NSRange, String)] = []
        editor.onTextEdited = { edits.append(($0, $1)) }
        let b = boundaries[3]
        tv.insertText("x", replacementRange: NSRange(location: b - 1, length: 1)) // moves the boundary
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(edits.first?.0, NSRange(location: b - 1, length: 1))
        XCTAssertEqual(edits.first?.1, "x")
    }
}
