import XCTest
@testable import ZNotesCore

final class SurroundTests: XCTestCase {
    private func closing(_ typed: String, _ selected: String = "a", _ kind: Surround.Kind = .code) -> String? {
        let text = ("<" + selected + ">") as NSString
        return Surround.closing(for: typed, over: NSRange(location: 1, length: selected.utf16.count), in: text, kind: kind)
    }

    private let kinds: [Surround.Kind] = [.markdown, .markup, .plainText, .code]

    func testBracketsAndQuotesSurroundInEveryFile() {
        for kind in kinds {
            for (typed, pair) in [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'"), ("`", "`"), ("«", "»"), ("“", "”")] {
                XCTAssertEqual(closing(typed, "a", kind), pair, "\(typed) \(kind)")
            }
        }
    }

    func testMarksDependOnTheFile() {
        func surrounding(_ typed: String) -> [Surround.Kind] { kinds.filter { closing(typed, "a", $0) != nil } }
        for typed in ["*", "_", "~"] { XCTAssertEqual(surrounding(typed), [.markdown, .plainText], typed) }
        XCTAssertEqual(surrounding("="), [.markdown])
        XCTAssertEqual(surrounding("<"), [.markdown, .markup])
        XCTAssertEqual(closing("<", "a", .markup), ">")
        XCTAssertEqual(closing("*", "a", .markdown), "*")
    }

    func testEverythingElseReplaces() {
        for typed in [")", "]", "}", ">", "»", "”", "a", "я", "1", " ", "-", "|", "/", "\\", "+", "$", "((", "()", "", "\n"] {
            for kind in kinds { XCTAssertNil(closing(typed, "a", kind), "\(typed) \(kind)") }
        }
    }

    func testBlanksAreReplaced() {
        for blanks in [" ", "  \t", "\n", "\r\n", "\r", " \n\t\r\n ", "\u{2028}"] { XCTAssertNil(closing("(", blanks), blanks.debugDescription) }
        XCTAssertNotNil(closing("(", " a "))
        XCTAssertNotNil(closing("(", "\u{a0}"))
        XCTAssertNil(Surround.closing(for: "(", over: NSRange(location: 1, length: 0), in: "abc", kind: .code))
    }

    func testAQuoteOverAQuoteReplacesIt() {
        for quote in ["\"", "'", "`", "«", "»", "“", "”"] {
            for typed in ["\"", "'", "`", "«", "“"] { XCTAssertNil(closing(typed, quote), "\(typed) over \(quote)") }
            XCTAssertNotNil(closing("(", quote), quote)
        }
        XCTAssertNotNil(closing("'", "\"a\""))
        XCTAssertNotNil(closing("'", "\"\""))
        XCTAssertNotNil(closing("\"", "("))
    }

    func testKindOfAFile() {
        func kind(_ id: String?, _ ext: String) -> Surround.Kind {
            Surround.kind(language: id.flatMap(SyntaxLanguage.withID), fileExtension: ext)
        }
        XCTAssertEqual(kind(nil, "md"), .markdown)
        XCTAssertEqual(kind(nil, "MARKDOWN"), .markdown)
        XCTAssertEqual(kind("html", "html"), .markup)
        XCTAssertEqual(kind("html", "md"), .markup)
        for ext in ["xml", "svg", "plist", "xsd", "xsl", "xslt"] { XCTAssertEqual(kind(nil, ext), .markup, ext) }
        XCTAssertEqual(kind(nil, ""), .plainText)
        XCTAssertEqual(kind(nil, "txt"), .plainText)
        XCTAssertEqual(kind("python", "py"), .code)
        XCTAssertEqual(kind("python", "md"), .code)
    }
}
