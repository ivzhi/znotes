import XCTest

@testable import ZNotesCore

final class WordCollectorTests: XCTestCase {
    /// `|` is the caret.
    private func offered(_ marked: String, language: String? = "python") -> [String] {
        let caret = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "") as NSString
        let collector = WordCollector(language: language.flatMap(SyntaxLanguage.withID))
        let prefix = collector.prefix(in: text, caret: caret)!
        return collector.matches(collector.candidates(in: text, prefix: prefix), typed: text.substring(with: prefix))
    }

    // FR-22
    func testWordsOfTheTextNearestFirstThenKeywords() {
        XCTAssertEqual(offered("concat = 1\ncolumn = 2\ncon|\ncontent = 3", language: "python"), ["content", "concat", "continue"])
    }

    func testNoRepeatsShortWordsNumbersOrTheWordBeingTyped() {
        XCTAssertEqual(offered("ab abc abc 1abc abc_1 ab|cd", language: nil), ["abc_1", "abc"])
        XCTAssertEqual(offered("x1 12345 123abc 12|", language: nil), [])
    }

    func testAWordThatComesManyTimesStandsWhereItIsNearest() {
        XCTAssertEqual(offered("abc_far abc_near x x x x x x x abc_far ab|", language: nil), ["abc_far", "abc_near"])
        // The same letters written in two ways (é as one character and as e with an accent) are one word, written as where it is nearest.
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let words = offered("\(composed) cab x x x x x x x \(decomposed) ca|", language: nil)
        XCTAssertEqual(words.map { Array($0.unicodeScalars) }, [Array(decomposed.unicodeScalars), Array("cab".unicodeScalars)])
    }

    func testCaseDoesNotMatterAndTheTypedWordIsNotOffered() {
        XCTAssertEqual(offered("Total total TOTAL tot|", language: nil), ["TOTAL", "total", "Total"])
        XCTAssertEqual(offered("total total|", language: nil), [])
        XCTAssertEqual(offered("return|"), [])
        XCTAssertEqual(offered("returned = 1\nreturn|"), ["returned"])
    }

    func testWordsOfOtherAlphabets() {
        XCTAssertEqual(offered("Привет, мир! при|", language: nil), ["Привет"])
        XCTAssertEqual(offered("данные_1 ДАН|", language: nil), ["данные_1"])
    }

    func testLettersOutsideASCIIAfterTheBeginningOfAWord() {
        XCTAssertEqual(offered("naive NAÏVE Naïf nb naï|", language: nil), ["Naïf", "NAÏVE"])
        // The Kelvin sign is a k in lower case.
        XCTAssertEqual(offered("o\u{212A}ay ok|", language: nil), ["o\u{212A}ay"])
    }

    func testDollarIsAPartOfANameInJavaScript() {
        XCTAssertEqual(offered("const $element = 1\n$el|", language: "javascript"), ["$element"])
        XCTAssertEqual(offered("cost$element el|", language: nil), ["element"])
    }

    // FR-26
    func testSQLKeywordsTakeTheTypedCase() {
        XCTAssertEqual(offered("sel|", language: "sql"), ["select"])
        XCTAssertEqual(offered("SEL|", language: "sql"), ["SELECT"])
        XCTAssertEqual(offered("SELECT 1; sel|", language: "sql"), ["select"])
        XCTAssertEqual(offered("SELECT|", language: "sql"), [])
        XCTAssertEqual(offered("select|", language: "sql"), [])
        // A name of the text keeps its case.
        XCTAssertEqual(offered("selected_Rows SEL|", language: "sql"), ["selected_Rows", "SELECT"])
    }

    func testOtherKeywordsKeepTheirCase() {
        XCTAssertEqual(offered("tr|"), ["True", "try"])
    }

    func testALongTextIsReadOnlyAroundTheCaret() {
        let filler = String(repeating: "x = 1\n", count: 100_000) // 600 000 characters
        let text = "target_far\n" + filler + "target_left\n" + "tar|" + "\ntarget_right\n" + filler + "target_end\n"
        XCTAssertEqual(offered(text, language: nil), ["target_right", "target_left"])
        // Up to a million characters all of it is read.
        XCTAssertEqual(offered("target_far\n" + filler + "tar|", language: nil), ["target_far"])
    }

    func testAWordCutByTheEndOfTheReadPartIsNotOffered() {
        // The reach ends in the middle of `zzzz…`.
        let caretLine = "zz|"
        let text = String(repeating: "zzzz ", count: 10) + String(repeating: ". ", count: 256_000 - 20) + caretLine
            + String(repeating: ". ", count: 300_000)
        XCTAssertEqual(offered(text, language: nil), ["zzzz"])
        let cut = "zzzzzzzz" + String(repeating: " ", count: WordCollector.reach - 6) + caretLine + String(repeating: " ", count: 600_000)
        XCTAssertEqual(offered(cut, language: nil), [])
    }
}
