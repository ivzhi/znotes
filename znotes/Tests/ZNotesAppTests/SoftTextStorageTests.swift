import AppKit
import CSoftText
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The table of paragraph boundaries inside very long lines, checked against plain strings.
final class SoftTextStorageTests: XCTestCase {
    private func storage(_ text: String) -> ZSoftTextStorage {
        let s = ZSoftTextStorage()
        s.replaceCharacters(in: NSRange(location: 0, length: 0), with: text)
        return s
    }

    private func raw(_ s: ZSoftTextStorage) -> NSString { s.rawText as! NSString }

    /// Boundaries ascend, start a composed character, exist only in long lines and leave no piece over 4 000 characters.
    private func check(_ s: ZSoftTextStorage, _ note: String, lines: LineIndex? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let text = raw(s).copy() as! NSString
        let bounds = s.boundaries.map(\.intValue)
        for (a, b) in zip(bounds, bounds.dropFirst()) where a >= b {
            return XCTFail("\(note): not ascending \(a) \(b)", file: file, line: line)
        }
        let index = lines ?? LineIndex(text)
        var i = 0
        for l in 0..<index.lineCount {
            let r = index.contentRange(ofLine: l)
            var from = r.location
            while i < bounds.count, bounds[i] <= NSMaxRange(r) {
                let b = bounds[i]
                guard r.length > ZSoftLongLine else {
                    return XCTFail("\(note): boundary \(b) in a line of \(r.length)", file: file, line: line)
                }
                guard b > r.location else { return XCTFail("\(note): boundary at a line start", file: file, line: line) }
                XCTAssertEqual(text.rangeOfComposedCharacterSequence(at: b).location, b, "\(note): cuts a character", file: file, line: line)
                XCTAssertLessThanOrEqual(b - from, ZSoftMaxPiece, "\(note): long piece", file: file, line: line)
                from = b
                i += 1
            }
            if r.length > ZSoftLongLine {
                XCTAssertLessThanOrEqual(NSMaxRange(r) + 1 - from, ZSoftMaxPiece + 1, "\(note): long last piece", file: file, line: line)
            }
        }
        XCTAssertEqual(i, bounds.count, "\(note): boundaries past the end", file: file, line: line)
    }

    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (state >> 33) ^ (state << 31)
        }
    }

    private static let alphabet = ["a", "b", "word", " ", ", ", ".", "_", "\"", "ж", "слово ", "😀", "👨‍👩‍👧", "🇷🇺", "e\u{301}", "\u{301}",
                                   "漢字", "。", "\u{2028}", "\u{2029}", "\u{85}", "\t", "עברית", "\u{200d}"]

    private static func text(_ length: Int, newlines: Int, _ rng: inout Random) -> String {
        var out = ""
        var n = 0
        while n < length {
            let piece = newlines > 0 && Int.random(in: 0..<newlines, using: &rng) == 0 ? "\n" : alphabet.randomElement(using: &rng)!
            out += piece
            n += piece.utf16.count
        }
        return out
    }

    // MARK: Random edits

    /// ⌘Z and an edit scroll to the selection, and for that AppKit lays out a very long line: most of the time of the test
    /// below went there. It is about the text and the boundaries, so this one view does not scroll. `ZTextView` is final and
    /// its `scrollRangeToVisible` is called directly: what is replaced is the method of AppKit that it ends in, in a
    /// subclass made at run time. If AppKit renames that method, the test only gets slow again.
    private static func stopScrolling(_ view: NSTextView) {
        let name = "ZNotesTestsViewThatDoesNotScroll"
        var made: AnyClass? = NSClassFromString(name)
        if made == nil, let subclass = objc_allocateClassPair(type(of: view), name, 0) {
            let nothing: @convention(block) (AnyObject, NSRange, Bool) -> Void = { _, _, _ in }
            class_addMethod(subclass, NSSelectorFromString("_scrollRangeToVisible:forceCenter:"), imp_implementationWithBlock(nothing), "v@:{_NSRange=QQ}B")
            objc_registerClassPair(subclass)
            made = subclass
        }
        object_setClass(view, made!)
    }

    /// The same edits go to the editor (with undo) and to a plain string.
    func testRandomEditsMatchPlainString() {
        for seed in 1...3 as ClosedRange<UInt64> {
            var rng = Random(state: seed)
            let doc = Document(text: Self.text(30_000, newlines: 0, &rng) + "\nshort\n" + Self.text(9_000, newlines: 0, &rng))
            doc.undoManager.groupsByEvent = false
            let tv = doc.makeEditorIfNeeded(settings: AppSettings()).textView
            Self.stopScrolling(tv)
            let storage = tv.textStorage as! ZSoftTextStorage
            let model = NSMutableString(string: tv.string)
            var history: [NSString] = []
            for step in 0..<220 {
                let length = model.length
                let note = "seed \(seed), step \(step)"
                func near(_ p: Int) -> Int { max(0, min(length, p + Int.random(in: -3...3, using: &rng))) }
                var at = Int.random(in: 0...length, using: &rng)
                if step % 3 == 0, let b = storage.boundaries.randomElement(using: &rng) { at = near(b.intValue) }
                var count = 0
                var insert = ""
                switch Int.random(in: 0..<14, using: &rng) {
                case 0...4: insert = Self.text(1, newlines: 30, &rng)
                case 5, 6: count = min(1, length - at)
                case 7: insert = "\n" // splits a line
                case 8: // joins two lines
                    let r = model.range(of: "\n", options: [], range: NSRange(location: at, length: length - at))
                    if r.location != NSNotFound { at = r.location; count = 1 }
                case 9: insert = Self.text(Int.random(in: 1...6_000, using: &rng), newlines: 0, &rng)
                case 10: insert = Self.text(Int.random(in: 1...6_000, using: &rng), newlines: 300, &rng)
                case 11: count = min(length - at, Int.random(in: 0...8_000, using: &rng))
                case 12:
                    count = min(length - at, Int.random(in: 0...300, using: &rng))
                    insert = Self.text(300, newlines: 200, &rng)
                default:
                    if !history.isEmpty {
                        doc.undoManager.undo()
                        model.setString(history.removeLast() as String)
                        XCTAssertTrue(raw(storage).isEqual(model), note)
                        check(storage, note + " undo")
                        if step % 2 == 0 {
                            let undone = model.copy() as! NSString
                            doc.undoManager.redo()
                            check(storage, note + " redo")
                            history.append(undone)
                            model.setString(tv.string)
                        }
                    }
                    continue
                }
                if step == 110 { insert = String(repeating: Self.text(20_000, newlines: 0, &rng), count: 50) }
                let r = NSRange(location: at, length: count)
                if count == 0, insert.isEmpty { continue }
                history.append(model.copy() as! NSString)
                tv.apply([TextEdit(r, insert)])
                model.replaceCharacters(in: r, with: insert)
                XCTAssertTrue(raw(storage).isEqual(model), note)
                let lines = LineIndex(model)
                XCTAssertTrue(tv.lineIndex.starts == lines.starts, note)
                check(storage, note, lines: lines)
                if step == 111 { doc.undoManager.undo(); doc.undoManager.undo(); history.removeLast(); model.setString(history.removeLast() as String); check(storage, note) }
            }
        }
    }

    func testCrossingTheLimitBothWays() {
        let s = storage("first\n" + String(repeating: "abcd ", count: 2_000) + "\nlast")
        XCTAssertEqual(s.boundaries.count, 0, "10 000 characters are not a long line yet")
        s.replaceCharacters(in: NSRange(location: 50, length: 0), with: "x")
        XCTAssertGreaterThan(s.boundaries.count, 3)
        check(s, "over")
        s.replaceCharacters(in: NSRange(location: 9_000, length: 1), with: "")
        XCTAssertEqual(s.boundaries.count, 0)
        // Exactly the limit is left, and the edit is at an end of the line: its other end is as far as it can be.
        for cut in [6, 6 + 10_000] {
            let s = storage("first\n" + String(repeating: "abcd ", count: 2_000) + "x\nlast")
            XCTAssertGreaterThan(s.boundaries.count, 3)
            s.replaceCharacters(in: NSRange(location: cut, length: 1), with: "")
            XCTAssertEqual(s.boundaries.count, 0, "cut at \(cut)")
            s.replaceCharacters(in: NSRange(location: cut, length: 0), with: "x")
            XCTAssertGreaterThan(s.boundaries.count, 3, "typed at \(cut)")
            check(s, "typed at \(cut)")
        }
    }

    func testTypingKeepsOtherBoundariesInPlace() {
        let s = storage(String(repeating: "word ", count: 20_000))
        let before = s.boundaries.map(\.intValue)
        for i in 0..<500 { s.replaceCharacters(in: NSRange(location: 50_100 + i, length: 0), with: "x") }
        let after = s.boundaries.map(\.intValue)
        XCTAssertEqual(before.filter { $0 <= 50_000 }, after.filter { $0 <= 50_000 })
        XCTAssertEqual(before.filter { $0 > 53_000 }.map { $0 + 500 }, after.filter { $0 > 53_500 })
        check(s, "typed")
    }

    // MARK: String methods

    /// Without long lines paragraphs are those of a plain string.
    func testParagraphsOfShortLinesMatchNSString() {
        for text in ["", "a", "\n", "a\n", "\n\na\nbc\n\n", "one\ntwo\nthree"] {
            let s = object(storage(text)), plain = text as NSString
            for loc in 0...plain.length {
                for len in 0...(plain.length - loc) {
                    let r = NSRange(location: loc, length: len)
                    XCTAssertEqual(s.paragraphRange(for: r), plain.paragraphRange(for: r), "\(text.debugDescription) \(r)")
                    for options in [NSString.EnumerationOptions.byParagraphs, .byLines, .byWords, .byComposedCharacterSequences] {
                        for reverse in [false, true] {
                            var a: [String] = [], b: [String] = []
                            // The space around a word counts as its own only within the paragraph.
                            let words = options == .byWords
                            let o = reverse ? options.union(.reverse) : options
                            s.enumerateSubstrings(in: r, options: o) { t, x, y, _ in a.append("\(t ?? "nil") \(x) \(words ? x : y)") }
                            plain.enumerateSubstrings(in: r, options: o) { t, x, y, _ in b.append("\(t ?? "nil") \(x) \(words ? x : y)") }
                            XCTAssertEqual(a, b, "\(text.debugDescription) \(r) \(o.rawValue)")
                        }
                    }
                }
            }
        }
    }

    /// Every way to ask for paragraphs of a long line gives the same pieces.
    func testPiecesAreTheSameInEveryMethod() {
        var rng = Random(state: 9)
        let s = storage("a\n" + Self.text(60_000, newlines: 0, &rng) + "\nb\n")
        let string = object(s)
        var byRange: [NSRange] = [], byParagraphs: [NSRange] = [], reversed: [NSRange] = []
        var pos = 0
        while pos < string.length {
            let r = string.paragraphRange(for: NSRange(location: pos, length: 0))
            byRange.append(r)
            pos = NSMaxRange(r)
        }
        let all = NSRange(location: 0, length: string.length)
        string.enumerateSubstrings(in: all, options: [.byParagraphs, .substringNotRequired]) { _, _, r, _ in byParagraphs.append(r) }
        string.enumerateSubstrings(in: all, options: [.byParagraphs, .reverse]) { _, _, r, _ in reversed.append(r) }
        XCTAssertEqual(byRange, byParagraphs)
        XCTAssertEqual(byRange, reversed.reversed())
        XCTAssertGreaterThan(byRange.count, 15)
        XCTAssertEqual(string.lineRange(for: NSRange(location: 0, length: string.length)), all)
    }

    private func object(_ s: ZSoftTextStorage) -> NSString { s.softString }

    // MARK: TextKit

    /// Fails when a new macOS looks for paragraph ends some other way: the window would freeze again.
    func testTextKitGetsLongLineInPieces() {
        let content = NSTextContentStorage()
        content.textStorage = storage(String(repeating: "0123456789", count: 10_000))
        var lengths: [Int] = []
        content.enumerateTextElements(from: nil, options: []) { element in
            if let p = element as? NSTextParagraph { lengths.append(p.attributedString.length) }
            return true
        }
        XCTAssertGreaterThanOrEqual(lengths.count, 40)
        XCTAssertLessThanOrEqual(lengths.max() ?? .max, 4_000)
        XCTAssertEqual(lengths.reduce(0, +), 100_000)
    }

    func testMissingFontsAreSubstituted() {
        let s = storage("a漢😀")
        s.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), range: NSRange(location: 0, length: 4))
        XCTAssertEqual((s.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)?.fontName, ".AppleColorEmojiUI")
    }

    /// Attributes after random edits are the same as in NSMutableAttributedString.
    func testAttributesMatchTheSystemOnes() {
        var random = SystemRandomNumberGenerator()
        let key = NSAttributedString.Key("k"), other = NSAttributedString.Key("o")
        for _ in 0..<20 {
            let mine = ZSoftTextStorage(), model = NSMutableAttributedString()
            for step in 0..<150 {
                let a = Int.random(in: 0...mine.length, using: &random), b = Int.random(in: 0...mine.length, using: &random)
                let r = NSRange(location: min(a, b), length: min(abs(a - b), 12))
                let value = Int.random(in: 0..<3, using: &random)
                let text = String(repeating: "ab\n", count: Int.random(in: 0...3, using: &random))
                let op = Int.random(in: 0..<7, using: &random)
                for s in [mine, model] as [NSMutableAttributedString] {
                    switch op {
                    case 0, 1: s.replaceCharacters(in: r, with: text)
                    case 2:
                        let new = NSMutableAttributedString(string: text + "xy", attributes: [key: value])
                        new.addAttribute(other, value: 1, range: NSRange(location: 1, length: 1))
                        s.replaceCharacters(in: r, with: new)
                    case 3: s.setAttributes([key: value], range: r)
                    case 4: s.addAttributes([other: value], range: r)
                    case 5: s.addAttribute(key, value: value, range: r)
                    default: s.removeAttribute(other, range: r)
                    }
                }
                XCTAssertEqual(mine.string, model.string)
                var at = 0
                while at < model.length {
                    var m = NSRange(), n = NSRange()
                    let expected = model.attributes(at: at, longestEffectiveRange: &m, in: NSRange(location: 0, length: model.length))
                    // Attributes of our own only: fonts are added by the system's fixing.
                    let got = mine.attributes(at: at, longestEffectiveRange: &n, in: NSRange(location: 0, length: mine.length))
                    guard got[key] as? Int == expected[key] as? Int, got[other] as? Int == expected[other] as? Int, m == n else {
                        return XCTFail("step \(step), operation \(op) in \(r), at \(at): \(got) \(n), expected \(expected) \(m)")
                    }
                    at = NSMaxRange(m)
                }
                let part = mine.attributedSubstring(from: NSRange(location: 0, length: mine.length))
                XCTAssertEqual(part.string, model.string)
                if part.length > 0 { XCTAssertEqual(part.attribute(key, at: part.length - 1, effectiveRange: nil) as? Int, model.attribute(key, at: part.length - 1, effectiveRange: nil) as? Int) }
            }
        }
    }
}

private extension ZSoftTextStorage {
    /// `string` as an object: Swift would copy it into a `String`.
    var softString: NSString { value(forKey: "string") as! NSString }
}
