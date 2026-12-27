import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Typing over a selection in the real editor. In the marked text `‹` and `›` are the ends of a selection and `¦` is a
/// caret; the characters that surround are in `SurroundTests`.
final class SurroundEditorTests: DecorationTestCase {
    private func open(_ marked: String, ext: String = "txt", settings: AppSettings = AppSettings()) {
        let s = marked as NSString, start = s.rangeOfCharacter(from: CharacterSet(charactersIn: "¦‹")).location, end = s.range(of: "›").location
        make(String(marked.filter { !"¦‹›".contains($0) }), ext: ext, settings: settings)
        // By UTF-16: `filter` above goes by characters, and a CRLF is one.
        select(start, end == NSNotFound ? 0 : end - start - 1)
    }

    private var marked: String {
        let s = NSMutableString(string: tv.string)
        for r in tv.allSelectionRanges.sorted(by: { $0.location > $1.location }) {
            if r.length == 0 { s.insert("¦", at: r.location) } else { s.insert("›", at: NSMaxRange(r)); s.insert("‹", at: r.location) }
        }
        return s as String
    }

    private func key(_ s: String) {
        grouped { tv.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        settle()
    }

    private func undo() { doc.undoManager.undo(); settle() }
    private func redo() { doc.undoManager.redo(); settle() }

    func testTheSameTextStaysSelectedInside() {
        for (typed, result) in [("(", "a (‹bc›) d"), ("[", "a [‹bc›] d"), ("{", "a {‹bc›} d"), ("\"", "a \"‹bc›\" d"),
                                ("'", "a '‹bc›' d"), ("`", "a `‹bc›` d"), ("«", "a «‹bc›» d"), ("“", "a “‹bc›” d")] {
            open("a ‹bc› d", ext: "py")
            key(typed)
            XCTAssertEqual(marked, result)
        }
    }

    /// The setting `textMargin`: the text is surrounded in place, also when the selection takes several rows.
    func testWithWideMargins() throws {
        var settings = AppSettings()
        settings.textMargin = 60
        let long = String(repeating: "слово ", count: 60)
        open("‹\(long)›", settings: settings)
        let left = try XCTUnwrap(tv.caretRect(at: 0)).minX
        XCTAssertEqual(left, 60, accuracy: 0.01)
        key("(")
        XCTAssertEqual(marked, "(‹\(long)›)")
        XCTAssertEqual(try XCTUnwrap(tv.caretRect(at: 0)).minX, left, accuracy: 0.01)
        for i in 0...(tv.string as NSString).length {
            let x = try XCTUnwrap(tv.caretRect(at: i)).minX
            XCTAssertGreaterThanOrEqual(x, left - 0.01, "at \(i)")
            XCTAssertLessThanOrEqual(x, tv.frame.width - 60 + 0.01, "at \(i)")
        }
        undo()
        XCTAssertEqual(marked, "‹\(long)›")
        XCTAssertEqual(try XCTUnwrap(tv.caretRect(at: 0)).minX, left, accuracy: 0.01)
    }

    func testTwiceGivesAPairOfMarks() {
        for mark in ["*", "=", "~", "_"] {
            open("‹текст›", ext: "md")
            key(mark)
            key(mark)
            XCTAssertEqual(marked, "\(mark)\(mark)‹текст›\(mark)\(mark)")
        }
    }

    func testMarksByTheFile() {
        for (ext, typed, result) in [("md", "=", "=‹a›="), ("markdown", "<", "<‹a›>"), ("html", "<", "<‹a›>"), ("xml", "<", "<‹a›>"),
                                     ("txt", "*", "*‹a›*"), ("txt", "=", "=¦"), ("txt", "<", "<¦"), ("py", "*", "*¦"),
                                     ("html", "_", "_¦"), ("xml", "~", "~¦"), ("swift", "<", "<¦")] {
            open("‹a›", ext: ext)
            key(typed)
            XCTAssertEqual(marked, result, "\(typed) in .\(ext)")
        }
    }

    func testATabWithoutANameAndTheChosenLanguage() {
        doc = Document(text: "a", untitledNumber: 1)
        doc.undoManager.groupsByEvent = false
        show()
        select(0, 1)
        key("*")
        XCTAssertEqual(marked, "*‹a›*")
        doc.languageOverride = .language("python")
        key("_")
        XCTAssertEqual(marked, "*_¦*")
    }

    func testOtherCharactersReplace() {
        for typed in [")", "]", "}", ">", "»", "”", "x", "-"] {
            open("a‹bc›d", ext: "md")
            key(typed)
            XCTAssertEqual(marked, "a\(typed)¦d")
        }
    }

    func testBlanksAndASingleQuoteAreReplaced() {
        open("a‹ \t\r\n\n›b")
        key("(")
        XCTAssertEqual(marked, "a(¦b")
        open("x = ‹\"›a")
        key("'")
        XCTAssertEqual(marked, "x = '¦a")
    }

    func testWithoutASelectionNothingChanges() {
        open("a¦b", ext: "md")
        key("(")
        XCTAssertEqual(marked, "a(¦b")
    }

    func testSeveralLinesAreSurroundedOnce() {
        open("‹one\ntwo\n›three")
        key("(")
        XCTAssertEqual(marked, "(‹one\ntwo\n›)three")
    }

    func testCRLFEmojiAndCyrillic() {
        open("до ‹привет 👨‍👩‍👧\r\nмир 🇷🇺› после")
        key("«")
        XCTAssertEqual(tv.string, "до «привет 👨‍👩‍👧\r\nмир 🇷🇺» после")
        XCTAssertEqual(tv.text.substring(with: tv.selectedRange()), "привет 👨‍👩‍👧\r\nмир 🇷🇺")
        undo()
        XCTAssertEqual(tv.string, "до привет 👨‍👩‍👧\r\nмир 🇷🇺 после")
        XCTAssertEqual(tv.text.substring(with: tv.selectedRange()), "привет 👨‍👩‍👧\r\nмир 🇷🇺")
    }

    /// Only a search selects a half of a CRLF: the break is not torn.
    func testHalfOfACRLF() {
        open("a\r\nb")
        tv.selectExactly(NSRange(location: 2, length: 2))
        key("(")
        XCTAssertEqual(tv.string, "a(\r\nb)")
        XCTAssertEqual(tv.text.substring(with: tv.selectedRange()), "\r\nb")
    }

    func testOneKeyIsOneStepOfUndo() {
        open("ab¦ d")
        key("c")
        select(1, 2)
        key("[")
        key("{")
        XCTAssertEqual(marked, "a[{‹bc›}] d")
        undo()
        XCTAssertEqual(marked, "a[‹bc›] d")
        undo()
        XCTAssertEqual(marked, "a‹bc› d")
        redo()
        XCTAssertEqual(marked, "a[‹bc›] d")
        redo()
        XCTAssertEqual(marked, "a[{‹bc›}] d")
    }

    func testSeveralCarets() {
        open("one two three four")
        tv.setSelections([NSRange(location: 4, length: 3), NSRange(location: 8, length: 0), NSRange(location: 14, length: 4)])
        key("(")
        XCTAssertEqual(marked, "one (‹two›) (¦three (‹four›)")
        key("*")
        XCTAssertEqual(marked, "one (*‹two›*) (*¦three (*‹four›*)")
        undo()
        XCTAssertEqual(marked, "one (‹two›) (¦three (‹four›)")
        undo()
        XCTAssertEqual(marked, "one ‹two› ¦three ‹four›")
        redo()
        XCTAssertEqual(marked, "one (‹two›) (¦three (‹four›)")
        redo()
        XCTAssertEqual(marked, "one (*‹two›*) (*¦three (*‹four›*)")
    }

    /// Blanks and one quote are replaced at their caret, the rest is surrounded.
    func testEverySelectionByItsOwnRule() {
        open("a b \" cd")
        tv.setSelections([NSRange(location: 1, length: 1), NSRange(location: 4, length: 1), NSRange(location: 6, length: 2)])
        key("'")
        XCTAssertEqual(marked, "a'¦b '¦ '‹cd›'")
    }

    func testEmptyCaretsOnlyType() {
        open("ab cd")
        tv.setSelections([NSRange(location: 0, length: 0), NSRange(location: 3, length: 0)])
        key("(")
        XCTAssertEqual(marked, "(¦ab (¦cd")
    }

    func testBlock() {
        open("abcd\nefgh\nijkl")
        let block = BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 2, headColumn: 3)
        tv.setBlock(block)
        key("(")
        XCTAssertEqual(tv.string, "a(bc)d\ne(fg)h\ni(jk)l")
        XCTAssertEqual(tv.block, BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 2, headColumn: 4))
        key("[")
        XCTAssertEqual(tv.string, "a([bc])d\ne([fg])h\ni([jk])l")
        undo()
        XCTAssertEqual(tv.string, "a(bc)d\ne(fg)h\ni(jk)l")
        XCTAssertEqual(tv.block, BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 2, headColumn: 4))
        undo()
        XCTAssertEqual(tv.string, "abcd\nefgh\nijkl")
        XCTAssertEqual(tv.block, block)
        redo()
        XCTAssertEqual(tv.string, "a(bc)d\ne(fg)h\ni(jk)l")
        XCTAssertEqual(tv.block, BlockSelection(anchorLine: 0, anchorColumn: 2, headLine: 2, headColumn: 4))
    }

    /// A block cannot show a line that ends inside of it: each selection is kept on its own.
    func testBlockWithShortLines() {
        open("abcd\nab\n\nabcd")
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 3, headColumn: 3))
        key("\"")
        XCTAssertEqual(marked, "a\"‹bc›\"d\na\"‹b›\"\n \"¦\na\"‹bc›\"d")
        XCTAssertNil(tv.block)
    }

    func testOnlyTheKeyboard() throws {
        open("‹bc›")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("(", forType: .string)
        tv.pasteboard = pasteboard
        grouped { tv.paste(nil) }
        XCTAssertEqual(marked, "(¦")

        // A replacement of the system, and dictation by assistive tools.
        open("‹bc›")
        grouped { tv.insertText("(", replacementRange: NSRange(location: 0, length: 2)) }
        XCTAssertEqual(tv.string, "(")
        open("‹bc›")
        grouped { tv.setAccessibilitySelectedText("(") }
        XCTAssertEqual(tv.string, "(")

        // An input method: the unfinished text is in place of the selection already.
        open("‹bc›")
        grouped { tv.setMarkedText("(", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        XCTAssertEqual(tv.string, "(")
        key("(")
        XCTAssertEqual(marked, "(¦")
    }

    func testSwitchedOff() {
        var settings = AppSettings()
        settings.surroundSelection = false
        open("a‹bc›d", ext: "md", settings: settings)
        key("(")
        XCTAssertEqual(marked, "a(¦d")
        open("abcd\nabcd", settings: settings)
        tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 1, headLine: 1, headColumn: 3))
        key("(")
        XCTAssertEqual(tv.string, "a(d\na(d")
    }
}

/// In a cell of a table of the WYSIWYG mode and in the text around it.
final class SurroundWysiwygTests: TableTestCase {
    func testInACell() throws {
        try open(Self.table + "\n\nend\n")
        enter(after: "| c")
        select(range("c").location, 1)
        XCTAssertNotNil(cellEditor)
        try write("*")
        try write("*")
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| **‹c›** | d |\n| e | f |\n\nend\n")
        XCTAssertNotNil(cellEditor)
        undo()
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| *‹c›* | d |\n| e | f |\n\nend\n")
        undo()
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| ‹c› | d |\n| e | f |\n\nend\n")
        redo()
        XCTAssertEqual(marked, "| a | b |\n|---|---|\n| *‹c›* | d |\n| e | f |\n\nend\n")
    }

    /// Without its own `|` the line would start a list.
    func testInTheFirstCellOfABareRow() throws {
        try open("a | b\n--|--\nc | d\n\nend\n")
        enter(after: "c")
        select(range("c").location, 1)
        try write("*")
        XCTAssertEqual(tv.text.substring(with: tv.selectedRange()), "c")
        XCTAssertEqual(tv.string, "a | b\n--|--\n| *c* | d\n\nend\n")
    }

    func testInTheText() throws {
        try openMarked("one ‹two› three\n\nend")
        try write("*")
        try write("*")
        XCTAssertEqual(marked, "one **‹two›** three\n\nend")
    }
}
