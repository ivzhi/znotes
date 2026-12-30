import XCTest
@testable import ZNotesCore

final class UnsavedEditsTests: XCTestCase {
    private let text = NSMutableString()
    private var edits = UnsavedEdits()

    private func start(_ s: String) {
        text.setString(s)
        edits = UnsavedEdits()
    }

    private func replace(_ location: Int, _ length: Int, _ new: String) {
        let range = NSRange(location: location, length: length)
        edits.willReplace(range, withLength: (new as NSString).length, in: text)
        text.replaceCharacters(in: range, with: new)
    }

    func testTypedAndRemoved() {
        start("saved text")
        XCTAssertTrue(edits.isUndone(in: text))
        replace(5, 0, "!")
        XCTAssertFalse(edits.isUndone(in: text))
        replace(5, 1, "")
        XCTAssertTrue(edits.isUndone(in: text))
        replace(0, 10, "")
        XCTAssertFalse(edits.isUndone(in: text))
        replace(0, 0, "saved text")
        XCTAssertTrue(edits.isUndone(in: text))
    }

    /// Two edits that make the saved text only together: neither place has its old characters back in its own way.
    func testMovedLineOfEqualLines() {
        start("same\nsame\nsame\n")
        replace(0, 5, "")
        XCTAssertFalse(edits.isUndone(in: text))
        replace(10, 0, "same\n")
        XCTAssertTrue(edits.isUndone(in: text))
    }

    func testEqualStringsOfDifferentUnitsDiffer() {
        start("\u{E9}\u{301}")
        replace(0, 2, "e\u{301}\u{301}")
        XCTAssertFalse(edits.isUndone(in: text))
        start("\u{E9}x")
        replace(0, 2, "e\u{301}")
        XCTAssertEqual(text.length, 2)
        XCTAssertFalse(edits.isUndone(in: text))
        start("a\r\nb")
        replace(1, 2, "\n\r")
        XCTAssertFalse(edits.isUndone(in: text))
    }

    /// Same answer as comparing the whole texts: random edits of a text where equal pieces are frequent, then their undo.
    func testRandomEditsAgainstFullComparison() {
        var generator = TestRandom()
        func random() -> String { String((0..<Int.random(in: 0...3, using: &generator)).map { _ in "ab\n".randomElement(using: &generator)! }) }
        for round in 0..<300 {
            let saved = (0..<(round % 2 == 0 ? 4 : 60)).map { _ in random() }.joined() // the long ones get many places
            start(saved)
            var history: [(NSRange, String)] = []
            for step in 0..<40 {
                let undoing = step >= 20, new = random()
                if undoing {
                    let (range, old) = history.removeLast()
                    replace(range.location, range.length, old)
                } else {
                    let location = Int.random(in: 0...text.length, using: &generator)
                    let range = NSRange(location: location, length: Int.random(in: 0...min(3, text.length - location), using: &generator))
                    history.append((NSRange(location: location, length: (new as NSString).length), text.substring(with: range)))
                    replace(range.location, range.length, new)
                }
                guard step % 3 != 0 else { continue } // several edits between two comparisons
                XCTAssertEqual(edits.isUndone(in: text), text.isEqual(to: saved), "\(saved.debugDescription) → \(text)")
            }
            XCTAssertTrue(edits.isUndone(in: text))
        }
    }

    /// Longer than one step of the comparison; the only difference is near the end.
    func testLongText() {
        let saved = String(repeating: "0123456789", count: 30_000)
        start(saved)
        replace(0, 0, "x")
        replace(299_991, 1, "y")
        replace(0, 1, "")
        for _ in 0..<2 { XCTAssertFalse(edits.isUndone(in: text)) }
        replace(299_990, 1, "0")
        XCTAssertTrue(edits.isUndone(in: text))
    }

    /// Far places are remembered one by one, without the text between them.
    func testTextBetweenEditsIsNotCopied() {
        start(String(repeating: "0123456789", count: 10_000))
        replace(99_990, 0, "end")
        replace(0, 0, "start")
        replace(50_000, 1, "")
        XCTAssertLessThan(edits.places.reduce(0) { $0 + $1.original.count }, 10)
    }

    /// Replacing every match in a long text: from the end to the start, as the editor does it.
    func testManyEditsInARow() {
        let count = 50_000
        start(String(repeating: "0123456789", count: count))
        for i in (0..<count).reversed() { replace(i * 10, 1, "ab") }
        XCTAssertLessThanOrEqual(edits.places.count, UnsavedEdits.maxPlaces)
        XCTAssertFalse(edits.isUndone(in: text))
        for i in 0..<count { replace(i * 10, 2, "0") }
        XCTAssertTrue(edits.isUndone(in: text))
    }
}
