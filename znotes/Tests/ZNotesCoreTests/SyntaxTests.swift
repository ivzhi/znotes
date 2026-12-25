import XCTest
@testable import ZNotesCore

private func colors(of h: SyntaxHighlighter, _ s: NSString) -> [Character] {
    var out = [Character](repeating: " ", count: s.length)
    var end = 0
    for t in h.tokens(in: s, range: NSRange(location: 0, length: s.length)) {
        XCTAssertGreaterThanOrEqual(t.range.location, end, "in order, not overlapping")
        XCTAssertGreaterThan(t.range.length, 0)
        end = NSMaxRange(t.range)
        let m: Character
        switch t.kind {
        case .keyword: m = "k"
        case .string: m = "s"
        case .comment: m = "c"
        case .number: m = "n"
        case .tag: m = "t"
        case .attribute: m = "a"
        }
        for i in t.range.location..<end { out[i] = m }
    }
    return out
}

private func highlighter(_ ext: String) -> SyntaxHighlighter { SyntaxHighlighter(language: SyntaxLanguage.forExtension(ext)!) }

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}

/// Colors of the languages. A picture is the text with a line of marks under every line:
/// k keyword, s string, c comment, n number, t tag, a attribute.
final class SyntaxLanguageTests: XCTestCase {
    private func check(_ ext: String, _ picture: String, file: StaticString = #filePath, line: UInt = #line) {
        let rows = picture.components(separatedBy: "\n")
        let lines = stride(from: 0, to: rows.count, by: 2).map { rows[$0] }
        let marks = colors(of: highlighter(ext), lines.joined(separator: "\n") as NSString)
        var i = 0
        for (k, l) in lines.enumerated() {
            let n = (l as NSString).length
            var got = "|" + String(marks[i..<(i + n)])
            while got.hasSuffix(" ") { got.removeLast() }
            XCTAssertEqual(got, rows[2 * k + 1], "\(ext): \(l)", file: file, line: line)
            i += n + 1
        }
    }

    /// Languages outside of FR-11: these pictures were made by the highlighter that did not know states yet.
    func testOtherLanguagesAreColoredAsBefore() {
        check("swift", ##"""
            import Foundation // note
            |kkkkkk            ccccccc
            /* block "x" 12
            |ccccccccccccccc
               still comment */ let a = 0x1F + 1.5e3
            |ccccccccccccccccccc kkk     nnnn   nnnnn
            @objc func f(_ s: String) -> Bool { return s == "a\"b" }
            |      kkkk                          kkkkkk      ssssss
            let t = "unclosed
            |kkk     sssssssss
            guard let x = y1 else { return nil }
            |kkkkk kkk        kkkk   kkkkkk kkk
            let u = "\(a)" /* c */ + "z"
            |kkk     ssssss ccccccc   sss
            """##)
        check("c", ##"""
            #include <stdio.h>
            |
            static const char *s = "a\n"; char q = '"'; // tail
            |kkkkkk kkkkk kkkk      sssss  kkkk     sss  ccccccc
            /* one
            |cccccc
            two */ int main(void) { return 0; }
            |cccccc kkk      kkkk    kkkkkk n
            @interface A : NSObject @end
            |kkkkkkkkkk              kkkk
            #define X 10UL
            |          nnnn
            """##)
        check("java", ##"""
            package a.b; import java.util.*;
            |kkkkkkk      kkkkkk
            public class A { private static final int N = 10; }
            |kkkkkk kkkkk     kkkkkkk kkkkkk kkkkk kkk     nn
            /** doc */ String s = "x" + 'c' + "\\"; // end
            |cccccccccc            sss   sss   ssss  cccccc
            fun main() { val x = when (y) { is Int -> 1.0f } }
            |kkk          kkk     kkkk       kk        nnnn
            """##)
        check("sh", ##"""
            #!/bin/sh
            |ccccccccc
            if [ "$1" = 'a b' ]; then echo "it\"s $x" 12; fi # done
            |kk   ssss   sssss    kkkk kkkk ssssssssss nn  kk cccccc
            for f in *.txt; do local n=3; done
            |kkk   kk        kk kkkkk   n  kkkk
            """##)
        check("yaml", ##"""
            # config
            |cccccccc
            name: "x: 1" # tail
            |      ssssss cccccc
            on: yes
            |    kkk
            list: [1, 2.5, null, 'q']
            |       n  nnn  kkkk  sss
            """##)
    }

    /// AC-9: templates are strings, `${…}` inside is code; FR-13. Regex literals, division and the tags of JSX.
    func testJavaScript() {
        check("js", ##"""
            const s = `a if ${b + `in ${1}` + {x: 2}.x} 3
            |kkkkk     ssssss      ssss  n s       n    ss
            if` + 'x'; // if
            |sss   sss  ccccc
            let r = /["'`]\/[/]/g.test(x) / 2 / y; return /a"/;
            |kkk     sssssssssssss           n      kkkkkk ssss
            x++ / 2 / y; i = <b>12</b>; $if = 1; this / 2 / z
            |      n             nn            n  kkkk   n
            """##)
    }

    /// FR-12
    func testTypeScriptHasItsOwnWords() {
        check("ts", ##"""
            declare namespace A { type K = keyof T; let s: string = `a${1}` }
            |kkkkkkk kkkkkkkkk     kkkk     kkkkk    kkk    kkkkkk   ss  n s
            """##)
        XCTAssertEqual(colors(of: highlighter("js"), "keyof declare namespace"), Array(repeating: " ", count: 23))
    }

    /// AC-9
    func testGo() {
        check("go", ##"""
            var s = `if \
            |kkk     sssss
            if "` + "a" + string('"') // if
            |sssss   sss          sss  ccccc
            if x := 1.5 { /* if */ }
            |kk      nnn   cccccccc
            """##)
    }

    /// AC-9
    func testPython() {
        check("py", ##"""
            s = f"""a if
            |     sssssss
            "if" \""" 'x'
            |sssssssssssss
            """ if x == 'it\'s': # if
            |sss kk      sssssss  cccc
            t = '''if''' + "" + "if"; return 0x1F
            |    ssssssss   ss   ssss  kkkkkk nnnn
            """##)
    }

    /// AC-10, lifetimes, raw strings, nested comments, a string on two lines.
    func testRust() {
        check("rs", ##"""
            let q = '"'; let r = 5;
            |kkk     sss  kkk     n
            fn f<'a>(x: &'a str, c: char) -> &'static str { '\'' ; '\u{1F600}' ; '😀' }
            |kk                                              ssss   sssssssssss   ssss
            let s = r#"a "if" \"#; b"x"; br"\"; let raw = 1;
            |kkk     sssssssssssss   sss  sssss  kkk       n
            /* a /* b */ if */ if "two
            |cccccccccccccccccc kk ssss
            lines" ; if
            |ssssss   kk
            """##)
    }

    /// FR-13
    func testSQL() {
        check("sql", ##"""
            SELECT "if", 'it''s' FROM t -- select
            |kkkkkk ssss  sssssss kkkk   ccccccccc
            /* select
            |ccccccccc
            */ where a = 'x
            |cc kkkkk     ss
            select\' and b >= 10; Insert Into t
            |ssssssss kkk      nn  kkkkkk kkkk
            """##)
    }

    func testJSON() {
        check("json", ##"""
            {"a\"b": [1, -2.5e3, true, null], "c": "if"}
            | ssssss   n   nnnnn  kkkk  kkkk   sss  ssss
            """##)
    }

    /// FR-15 too: JS inside `<script>` up to the closing tag, whatever is open.
    func testHTML() {
        check("html", ##"""
            <!DOCTYPE html><!-- if
            |ttttttttt aaaatccccccc
            1 --> 12 it's a < b <a href="x>y" id=q1 hidden>if</a><br/>
            |ccccc               tt aaaa sssss aa ss aaaaaat  ttttttttt
            <SCRIPT type='m'>if (a</b/) `</script>${` "</p>"; // no </script> if
            |ttttttt aaaa ssstkk         sttttttttt     tttt         ttttttttt
            <style>/* a */ p { width: 10px; }</style><script>let a = 1</script><p
            |tttttttccccccc            nnnn   ttttttttttttttttkkk     nttttttttttt
            title="two
            |aaaaa ssss
            lines">3 <i class=a/b>4</i>
            |sssssst  tt aaaaa ssst tttt
            """##)
    }

    /// AC-8
    func testEveryLanguageHasAllKindsOfFR11() {
        let samples = [
            "html": "<!-- c --><p class=\"s\"></p><script>if (1) {}</script>", "js": "if (1) 's' // c", "ts": "if (1) 's' // c",
            "rs": "if 1 == \"s\" {} // c", "go": "if 1 == \"s\" {} // c", "py": "if 1 == 's': # c", "sql": "select 1, 's' -- c",
        ]
        for (ext, s) in samples {
            let kinds = Set(colors(of: highlighter(ext), s as NSString))
            XCTAssertTrue(kinds.isSuperset(of: ext == "html" ? "kscnta" : "kscn"), ext)
        }
        XCTAssertEqual(Set(colors(of: highlighter("json"), #"{"a": [1, true]}"#)), Set("ksn "))
    }

    func testLanguageIDsAndChoices() {
        XCTAssertEqual(Set(SyntaxLanguage.all.map(\.id)).count, SyntaxLanguage.all.count)
        for l in SyntaxLanguage.all { XCTAssertEqual(LanguageChoice(token: l.id)?.language?.id, l.id) }
        XCTAssertEqual(LanguageChoice(token: "plain"), .plainText)
        XCTAssertNil(LanguageChoice.plainText.language)
        XCTAssertNil(LanguageChoice(token: "from-the-future"))
        XCTAssertEqual(SyntaxLanguage.forExtension("TSX")?.id, "typescript")
    }
}

/// CR, CRLF and a mix of them end lines as LF does.
final class SyntaxLineBreakTests: XCTestCase {
    /// `text` has only LF. With CR instead of each, the colors are the same; with CRLF, both characters have the color
    /// the LF had.
    private func assertSameColors(_ ext: String, _ text: String, _ message: String = "",
                                  file: StaticString = #filePath, line: UInt = #line) {
        let lf = colors(of: highlighter(ext), text as NSString)
        let cr = text.replacingOccurrences(of: "\n", with: "\r")
        XCTAssertEqual(String(colors(of: highlighter(ext), cr as NSString)), String(lf), "\(ext) CR \(message)", file: file, line: line)
        let crlf = text.replacingOccurrences(of: "\n", with: "\r\n")
        let shifted = zip(text.utf16, lf).flatMap { $0 == 0x0A ? [$1, $1] : [$1] }
        XCTAssertEqual(String(colors(of: highlighter(ext), crlf as NSString)), String(shifted), "\(ext) CRLF \(message)", file: file, line: line)
    }

    /// Colors of `text` with `$` standing for the line break.
    private func colored(_ ext: String, _ text: String, _ lineBreak: String) -> String {
        String(colors(of: highlighter(ext), text.replacingOccurrences(of: "$", with: lineBreak) as NSString))
    }

    func testEveryLanguageIsColoredTheSameWithCRAndCRLF() {
        let pieces = ["\n", "\n", "\n", "\\\n", "\\", "'", "\"", "`", "\"\"\"", "'''", "${", "{", "}", "/", "//", "/*", "*/", "#", "--",
                      "<!--", "-->", "<script>", "</script>", "<style>", "</style>", "<p a=", ">", "[", "]", "r#\"", "\"#", "'a", "\\u{",
                      "if ", "x", "12", " ", "+ ", "😀"]
        for l in SyntaxLanguage.all {
            var random = Random(state: 11)
            for i in 0..<400 {
                let text = (0..<40).map { _ in pieces.randomElement(using: &random)! }.joined()
                assertSameColors(l.extensions[0], text, "text \(i): \(text.debugDescription)")
                if let run = testRun, run.totalFailureCount > 0 { return }
            }
        }
    }

    func testLineCommentEndsAtTheLineBreak() {
        for (ext, comment) in [("js", "//"), ("py", "#"), ("sql", "--"), ("rs", "//"), ("c", "//")] {
            let gap = String(repeating: "c", count: comment.count + 2)
            XCTAssertEqual(colored(ext, "\(comment) a$if 1", "\r"), gap + " kk n", ext)
            XCTAssertEqual(colored(ext, "\(comment) a$if 1", "\r\n"), gap + "  kk n", ext)
            assertSameColors(ext, "\(comment) a\nif 1")
        }
    }

    func testUnclosedStringEndsAtTheLineBreak() {
        XCTAssertEqual(colored("js", "'a$if 1", "\r"), "ss kk n")
        XCTAssertEqual(colored("js", "'a$if 1", "\r\n"), "ss  kk n")
        for ext in ["js", "c", "go", "json", "java"] { assertSameColors(ext, "\"a\nif 1\n'b\nif 2") }
    }

    func testBackslashTakesAWholeCRLF() {
        XCTAssertEqual(colored("js", "'a\\$b' if", "\r"), "ssssss kk")
        XCTAssertEqual(colored("js", "'a\\$b' if", "\r\n"), "sssssss kk")
        for ext in ["js", "c", "py", "java", "sh", "rs"] { assertSameColors(ext, "x = \"a\\\nif\\\n\" if 1") }
        assertSameColors("js", "`a\\\n${1}` if")
        assertSameColors("py", "\"\"\"a\\\n\"\"\" if")
    }

    func testJavaScriptRegexDoesNotCrossALineBreak() {
        // Without the closing `/` on its line, `/x` is not a regex: the next line is code.
        XCTAssertEqual(colored("js", "a = /x$if/", "\r"), "       kk ")
        XCTAssertEqual(colored("js", "a = /x\\$if/", "\r\n"), "         kk ")
        assertSameColors("js", "a = /x\nif/\nb = /x\\\nif/\nc = /[\nif]/g\nif")
    }

    func testRustCharacterAndTheLineBreak() {
        XCTAssertEqual(colored("rs", "'x$if", "\r"), "   kk")
        XCTAssertEqual(colored("rs", "'\\n$if", "\r\n"), "     kk")
        XCTAssertEqual(colored("rs", "'\\$' if", "\r"), "ssss kk")
        XCTAssertEqual(colored("rs", "'\\$' if", "\r\n"), "sssss kk")
        assertSameColors("rs", "let a = '\nif';\nlet b = 'x\n';\nlet c = '\\\n';\nlet d = '\\u{1\n}' ; if")
        // The longest escape the scanner looks through, with a line break right after the backslash.
        for n in 8...12 { assertSameColors("rs", "'\\\n\(String(repeating: "1", count: n))' if") }
    }

    func testLinesOverTheLimitWithCRAndCRLF() {
        let longest = SyntaxHighlighter.longestLine
        for (length, second) in [(longest, "k"), (longest + 1, " ")] as [(Int, Character)] {
            let text = "if 1\nif \(String(repeating: "x", count: length - 3))\nif 2"
            assertSameColors("js", text, "length \(length)")
            for lineBreak in ["\r", "\r\n"] {
                let marks = colored("js", text.replacingOccurrences(of: "\n", with: "$"), lineBreak)
                XCTAssertEqual(String(marks.prefix(4)), "kk n")
                XCTAssertEqual(Array(marks)[4 + lineBreak.utf16.count], second)
                XCTAssertEqual(String(marks.suffix(4)), "kk n")
            }
        }
        // A comment opened in a long line and closed two lines below.
        assertSameColors("js", "let a = 1; \(String(repeating: "y ", count: 5_000))/* c\nif 1\nif */ if 2")
    }
}

/// States of the scanner along the text: whatever was edited or asked for, colors are the same as from scratch.
final class SyntaxStateTests: XCTestCase {
    /// Tokens that touch and have the same kind as one: scans that start in different places may divide them differently.
    private func merged(_ tokens: [Token]) -> [Token] {
        var out: [Token] = []
        for t in tokens {
            if let last = out.last, last.kind == t.kind, NSMaxRange(last.range) == t.range.location {
                out[out.count - 1].range.length += t.range.length
            } else { out.append(t) }
        }
        return out
    }

    private func assertAsFromScratch(_ h: SyntaxHighlighter, _ ext: String, _ s: NSString, _ message: String = "",
                                     file: StaticString = #filePath, line: UInt = #line) {
        let all = NSRange(location: 0, length: s.length)
        let got = merged(h.tokens(in: s, range: all)), want = merged(highlighter(ext).tokens(in: s, range: all))
        guard got != want else { return }
        let i = zip(got, want).enumerated().first { $1.0 != $1.1 }?.offset ?? min(got.count, want.count)
        let g = i < got.count ? "\(got[i])" : "nothing", w = i < want.count ? "\(want[i])" : "nothing"
        XCTFail("\(ext) \(message): \(g) instead of \(w)", file: file, line: line)
    }

    private static let pieces: [String: [String]] = [
        "js": ["`", "${", "}", "{", "/*", "*/", "//", "'", "\"", "\\", "/", "\n", "if ", "x", "12", " ", "[", "+ "],
        "html": ["<script>", "</script>", "<style>", "</style>", "<!--", "-->", "<p a='", "'", ">", "`", "${", "}", "/*", "*/", "\n", "if ", "1"],
        "rs": ["/*", "*/", "r#\"", "\"#", "\"", "'", "'a", "\\", "//", "\n", "if ", "7", " "],
        "py": ["\"\"\"", "'''", "\"", "'", "\\", "#", "\n", "if ", "7", " "],
        "sql": ["/*", "*/", "--", "'", "\"", "\n", "select ", "7", " "],
    ]
    private static let filler: [String: String] = [
        "js": "const a = `t ${b + 1} if`; /* c */ let r = /x/g; // d\n",
        "html": "<p class=\"a\">text</p><!-- c -->\n<script>let s = `a${1}`;</script>\n",
        "rs": "let s = r#\"a\"#; /* c /* d */ */ let c = '\"'; // e\n",
        "py": "s = \"\"\"if\nelse\"\"\" + 'x' # c\n",
        "sql": "select 'a''b', 1 from t /* c */ -- d\n",
    ]

    func testColorsAfterRandomEditsAreAsFromScratch() {
        for (ext, pieces) in Self.pieces.sorted(by: { $0.key < $1.key }) {
            var random = Random(state: 7)
            let filler = Self.filler[ext]!, count = filler.utf16.count
            let text = NSMutableString(string: String(repeating: filler, count: 70_000 / count))
            let h = highlighter(ext)
            _ = h.tokens(in: text, range: NSRange(location: text.length - 10, length: 10))
            for i in 0..<40 {
                let nearAPoint = Int.random(in: 0...3, using: &random) * LexStateCache.step + Int.random(in: 0...40, using: &random)
                let at = i % 4 == 0 ? min(nearAPoint, text.length) : Int.random(in: 0...text.length, using: &random)
                let most = i % 9 == 0 ? 30_000 : 12
                let removed = Bool.random(using: &random) ? 0 : min(text.length - at, Int.random(in: 0...most, using: &random))
                var new = (0..<Int.random(in: 0...3, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
                if i % 11 == 5 { new += String(repeating: filler, count: 40_000 / count) }
                let n = new.utf16.count
                text.replaceCharacters(in: NSRange(location: at, length: removed), with: new)
                h.edited(in: text, range: NSRange(location: at, length: n), changeInLength: n - removed)
                assertAsFromScratch(h, ext, text, "edit \(i)")
            }
        }
    }

    /// The same with LF, CR and CRLF in one text; edits also split and join CRLF pairs.
    func testColorsAfterRandomEditsInMixedLineBreaksAreAsFromScratch() {
        let breaks = ["\n", "\r", "\r\n"]
        for (ext, pieces) in Self.pieces.sorted(by: { $0.key < $1.key }) {
            var random = Random(state: 5)
            let lines = Self.filler[ext]!.components(separatedBy: "\n").dropLast()
            var filler = ""
            for i in 0..<30 { for (k, l) in lines.enumerated() { filler += l + breaks[(i + k) % 3] } }
            let text = NSMutableString(string: String(repeating: filler, count: 70_000 / filler.utf16.count + 1))
            let h = highlighter(ext)
            _ = h.tokens(in: text, range: NSRange(location: text.length - 10, length: 10))
            let added = pieces.filter { $0 != "\n" } + breaks + breaks + ["\\\r\n"]
            for i in 0..<60 {
                let nearAPoint = Int.random(in: 0...3, using: &random) * LexStateCache.step + Int.random(in: 0...40, using: &random)
                var at = i % 4 == 0 ? min(nearAPoint, text.length) : Int.random(in: 0...text.length, using: &random)
                // Every third edit is right between the CR and the LF of the next pair.
                if i % 3 == 0 {
                    let pair = text.range(of: "\r\n", options: .literal, range: NSRange(location: at, length: text.length - at))
                    if pair.location != NSNotFound { at = pair.location + 1 }
                }
                let removed = Bool.random(using: &random) ? 0 : min(text.length - at, Int.random(in: 0...12, using: &random))
                let new = (0..<Int.random(in: 0...3, using: &random)).map { _ in added.randomElement(using: &random)! }.joined()
                let n = new.utf16.count
                text.replaceCharacters(in: NSRange(location: at, length: removed), with: new)
                h.edited(in: text, range: NSRange(location: at, length: n), changeInLength: n - removed)
                assertAsFromScratch(h, ext, text, "edit \(i)")
            }
        }
    }

    /// Paragraph by paragraph, as the layout asks, also inside of multi-line constructs.
    func testColorsByParagraphsAreAsOfTheWholeRange() {
        let opened = [
            "js": "`a\nif ${ {\n1 } /* x\ny */ }\n`", "html": "<script>`\n${\n1}</script>\n<p a='\nb'>",
            "rs": "/* /*\nif */\n*/ \"a\nif\"", "py": "'''\nif\n'''", "sql": "'a\nif\n'",
        ]
        for (ext, filler) in Self.filler {
            let s = String(repeating: filler + opened[ext]! + "\n", count: 250) as NSString
            let h = highlighter(ext)
            let all = NSRange(location: 0, length: s.length)
            var parts: [Token] = []
            s.enumerateSubstrings(in: all, options: [.byParagraphs, .substringNotRequired]) { _, _, paragraph, _ in
                parts += h.tokens(in: s, range: paragraph)
            }
            XCTAssertEqual(merged(highlighter(ext).tokens(in: s, range: all)), merged(parts), ext)
        }
    }

    /// Nesting is a part of the state: inside `${` one more brace changes what the later ones close.
    func testNestingIsComparedAfterAnEdit() {
        let body = String(repeating: "x + 1;\n", count: 6_000)
        let js = NSMutableString(string: "let a = `${ \(body)} if ` + 2;\n\(body)")
        let h = highlighter("js")
        _ = h.tokens(in: js, range: NSRange(location: js.length - 1, length: 1))
        let word = js.range(of: "if").location
        XCTAssertEqual(colors(of: h, js)[word], "s")
        js.insert("{", at: 12)
        h.edited(in: js, range: NSRange(location: 12, length: 1), changeInLength: 1)
        assertAsFromScratch(h, "js", js)
        XCTAssertEqual(colors(of: h, js)[word + 1], "k", "the brace closes the new one, not the template")
    }

    /// The same text is markup or, after `<script>`, code.
    func testScriptTagChangesTheStateBelow() {
        let body = String(repeating: "x + 1;\n", count: 6_000)
        let html = NSMutableString(string: "<p>\(body)")
        let h = highlighter("html")
        XCTAssertFalse(colors(of: h, html).contains("n"), "numbers of a text have no color")
        html.replaceCharacters(in: NSRange(location: 0, length: 3), with: "<script>")
        h.edited(in: html, range: NSRange(location: 0, length: 8), changeInLength: 5)
        assertAsFromScratch(h, "html", html)
        XCTAssertEqual(colors(of: h, html).suffix(3), ["n", " ", " "], "but in a script they do")
    }

    /// Jump to the end of a big file, wait for the background scan; the same after opening and closing a comment at the top.
    func testBackgroundScanMakesTheEndOfABigFileExact() {
        let line = "let a = 'x'; // if\n"
        let s = NSMutableString(string: "/* open\n" + String(repeating: line, count: 2_400_000 / line.utf16.count))
        let h = highlighter("js")
        var end: NSRange { NSRange(location: s.length - 3_000, length: 3_000) }
        func isComment() -> Bool { h.tokens(in: s, range: end) == [Token(range: end, kind: .comment)] }
        func waitForScan() {
            let filled = expectation(description: "scan")
            h.onFilled = { filled.fulfill() }
            if h.source == nil { h.source = { s } }
            wait(for: [filled], timeout: 60)
            XCTAssertTrue(h.isComplete)
        }
        XCTAssertFalse(isComment(), "too far from the start: a guess by the text above")
        waitForScan()
        XCTAssertTrue(isComment())

        s.deleteCharacters(in: NSRange(location: 0, length: 2))
        h.edited(in: s, range: NSRange(location: 0, length: 0), changeInLength: -2)
        XCTAssertFalse(h.isComplete)
        waitForScan()
        XCTAssertEqual(h.tokens(in: s, range: end).last { $0.kind == .keyword }.map { s.substring(with: $0.range) }, "let")

        s.insert("/*", at: 0)
        h.edited(in: s, range: NSRange(location: 0, length: 2), changeInLength: 2)
        waitForScan()
        XCTAssertTrue(isComment())
    }

    /// An edit during the background scan: its result is out of date and is not used.
    func testEditCancelsTheBackgroundScan() {
        let s = NSMutableString(string: String(repeating: "let a = 'x'; // if\n", count: 40_000))
        let h = highlighter("js")
        _ = h.tokens(in: s, range: NSRange(location: 0, length: 10))
        let filled = expectation(description: "scan")
        filled.assertForOverFulfill = true
        h.onFilled = { filled.fulfill() }
        h.source = { s }
        RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        s.insert("/*", at: 0)
        h.edited(in: s, range: NSRange(location: 0, length: 2), changeInLength: 2)
        wait(for: [filled], timeout: 60)
        XCTAssertEqual(h.tokens(in: s, range: NSRange(location: s.length - 50, length: 50)).map(\.kind), [.comment])
    }

    func testOrdinaryTypingNeedsNoNewScan() {
        let s = NSMutableString(string: String(repeating: "function f() { return `a` } // if\n", count: 10_000))
        let h = highlighter("js")
        _ = h.tokens(in: s, range: NSRange(location: s.length - 1, length: 1))
        XCTAssertTrue(h.isComplete)
        for (i, c) in ["{", "\n", "x", "\"", "/"].enumerated() {
            s.insert(c, at: 50_000 + i)
            h.edited(in: s, range: NSRange(location: 50_000 + i, length: 1), changeInLength: 1)
            XCTAssertTrue(h.isComplete, c)
        }
    }

    func testLongLinesHaveNoColors() {
        let longest = SyntaxHighlighter.longestLine
        for (length, second) in [(longest, "k"), (longest + 1, " ")] as [(Int, Character)] {
            let s = "if 1\nif \(String(repeating: "x", count: length - 3))\nif 2" as NSString
            let marks = colors(of: highlighter("js"), s)
            XCTAssertEqual(String(marks.prefix(4)), "kk n")
            XCTAssertEqual(marks[5], second)
            XCTAssertEqual(String(marks.suffix(4)), "kk n")
        }
    }

    /// AC-34: a comment opened in a long line and closed two lines below.
    func testLinesAfterALongOneKnowWhatItOpened() {
        let s = "let a = 1; \(String(repeating: "y ", count: 5_000))/* c\nif 1\nif */ if 2" as NSString
        let start = s.range(of: "\n").location + 1
        let marks = colors(of: highlighter("js"), s)
        XCTAssertEqual(String(marks[start...]), "cccccccccc kk n")
        XCTAssertEqual(Set(marks[..<(start - 1)]), [" "])
        // The layout asks for a piece of the long line and for the line after it.
        let h = highlighter("js")
        XCTAssertEqual(h.tokens(in: s, range: NSRange(location: 4_000, length: 2_000)), [])
        let next = NSRange(location: start, length: 4)
        XCTAssertEqual(h.tokens(in: s, range: next), [Token(range: next, kind: .comment)])
    }

    /// Steps of the scanner are short even if a "word" or a string is not; its end is still found.
    func testVeryLongTokens() {
        for (head, tail, mark) in [("", " if", "k"), ("'", "' if", "k"), ("/*", "*/ if", "k"), ("`${", "} if`", "s"), ("1", " if", "k")] as [(String, String, Character)] {
            let s = "\n\(head)\(String(repeating: "a", count: 100_000))\(tail)\n" as NSString
            let h = highlighter("js")
            var lexer = Lexer(Lexer.grammars(for: h.language), text: s, position: 0, state: LexState())
            defer { lexer.free() }
            lexer.collect(to: s.length)
            let word = s.range(of: "if").location
            let kind = lexer.tokens.first { NSLocationInRange(word, $0.range) }?.kind
            XCTAssertEqual(kind, mark == "k" ? .keyword : .string, head)
        }
    }
}
