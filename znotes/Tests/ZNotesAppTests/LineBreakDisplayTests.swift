import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// How line breaks look: labels of each kind, a selected or found break, the status bar, and converting the whole text.
final class LineBreakDisplayTests: XCTestCase {
    private var doc: Document!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }
    private var window: NSWindow!
    private var kept: [Any] = []

    private func make(_ text: String, _ ending: LineEnding = .lf, settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        window?.close()
        doc = Document(text: text, untitledNumber: 1, lineEnding: ending)
        doc.undoManager.groupsByEvent = false
        editor = doc.makeEditorIfNeeded(settings: settings)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
        kept.append((doc!, window!))
        spin()
    }

    override func tearDown() {
        window?.close()
        kept = []
    }

    private func at(_ location: Int, _ length: Int = 0) -> NSRange { NSRange(location: location, length: length) }
    private func spin(_ seconds: Double = 0.03) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private var plain: AppSettings {
        var s = AppSettings()
        (s.showInvisibles, s.highlightCurrentLine, s.syntaxHighlighting) = (false, false, false)
        return s
    }

    /// The layers of the editor, one pixel per point.
    private func screen() throws -> NSBitmapImageRep {
        spin()
        window.displayIfNeeded()
        let view = editor.scrollView, size = view.bounds.size
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        try XCTUnwrap(view.layer).render(in: context)
        return NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
    }

    /// Points of the row at `location`, right of the text that ends there, that are not as in `other`.
    private func changed(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, at rect: NSRect) -> Int {
        let r = tv.convert(rect, to: editor.scrollView)
        let right = min(Int(r.minX) + 30, a.pixelsWide - 1), y = Int(r.midY)
        return (Int(r.minX) + 1..<right).filter { x in
            guard let p = a.colorAt(x: x, y: y), let q = b.colorAt(x: x, y: y) else { return false }
            return abs(p.redComponent - q.redComponent) + abs(p.greenComponent - q.greenComponent) + abs(p.blueComponent - q.blueComponent) > 0.05
        }.count
    }

    // MARK: Labels

    private func labels() throws -> [String] {
        let manager = try XCTUnwrap(tv.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        return try (0..<tv.lineIndex.lineCount - 1).map { line in
            let place = tv.lineIndex.contentEnd(ofLine: line), rect = try XCTUnwrap(tv.caretRect(at: place))
            let image = try screen(), r = tv.convert(rect, to: editor.scrollView)
            // A label is told by its picture: the same kind gives the same one.
            var bits = ""
            for y in Int(r.minY)..<Int(r.maxY) { for x in Int(r.minX) + 2..<Int(r.minX) + 40 {
                bits += (image.colorAt(x: x, y: y)?.brightnessComponent ?? 1) < 0.97 ? "#" : "."
            } }
            XCTAssertTrue(bits.contains("#"), "line \(line) has a label")
            return bits
        }
    }

    /// AC-12: the label is that of the bytes, whatever the kind for new lines is.
    func testLabelsShowTheBreakOfEachLine() throws {
        var settings = plain
        settings.showInvisibles = true
        settings.fontSize = 20
        make("a\na\r\na\ra\na\r\na\ra", .cr, settings: settings)
        let shown = try labels()
        XCTAssertEqual(shown[0], shown[3])
        XCTAssertEqual(shown[1], shown[4])
        XCTAssertEqual(shown[2], shown[5])
        XCTAssertEqual(Set(shown[0..<3]).count, 3)
        doc.chooseLineEnding(.crlf)
        XCTAssertEqual(try labels(), shown, "the kind for new lines does not touch them")
        tv.apply([TextEdit(at(1, 1), "\r\n")], literal: true)
        XCTAssertEqual(try labels()[0], shown[1])
    }

    // MARK: A selected and a found break (FR-20, FR-26)

    func testSelectedBreakIsVisible() throws {
        for wrap in [true, false] {
            var settings = plain
            settings.wrapLines = wrap
            for (text, selection) in [("ab\ncd", at(2, 1)), ("ab\rcd", at(2, 1)), ("ab\r\ncd", at(2, 2)),
                                      ("ab\r\ncd", at(2, 1)), ("ab\r\ncd", at(3, 1)), ("\r\n\r\n", at(2, 1))] {
                make(text, settings: settings)
                let note = "\(text.debugDescription) \(selection) wrap \(wrap)"
                tv.selectExactly(at(tv.text.length))
                let before = try screen()
                tv.selectExactly(selection)
                XCTAssertEqual(tv.selectedRange(), selection, note)
                let line = tv.lineIndex.line(at: selection.location)
                let rect = try XCTUnwrap(tv.caretRect(at: tv.lineIndex.contentEnd(ofLine: line)))
                XCTAssertGreaterThan(changed(before, try screen(), at: rect), 2, note)
            }
        }
    }

    func testFoundBreakIsVisible() throws {
        for wrap in [true, false] {
            var settings = plain
            settings.wrapLines = wrap
            for (text, pattern) in [("ab\ncd", #"\n"#), ("ab\rcd", #"\r"#), ("ab\r\ncd", #"\r\n"#), ("ab\r\ncd", #"\r"#),
                                    ("ab\r\ncd", #"\n"#), (String(repeating: "word ", count: 40) + "\ncd", #"\n"#)] {
                make(text, settings: settings)
                if !wrap { tv.scroll(NSPoint(x: tv.frame.width, y: 0)) }
                let before = try screen()
                editor.searchHighlight = try TextSearch(pattern: pattern, replacement: "", options: SearchOptions(caseSensitive: true, wholeWord: false, regex: true))
                spin(0.2)
                let rect = try XCTUnwrap(tv.caretRect(at: tv.lineIndex.contentEnd(ofLine: 0)))
                XCTAssertGreaterThan(changed(before, try screen(), at: rect), 2, "\(text.suffix(8).debugDescription) \(pattern) wrap \(wrap)")
            }
        }
    }

    // MARK: Status bar

    /// AC-3, AC-26.
    func testStatusBarTellsTheKindForNewLinesAndWhatTheTextHas() {
        let bar = StatusBarView(frame: NSRect(x: 0, y: 0, width: 900, height: 24))
        func shown() -> (String, String) { bar.update(line: 1, column: 1, selected: 0, document: doc); return (bar.lineEndingButton.title, bar.lineEndingButton.toolTip ?? "") }
        make("a\r\nb\r\nc\r\nd\ne", .crlf)
        XCTAssertEqual(shown().0, "CRLF*")
        XCTAssertTrue(shown().1.contains("CRLF — 3") && shown().1.contains("LF — 1"), shown().1)
        doc.chooseLineEnding(.cr)
        XCTAssertEqual(shown().0, "CR*")
        XCTAssertFalse(doc.isDirty)
        make("a\r\nb", .crlf)
        XCTAssertEqual(shown().0, "CRLF")
        doc.chooseLineEnding(.lf)
        XCTAssertEqual(shown().0, "LF*")
        XCTAssertTrue(shown().1.contains(": LF.") && shown().1.contains(": CRLF — 1."), shown().1)
        doc.undoManager.groupsByEvent = true
        tv.insertText("x", replacementRange: at(1, 2))
        XCTAssertEqual(shown().0, "LF", "no other break is left")
        make("a", .cr)
        XCTAssertEqual(shown().0, "CR")
    }

    // MARK: Converting the whole text

    @MainActor
    private func convert(_ ending: LineEnding) async {
        doc.undoManager.beginUndoGrouping()
        await editor.convertLineEndings(to: ending)?.value
        doc.undoManager.endUndoGrouping()
    }

    /// AC-6.
    @MainActor
    func testConvertWholeTextAndUndo() async {
        let original = "a\r\nb\nc\rd\r\n"
        for ending in LineEnding.allCases {
            make(original, .crlf)
            tv.setSelectedRange(at(6, 1)) // "\r" after "c"
            await convert(ending)
            let br = ending.sequence
            XCTAssertEqual((tv.text as String).debugDescription, "a\(br)b\(br)c\(br)d\(br)".debugDescription)
            XCTAssertFalse(tv.lineIndex.hasBreaks(otherThan: ending))
            XCTAssertEqual(tv.selectedRange(), at(3 + 2 * br.utf16.count, br.utf16.count), "the same break is selected")
            XCTAssertEqual(doc.lineEnding, ending)
            XCTAssertTrue(doc.isDirty)
            doc.undoManager.undo()
            XCTAssertEqual((tv.text as String).debugDescription, original.debugDescription)
            XCTAssertEqual(doc.lineEnding, ending, "the kind for new lines is not a part of the text")
            XCTAssertTrue(tv.lineIndex.hasBreaks(otherThan: ending), "the star is back")
            doc.undoManager.redo()
            XCTAssertFalse(tv.lineIndex.hasBreaks(otherThan: ending))
        }
    }

    @MainActor
    func testConvertingATextOfThatKindChangesNothing() async {
        make("a\r\nb", .lf)
        await convert(.crlf)
        XCTAssertEqual(doc.lineEnding, .crlf)
        XCTAssertFalse(doc.isDirty)
        make("a", .lf)
        await convert(.cr)
        XCTAssertEqual(doc.lineEnding, .cr)
        XCTAssertFalse(doc.isDirty)
    }

    /// NFR-3: all or nothing, cancelled by the user or by an edit. How long the window waits with 50 MB is measured in
    /// the release app: `scripts/bench-typing.sh --breaks`.
    @MainActor
    func testConvertingABigTextIsAllOrNothing() async throws {
        let line = "Пример строки для большого файла, plain text 1234567890\n"
        let big = String(repeating: line, count: 10 * 1_048_576 / line.utf8.count)
        make(big, .lf)
        let runner = TextCommandRunner(document: doc, report: { _, _ in })
        let cancelled = editor.convertLineEndings(to: .crlf, runner: runner)
        try await Task.sleep(for: .milliseconds(5))
        runner.cancel()
        await cancelled?.value
        XCTAssertFalse(tv.lineIndex.hasBreaks(otherThan: .lf), "nothing changed")
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(doc.lineEnding, .lf)

        doc.undoManager.beginUndoGrouping()
        let overtaken = editor.convertLineEndings(to: .crlf, runner: runner)
        tv.insertText("x", replacementRange: at(0))
        await overtaken?.value
        doc.undoManager.endUndoGrouping()
        XCTAssertFalse(tv.lineIndex.hasBreaks(otherThan: .lf), "the text it was made from is not there any more")
        XCTAssertEqual(doc.lineEnding, .lf)

        let first = editor.convertLineEndings(to: .crlf, runner: runner)
        editor.convertLineEndings(to: .lf, runner: runner)
        await first?.value
        XCTAssertFalse(tv.lineIndex.hasBreaks(otherThan: .lf), "the last command wins, even with nothing to convert")
        XCTAssertEqual(doc.lineEnding, .lf)

        await convert(.crlf)
        XCTAssertFalse(tv.lineIndex.hasBreaks(otherThan: .crlf))
        XCTAssertEqual(tv.text.length, (big as NSString).length + tv.lineIndex.lineCount)
    }
}
