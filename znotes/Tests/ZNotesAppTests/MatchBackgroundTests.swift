import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Backgrounds of the find bar's matches in the real editor: drawn by the layout fragments.
final class MatchBackgroundTests: XCTestCase {
    private var doc: Document!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }
    private var window: NSWindow!

    private func make(_ text: String, name: String? = "a.js", settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        doc = Document(text: text, fileURL: name.map { URL(fileURLWithPath: "/tmp/\($0)") }, untitledNumber: name == nil ? 1 : nil)
        editor = doc.makeEditorIfNeeded(settings: settings)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
        spin()
    }

    override func tearDown() {
        window?.close()
        super.tearDown()
    }

    /// Only lets time pass, as in the app: nothing here asks the window to draw.
    private func spin(_ seconds: Double = 0.03) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func spin(until timeout: Double, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { spin(0.01) }
    }

    private func type(_ s: String, at location: Int, replacing length: Int = 0) {
        tv.insertText(s, replacementRange: NSRange(location: location, length: length))
    }

    private func find(_ pattern: String, regex: Bool = false) throws {
        editor.searchHighlight = try TextSearch(pattern: pattern, replacement: "", options: SearchOptions(caseSensitive: true, wholeWord: false, regex: regex))
    }

    // MARK: Pixels

    /// What the last drawing of the fragments for the window showed. (`screen` draws them itself: it checks the
    /// places of the backgrounds, not that somebody asked for drawing.)
    private func drawn(_ range: NSRange) -> [Int] {
        guard let tlm = tv.textLayoutManager else { return [] }
        var out: [Int] = []
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: []) { fragment in
            guard let f = fragment as? InvisiblesLayoutFragment, let place = f.characterRange else { return true }
            for m in f.shownMatches ?? [] { out += (place.location + m.location)..<(place.location + NSMaxRange(m)) }
            return place.location < NSMaxRange(range)
        }
        return out.filter { NSLocationInRange($0, range) && tv.text.character(at: $0) != 0x0A }
    }

    /// Where the matches of the last drawing start, those of line breaks too.
    private func drawnStarts() -> [Int] {
        guard let tlm = tv.textLayoutManager else { return [] }
        var out: [Int] = []
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: []) { fragment in
            if let f = fragment as? InvisiblesLayoutFragment, let place = f.characterRange {
                out += (f.shownMatches ?? []).map { place.location + $0.location }
            }
            return true
        }
        return out
    }

    /// The layers of the editor as a picture.
    private func screen() throws -> NSBitmapImageRep {
        let view = editor.scrollView, size = view.bounds.size
        let layer = try XCTUnwrap(view.layer)
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        layer.render(in: context)
        return NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
    }

    /// Characters of `range` that have the yellow background of a match.
    /// What the next frame would show if it came right now, before the end of this turn of the run loop.
    private func drawnNow() throws -> [Int] {
        let context = try XCTUnwrap(CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let tlm = try XCTUnwrap(tv.textLayoutManager)
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { fragment in
            fragment.draw(at: .zero, in: context)
            return true
        }
        return drawn(all)
    }

    private func marked(_ range: NSRange, file: StaticString = #filePath, line: UInt = #line) throws -> [Int] {
        // The window draws in its own time: macOS 15 may need one more turn of the run loop after it was asked to.
        spin(until: 5) { self.drawn(range) == found(range) }
        let drawn = drawn(range), image = try screen()
        let marked = try (range.location..<NSMaxRange(range)).filter { i in
            let r = try XCTUnwrap(tv.caretRect(at: i))
            let p = tv.convert(NSPoint(x: r.minX + 3, y: r.minY + 2), to: editor.scrollView)
            let c = try XCTUnwrap(image.colorAt(x: Int(p.x), y: Int(p.y)), "\(i) is on the screen")
            return tv.text.character(at: i) != 0x0A && c.blueComponent < c.redComponent - 0.15 && c.blueComponent < c.greenComponent - 0.1
        }
        XCTAssertEqual(drawn, marked, "the window was drawn again", file: file, line: line)
        return marked
    }

    /// Characters of `range` that the window must show as matches.
    private func found(_ range: NSRange) -> [Int] {
        let matches = editor.searchHighlight?.matches(in: tv.text, range: all, limit: 5_000) ?? []
        return matches.flatMap { $0.location..<NSMaxRange($0) }.filter { NSLocationInRange($0, range) && tv.text.character(at: $0) != 0x0A }
    }

    private func places(of s: String) -> [Int] {
        var out: [Int] = []
        var r = tv.text.range(of: s)
        while r.location != NSNotFound {
            out += Array(r.location..<NSMaxRange(r))
            r = tv.text.range(of: s, options: [], range: NSRange(location: NSMaxRange(r), length: tv.text.length - NSMaxRange(r)))
        }
        return out
    }

    private var all: NSRange { NSRange(location: 0, length: tv.text.length) }

    // MARK: Matches

    func testMatchOnTwoRowsAndTwoParagraphs() throws {
        make(String(repeating: "abc ", count: 40) + "\nend\nnext", name: "a.txt")
        // A match longer than a row.
        try find(String(repeating: "abc ", count: 30))
        spin()
        XCTAssertEqual(try marked(NSRange(location: 0, length: 160)), Array(0..<120))
        let first = try XCTUnwrap(tv.caretRect(at: 0)), last = try XCTUnwrap(tv.caretRect(at: 119))
        XCTAssertGreaterThan(last.minY, first.minY, "on different rows")
        // And one across a line break.
        try find("nd\\nne", regex: true)
        spin()
        let start = tv.text.range(of: "end").location
        XCTAssertEqual(try marked(NSRange(location: start, length: 3)), [start + 1, start + 2])
        XCTAssertEqual(try marked(NSRange(location: start + 4, length: 4)), [start + 4, start + 5])
        XCTAssertEqual(try marked(NSRange(location: 0, length: 160)), [], "the old ones are gone")
    }

    /// Before the matches are found again (in the next turn of the run loop) they already are in their new places.
    func testMatchesMoveWithAnEdit() throws {
        make("x match one match\nmatch two\nother match", name: "a.txt")
        try find("match")
        spin()
        XCTAssertEqual(try marked(all), places(of: "match"))
        type("12345", at: 0)
        XCTAssertEqual(try drawnNow(), places(of: "match"), "after an insertion")
        type("", at: 0, replacing: 6)
        XCTAssertEqual(try drawnNow(), places(of: "match"), "after a deletion")
        type("\n", at: 1)
        XCTAssertFalse(try drawnNow().contains(0), "an edit inside takes the background of its match")
        spin()
        XCTAssertEqual(try marked(all), places(of: "match"))
        type("mat", at: tv.text.length)
        type("ch", at: tv.text.length)
        spin()
        XCTAssertEqual(try marked(all), places(of: "match"), "a new match")
    }

    func testMatchesDisappearWithTheQueryAndTheBar() throws {
        make("one two\ntwo one", name: "a.txt")
        let bar = FindBar(frame: NSRect(x: 0, y: 0, width: 600, height: 60))
        bar.editor = editor
        bar.show(replace: false)
        bar.findField.stringValue = "one"
        bar.refresh()
        spin(until: 5) { bar.statusText.contains("2") }
        spin()
        XCTAssertEqual(try marked(all), places(of: "one"))
        bar.findField.stringValue = "two"
        bar.refresh()
        spin()
        spin()
        XCTAssertEqual(try marked(all), places(of: "two"))
        bar.close(nil)
        spin()
        XCTAssertEqual(try marked(all), [])
    }

    /// AC-19 (FR-26): a match of nothing but the CR of a CRLF, or a LF, is seen at the end of its line with invisibles
    /// off, and a jump selects exactly it.
    func testMatchesOfLineBreaks() throws {
        make("one\r\ntwo\r\n\r\nend", name: "a.txt")
        XCTAssertFalse(editor.invisiblesShown)
        let bar = FindBar(frame: NSRect(x: 0, y: 0, width: 600, height: 60))
        bar.editor = editor
        bar.show(replace: false)
        bar.specialsBox.state = .on
        bar.findField.stringValue = "\\r"
        bar.refresh()
        spin(until: 5) { bar.statusText.contains("3") }
        spin()
        XCTAssertEqual(try marked(all), [3, 8, 10])
        bar.find(forward: true)
        spin(until: 5) { self.tv.selectedRange() == NSRange(location: 3, length: 1) }
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 3, length: 1))
        bar.find(forward: true)
        spin(until: 5) { self.tv.selectedRange() == NSRange(location: 8, length: 1) }
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 8, length: 1))
        // A LF has its place too; `marked` leaves LF out, so ask what was drawn.
        bar.findField.stringValue = "\\n"
        bar.refresh()
        // The bar searches in the next turn of the run loop, the editor marks in one after it, and the window draws in its own time.
        spin(until: 5) { self.drawnStarts() == [4, 9, 11] }
        XCTAssertEqual(drawnStarts(), [4, 9, 11])
    }

    /// Characters of several UTF-16 units have the background from edge to edge, painted once, and their neighbors do not.
    func testMatchesOfComposedCharacters() throws {
        for query in ["😀", "❤️", "b😀c", "👨‍👩‍👧", "🇫🇷", "и\u{306}", "xи\u{306}y", "e\u{301}\u{323}"] {
            make("ab \(query) cd", name: "a.txt")
            try find(query)
            let match = NSRange(location: 3, length: (query as NSString).length)
            spin(until: 5) { self.drawn(match) == found(match) }
            let start = try XCTUnwrap(tv.caretRect(at: 3)).minX - tv.textContainerOrigin.x
            let end = try XCTUnwrap(tv.caretRect(at: 3 + (query as NSString).length)).minX - tv.textContainerOrigin.x
            XCTAssertGreaterThan(end, start + 5)
            // Only the background: the picture of an emoji covers most of it.
            let tlm = try XCTUnwrap(tv.textLayoutManager)
            let fragment = try XCTUnwrap(tlm.textLayoutFragment(for: tlm.documentRange.location) as? InvisiblesLayoutFragment)
            let context = try XCTUnwrap(CGContext(data: nil, width: 200, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            fragment.drawMatches(at: fragment.layoutFragmentFrame.origin, in: context)
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            func opacity(_ x: CGFloat) throws -> CGFloat { try XCTUnwrap(image.colorAt(x: Int(x), y: 5)).alphaComponent }
            let once = Theme.searchMatch.cgColor.alpha
            for x in stride(from: start + 1.5, to: end - 1.5, by: 1) {
                XCTAssertEqual(try opacity(x), once, accuracy: 0.02, "\(query) at \(x - start)")
            }
            XCTAssertEqual(try opacity(start - 3), 0, "before \(query)")
            XCTAssertEqual(try opacity(end + 3), 0, "after \(query)")
            window.close()
        }
    }

    /// Matches in a line with colors in the paragraph and in the pieces of a very long one.
    func testMatchesInLongLines() throws {
        for count in [500, 5_000] {
            make(String(repeating: "a(b) ", count: count), name: "a.js")
            try find("(b")
            spin()
            let visible = NSRange(location: 0, length: 300)
            XCTAssertEqual(try marked(visible), places(of: "(b").filter { $0 < 300 })
            window.close()
        }
    }

    func testMatchesAfterScrolling() throws {
        make(String(repeating: "some match here\n", count: 3_000), name: "a.txt")
        try find("match")
        for at in [2_000, 100, 2_900] {
            let line = editor.lineIndex.contentRange(ofLine: at)
            tv.setSelectedRange(NSRange(location: line.location, length: 0))
            tv.scrollRangeToVisible(line)
            spin()
            spin()
            XCTAssertEqual(try marked(line), Array(line.location + 5..<line.location + 10), "line \(at)")
        }
    }
}
