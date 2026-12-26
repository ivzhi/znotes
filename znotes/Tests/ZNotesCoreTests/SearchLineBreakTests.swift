import XCTest
@testable import ZNotesCore

/// `\n`, `\r` and `\t` in search and replace, with and without a regular expression.
final class SearchLineBreakTests: XCTestCase {
    private func search(_ pattern: String, _ replacement: String = "", regex: Bool = false, specials: Bool = false,
                        word: Bool = false) throws -> TextSearch {
        try TextSearch(pattern: pattern, replacement: replacement,
                       options: SearchOptions(wholeWord: word, regex: regex, specialCharacters: specials))
    }

    private func replaced(_ text: String, _ s: TextSearch, in range: NSRange? = nil) -> String {
        let ns = NSMutableString(string: text)
        if let edit = s.replaceAll(in: ns, range: range).edit { ns.replaceCharacters(in: edit.range, with: edit.replacement) }
        return ns as String
    }

    /// Compared by UTF-16: "\r\n" is one Swift Character.
    private func assertText(_ a: String, _ b: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Array(a.utf16), Array(b.utf16), file: file, line: line)
    }

    func testSpecialCharacters() {
        for (written, meant) in [(#"\n"#, "\n"), (#"\r"#, "\r"), (#"\t"#, "\t"), (#"\\"#, #"\"#), (#"\\n"#, #"\n"#),
                                 (#"a\r\nb"#, "a\r\nb"), (#"\d $1"#, #"\d $1"#), (#"end\"#, #"end\"#), ("é\\n😀", "é\n😀")] {
            assertText(TextSearch.decodeSpecialCharacters(written), meant)
        }
    }

    /// AC-15: each half of a CRLF is found and replaced on its own.
    func testHalvesOfCRLF() throws {
        let text = "a\r\nb\nc" as NSString
        for specials in [true, false] {
            let regex = !specials
            XCTAssertEqual(try search(#"\n"#, regex: regex, specials: specials).count(in: text), 2)
            XCTAssertEqual(try search(#"\r"#, regex: regex, specials: specials).count(in: text), 1)
            XCTAssertEqual(try search(#"\r\n"#, regex: regex, specials: specials).count(in: text), 1)
            assertText(replaced(text as String, try search(#"\r"#, regex: regex, specials: specials)), "a\nb\nc")
        }
    }

    /// AC-16.
    func testLineFeedBecomesCRLF() throws {
        assertText(replaced("a\nb", try search(#"\n"#, #"\r\n"#, specials: true)), "a\r\nb")
        assertText(replaced("a\nb", try search(#"\n"#, #"\r\n"#, regex: true)), "a\r\nb")
    }

    /// AC-14 and FR-25: the scope with the second LF.
    func testReplacementInScope() throws {
        let s = try search(#"\n"#, #"\r"#, specials: true)
        assertText(replaced("a\nb\nc\nd\n", s, in: NSRange(location: 0, length: 4)), "a\rb\rc\nd\n")
    }

    /// AC-17: without the options `\n` is two characters.
    func testBackslashNWithAndWithoutOptions() throws {
        let text = "print(\"\\n\")\n" as NSString
        let written = NSRange(location: 7, length: 2), lineFeed = NSRange(location: 11, length: 1)
        XCTAssertEqual(try search(#"\n"#).matches(in: text), [written])
        XCTAssertEqual(try search(#"\n"#, specials: true).matches(in: text), [lineFeed])
        XCTAssertEqual(try search(#"\n"#, regex: true).matches(in: text), [lineFeed])
        XCTAssertEqual(try search(#"\\n"#, specials: true).matches(in: text), [written])
        XCTAssertEqual(try search(#"\\n"#, regex: true).matches(in: text), [written])
        // The replacement without the options is literal too.
        assertText(replaced("a b", try search(" ", #"\n"#)), "a\\nb")
    }

    /// FR-21, FR-22: both fields; groups work as before.
    func testReplacementFields() throws {
        assertText(replaced("a;b", try search(";", #"\r\t\\"#, specials: true)), "a\r\t\\b")
        assertText(replaced("a;b", try search(";", #"\r\t\\n"#, regex: true)), "a\r\t\\nb")
        assertText(replaced("k=v", try search(#"(\w)=(\w)"#, #"$2\r\1"#, regex: true)), "v\rk")
        assertText(replaced("a\tb", try search(#"\t"#, " ", specials: true)), "a b")
        // Special characters change nothing in a regular expression.
        assertText(replaced("k=v", try search(#"(\w)=(\w)"#, #"$2\\$1"#, regex: true, specials: true)), "v\\k")
    }

    /// AC-18: a regular expression takes LF, CR and CRLF for one end of a line, and a dot takes neither.
    func testAnchorsAndDot() throws {
        let text = "a\r\nxa\rya\n" as NSString
        XCTAssertEqual(try search("a$", regex: true).count(in: text), 3)
        XCTAssertEqual(try search("^.a$", regex: true).count(in: text), 2)
        XCTAssertEqual(try search(".", regex: true).count(in: text), 5)
        // With "dot matches line breaks" ICU takes a CRLF with one dot.
        XCTAssertEqual(try search("(?s).", regex: true).count(in: text), text.length - 1)
    }

    /// AC-30: "whole word" says nothing about a pattern of line breaks only.
    func testWholeWordDoesNotApplyToLineBreaks() throws {
        let text = "a\nb\r\nc\r\rd" as NSString
        XCTAssertEqual(try search(#"\n"#, specials: true, word: true).count(in: text), 2)
        XCTAssertEqual(try search(#"\r"#, specials: true, word: true).count(in: text), 3)
        XCTAssertEqual(try search(#"\n"#, regex: true, word: true).count(in: text), 2)
        XCTAssertEqual(try search(#"\r?\n"#, regex: true, word: true).count(in: text), 2)
        XCTAssertEqual(try search("\n", word: true).count(in: text), 2, "a real break")
        // With other characters it still does.
        XCTAssertEqual(try search(#"a\n"#, specials: true, word: true).count(in: "a\nb ba\n" as NSString), 0)
        XCTAssertEqual(try search(#"\\n"#, regex: true, word: true).count(in: #"a\nb"# as NSString), 0)
    }
}
