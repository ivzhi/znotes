import AppKit
import CSoftText
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The editor over a text with mixed line breaks. Files still open with LF only; the breaks are put in directly.
final class LineEndingEditorTests: XCTestCase {
    private var documents: [Document] = []

    private func editor(_ text: String) -> ZTextView {
        _ = NSApplication.shared
        let document = Document(text: text)
        documents.append(document)
        return document.makeEditorIfNeeded(settings: AppSettings()).textView
    }

    /// Where the lines of `s` end.
    private func lineEnds(_ s: NSString) -> [Int] {
        var out: [Int] = []
        for i in 0..<s.length {
            let c = s.character(at: i)
            if c == 10 || (c == 13 && !(i + 1 < s.length && s.character(at: i + 1) == 10)) { out.append(i + 1) }
        }
        if out.last != s.length { out.append(s.length) }
        return out
    }

    private func paragraphEnds(_ tv: ZTextView) -> [Int] {
        let content = tv.textLayoutManager!.textContentManager as! NSTextContentStorage
        var out: [Int] = []
        content.enumerateTextElements(from: nil, options: []) { element in
            out.append(content.offset(from: content.documentRange.location, to: element.elementRange!.endLocation))
            return true
        }
        return out
    }

    private func check(_ tv: ZTextView, _ model: NSString, _ note: @autoclosure () -> String) -> Bool {
        let index = LineIndex(model)
        let storage = tv.textStorage as! ZSoftTextStorage
        let boundaries = storage.boundaries.map(\.intValue)
        let expected = Set(lineEnds(model)).union(boundaries).sorted()
        guard (tv.text as String) == (model as String), tv.lineIndex.starts == index.starts,
              LineEnding.allCases.allSatisfy({ tv.lineIndex.count(of: $0) == index.count(of: $0) }),
              model.length == 0 || paragraphEnds(tv) == expected,
              boundaries.allSatisfy({ !(model.character(at: $0 - 1) == 13 && model.character(at: $0) == 10) }) else {
            XCTFail("paragraphs \(paragraphEnds(tv).suffix(20)) expected \(expected.suffix(20)) \(note())")
            return false
        }
        return true
    }

    /// Random edits, also between CR and LF: the paragraphs of TextKit and the line index agree with the text.
    func testRandomEdits() {
        var random = SystemRandomNumberGenerator()
        let pieces = ["", "\n", "\r", "\r\n", "x", "yy\r", "\nz", "\r\r\n"]
        for _ in 0..<40 {
            let tv = editor("a\r\nb\nc\rd")
            let model = NSMutableString(string: tv.text)
            for step in 0..<100 {
                let location = Int.random(in: 0...model.length, using: &random)
                let length = Int.random(in: 0...min(3, model.length - location), using: &random)
                let piece = pieces.randomElement(using: &random)!
                let range = NSRange(location: location, length: length)
                tv.textStorage!.replaceCharacters(in: range, with: piece)
                model.replaceCharacters(in: range, with: piece)
                guard check(tv, model, "step \(step) @\(range) \(piece.debugDescription)") else { return }
            }
        }
    }

    /// The same next to the ends of very long lines, where TextKit gets the line in pieces.
    func testRandomEditsAroundLongLines() {
        var random = SystemRandomNumberGenerator()
        let pieces = ["", "\n", "\r", "\r\n", "x", " ", "\nz", String(repeating: "q", count: 3_000)]
        let long = String(repeating: "abcdefghij", count: 1_300)
        for round in 0..<6 {
            let tv = editor(long + "\r\n" + long + "\r" + long + "\nend")
            let model = NSMutableString(string: tv.text)
            for step in 0..<80 {
                // Near a soft boundary, a line break or anywhere.
                let boundaries = (tv.textStorage as! ZSoftTextStorage).boundaries.map(\.intValue)
                let places = boundaries + lineEnds(model) + [Int.random(in: 0...model.length, using: &random)]
                let location = max(0, min(model.length, places.randomElement(using: &random)! + Int.random(in: -2...2, using: &random)))
                let length = Int.random(in: 0...min(3, model.length - location), using: &random)
                let piece = pieces.randomElement(using: &random)!
                let range = NSRange(location: location, length: length)
                tv.textStorage!.replaceCharacters(in: range, with: piece)
                model.replaceCharacters(in: range, with: piece)
                guard check(tv, model, "round \(round) step \(step) @\(range) \(piece.debugDescription.prefix(20))") else { return }
            }
        }
    }

    /// A line of exactly the longest short length is not divided, whatever ends it.
    func testLongestShortLineWithEveryBreak() {
        for br in ["\n", "\r", "\r\n"] {
            for count in [Int(ZSoftLongLine), Int(ZSoftLongLine) + 1] {
                let tv = editor("a" + br + String(repeating: "x", count: count) + br + "b")
                let boundaries = (tv.textStorage as! ZSoftTextStorage).boundaries
                XCTAssertEqual(boundaries.isEmpty, count == Int(ZSoftLongLine), "\(br.debugDescription) \(count)")
            }
        }
    }

    /// A CRLF typed exactly at a soft boundary, one half after the other.
    func testHalvesPutTogetherAtABoundary() {
        let tv = editor(String(repeating: "abcdefghij", count: 1_300))
        let storage = tv.textStorage as! ZSoftTextStorage
        let boundary = storage.boundaries[0].intValue
        let model = NSMutableString(string: tv.text)
        for (location, piece) in [(boundary, "\n"), (boundary, "\r")] {
            tv.textStorage!.replaceCharacters(in: NSRange(location: location, length: 0), with: piece)
            model.insert(piece, at: location)
            guard check(tv, model, piece.debugDescription) else { return }
        }
    }
}
