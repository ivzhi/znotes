import Foundation
import XCTest
@testable import ZNotesCore

/// Colors of a piece of code inside another text.
final class CodeColorsTests: XCTestCase {
    private func whole(_ s: NSString) -> NSRange { NSRange(location: 0, length: s.length) }

    /// The tokens as "kind:text".
    private func tokens(_ colors: CodeColors, _ text: String, _ code: String, _ language: String, in line: String? = nil, marks: [NSRange] = []) -> [String] {
        let s = text as NSString, r = s.range(of: code), at = line.map { s.range(of: $0) } ?? whole(s)
        return colors.tokens(of: r, language: language, in: at, text: s) { marks }
            .map { "\($0.kind):" + s.substring(with: NSRange(location: $0.range.location + at.location, length: $0.range.length)) }
    }

    func testNamesOfLanguages() {
        for (name, id) in ["js": "javascript", "JavaScript": "javascript", "py": "python", "python": "python", "rust": "rust", "RS": "rust", "HTML": "html", "xml": "html",
                           "c++": "c", "cpp": "c", "objc": "c", "golang": "go", "kotlin": "java", "css": "css", "bash": "shell", "zsh": "shell", "toml": "yaml",
                           "jsonc": "json", "PostgreSQL": "sql", "tsx": "typescript", "swift": "swift"] {
            XCTAssertEqual(SyntaxLanguage.named(name)?.id, id, name)
        }
        for name in ["", " ", "text", "mermaid", "js,", "brainfuck"] { XCTAssertNil(SyntaxLanguage.named(name), name) }
        for l in SyntaxLanguage.all { XCTAssertEqual(SyntaxLanguage.named(l.id)?.id, l.id) }
        XCTAssertNil(SyntaxLanguage.withID("css"), "it is not in the menu")
        XCTAssertNil(SyntaxLanguage.forExtension("css"))
    }

    func testOnlyTheCodeHasColors() {
        let colors = CodeColors(), text = "let 1 /* no\n```js\nlet a = 'b' // 1\n```\nlet 'c'"
        XCTAssertEqual(tokens(colors, text, "let a = 'b' // 1", "js"), ["keyword:let", "string:'b'", "comment:// 1"])
        XCTAssertEqual(tokens(colors, text, "let a = 'b' // 1", "js", in: "= 'b"), ["string:'b"])
        XCTAssertEqual(tokens(colors, text, "let a = 'b' // 1", "js", in: "let 'c'"), [])
        XCTAssertEqual(tokens(colors, text, "let a = 'b' // 1", "nothing"), [])
        colors.isOn = false
        XCTAssertEqual(tokens(colors, text, "let a = 'b' // 1", "js"), [])
    }

    /// The `>` of a quote does not end a comment or a string, and has no color of the code.
    func testMarksInsideTheCode() {
        let text = "> /* a\n> b */ 1\n> let", s = text as NSString
        let marks = [0, 7, 16].map { NSRange(location: $0, length: 2) }
        XCTAssertEqual(tokens(CodeColors(), text, text, "js", marks: marks), ["comment:/* a\n", "comment:b */", "number:1", "keyword:let"])
        let html = "> <a\n> b=\"1\">"
        XCTAssertEqual(tokens(CodeColors(), html, html, "html", marks: [NSRange(location: 0, length: 2), NSRange(location: 5, length: 2)]).filter { $0.contains("b") }, ["attribute:b"])
        XCTAssertEqual(s.length, 21)
    }

    func testCut() {
        let t = [Token(range: NSRange(location: 2, length: 6), kind: .comment), Token(range: NSRange(location: 9, length: 2), kind: .number)]
        func cut(_ holes: (Int, Int)...) -> [[Int]] { Token.cut(t, outside: holes.map { NSRange(location: $0.0, length: $0.1) }).map { [$0.range.location, $0.range.length] } }
        XCTAssertEqual(cut(), [[2, 6], [9, 2]])
        XCTAssertEqual(cut((0, 3), (4, 1), (7, 3)), [[3, 1], [5, 2], [10, 1]])
        XCTAssertEqual(cut((0, 20)), [])
        XCTAssertEqual(cut((8, 1), (11, 5)), [[2, 6], [9, 2]])
    }

    /// A piece is scanned again only when its text, its language or its marks are other ones, wherever it is now.
    func testScansOnlyWhatHasChanged() {
        let colors = CodeColors()
        for text in ["a let 1", "a let 1", "more a let 1"] {
            colors.textChanged()
            XCTAssertEqual(tokens(colors, text, "let 1", "js"), ["keyword:let", "number:1"])
        }
        XCTAssertEqual(colors.scans, 1)
        colors.textChanged()
        XCTAssertEqual(tokens(colors, "a let 2", "let 2", "js"), ["keyword:let", "number:2"])
        XCTAssertEqual(colors.scans, 2)
        XCTAssertEqual(tokens(colors, "a let 2", "let 2", "py"), ["number:2"])
        XCTAssertEqual(tokens(colors, "a let 2", "let 2", "JavaScript"), ["keyword:let", "number:2"])
        XCTAssertEqual(colors.scans, 3)
    }

    func testLongCodeHasOneColor() {
        let line = "let a = 1\n", most = CodeColors.longest / line.utf16.count
        for (count, isColored) in [(most, true), (most + 1, false)] {
            let text = String(repeating: line, count: count) as NSString
            let found = CodeColors().tokens(of: whole(text), language: "js", in: NSRange(location: 0, length: 10), text: text) { [] }
            XCTAssertEqual(found.isEmpty, !isColored)
        }
    }

    /// Any part of the code has the same colors as in a file.
    func testTheSameAsInAFile() {
        let code = "/* a\n b */ let s = `x ${1 + f('q')} y`\nreturn /re[/]x/g // end\nconst n = 0x1F" as NSString
        let all = SyntaxHighlighter(language: .named("js")!).tokens(in: code, range: whole(code)), colors = CodeColors()
        for from in 0..<code.length {
            for length in [1, 7, 40] where from + length <= code.length {
                let r = NSRange(location: from, length: length)
                let want = all.compactMap { t -> Token? in
                    let i = NSIntersectionRange(t.range, r)
                    return i.length > 0 ? Token(range: NSRange(location: i.location - from, length: i.length), kind: t.kind) : nil
                }
                XCTAssertEqual(colors.tokens(of: whole(code), language: "js", in: r, text: code) { [] }, want, "\(r)")
            }
        }
        XCTAssertEqual(colors.scans, 1)
    }
}
