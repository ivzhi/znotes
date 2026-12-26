import Foundation
import XCTest

@testable import ZNotesCore

final class SnippetTests: XCTestCase {
    private func snippet(_ language: String, _ trigger: String) throws -> Snippet {
        try XCTUnwrap(Snippet.all(for: language).first { $0.trigger == trigger }, "\(language) \(trigger)")
    }

    private func fields(_ e: Snippet.Expansion) -> [String] { e.fields.map { (e.text as NSString).substring(with: $0) } }

    // AC-29: everything in the table of FR-45.
    func testEverySnippetOfTheRequirementIsThere() {
        let javaScript = ["function", "arrow", "if", "ifelse", "for", "forof", "while", "trycatch", "class", "import"]
        let expected = [
            "html": ["html", "link", "img", "ul", "table", "form", "script", "style"],
            "javascript": javaScript,
            "typescript": javaScript + ["interface", "type", "enum"],
            "rust": ["fn", "struct", "enum", "impl", "match", "iflet", "for", "modtest"],
            "go": ["func", "meth", "iferr", "for", "forr", "switch", "struct", "interface"],
            "python": ["def", "class", "if", "for", "while", "try", "with", "ifmain"],
            "sql": ["select", "join", "insert", "update", "delete", "create"],
        ]
        XCTAssertEqual(Snippet.languages, expected.keys.sorted())
        for (language, triggers) in expected {
            XCTAssertEqual(Snippet.all(for: language).map(\.trigger), triggers, language)
            XCTAssertNotNil(SyntaxLanguage.withID(language), language)
        }
    }

    func testEveryTriggerIsAWordAndEveryFieldIsRead() {
        for language in Snippet.languages {
            let words = WordCollector(language: .withID(language))
            for snippet in Snippet.all(for: language) {
                XCTAssertTrue(snippet.trigger.utf16.allSatisfy(words.isWordCharacter), snippet.trigger)
                let e = snippet.expand(unit: "  ")
                XCTAssertFalse(e.text.contains("$"), "\(language) \(snippet.trigger): \(e.text)")
                XCTAssertFalse(e.text.contains("\t"), "\(language) \(snippet.trigger)")
                XCTAssertLessThanOrEqual(e.end, e.text.utf16.count)
                // Fields do not overlap: each is changed by itself.
                let sorted = e.fields.sorted { $0.location < $1.location }
                for (a, b) in zip(sorted, sorted.dropFirst()) { XCTAssertLessThan(NSMaxRange(a), b.location, snippet.trigger) }
            }
        }
    }

    func testFieldsGoInTheOrderOfTheirNumbers() {
        let e = Snippet("x", "${2:b} 😀 ${1:a}${3}$0;").expand(unit: "\t")
        XCTAssertEqual(e.text, "b 😀 a;")
        XCTAssertEqual(fields(e), ["a", "b", ""])
        XCTAssertEqual(e.end, 6)
        XCTAssertEqual(Snippet("x", "a $ { $x }").expand(unit: "\t").text, "a $ { $x }")
        XCTAssertEqual(Snippet("x", "ab").expand(unit: "\t").end, 2)
    }

    // FR-44: the indent of the tab, from the current line, with the line breaks of the file.
    func testIndentAndLineBreaks() throws {
        let test = try snippet("rust", "modtest")
        let e = test.expand(indent: "  ", unit: "    ", lineEnding: "\r\n")
        XCTAssertEqual(e.text, "#[cfg(test)]\r\n  mod tests {\r\n      use super::*;\r\n\r\n      #[test]\r\n      fn it_works() {\r\n          \r\n      }\r\n  }")
        XCTAssertEqual(fields(e), ["it_works"])
        XCTAssertEqual((e.text as NSString).substring(to: e.end).components(separatedBy: "\r\n").last, "          ")
    }

    func testCapitalsOfSQLLeaveTheFields() throws {
        let e = try snippet("sql", "delete").expand(unit: "\t", uppercase: true)
        XCTAssertEqual(e.text, "DELETE FROM table_name\nWHERE condition;")
    }

    // MARK: AC-29, the code is right

    private func filled(_ language: String, _ trigger: String) throws -> String {
        try snippet(language, trigger).expand(unit: "\t").text
    }

    /// Runs a tool of the language on `source`; skips when it is not installed.
    private func check(_ tool: String, _ arguments: [String], file: String, _ source: String,
                       line: UInt = #line) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-snippet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try source.write(to: folder.appendingPathComponent(file), atomically: true, encoding: .utf8)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments + [file]
        process.currentDirectoryURL = folder
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus == 127 { throw XCTSkip("\(tool) is not installed") }
        XCTAssertEqual(process.terminationStatus, 0, "\(said)\n\(source)", line: line)
    }

    func testJavaScriptIsAccepted() throws {
        // Every one alone in a module: `import` stands only at the top.
        for s in Snippet.all(for: "javascript") {
            try check("node", ["--check"], file: "a.mjs", s.expand(unit: "  ").text)
        }
    }

    func testPythonIsAccepted() throws {
        for s in Snippet.all(for: "python") {
            try check("python3", ["-I", "-m", "py_compile"], file: "a.py", s.expand(unit: "    ").text)
        }
    }

    func testGoIsAccepted() throws {
        let top = try ["func", "meth", "struct", "interface"].map { try filled("go", $0) }
        let inside = try ["iferr", "for", "forr", "switch"].map { try filled("go", $0) }
        try check("gofmt", ["-e"], file: "a.go",
                  "package main\n\n" + top.joined(separator: "\n\n") + "\n\nfunc body() {\n" + inside.joined(separator: "\n") + "\n}\n")
    }

    func testRustIsAccepted() throws {
        // Parsed only: the names of the fields are not declared anywhere.
        let top = try ["fn", "struct", "enum", "impl", "modtest"].map { try filled("rust", $0) }
        let inside = try ["match", "iflet", "for"].map { try filled("rust", $0) }
        let source = "mod a {\n" + top[0] + "\n}\nmod b {\n" + top[1] + "\n}\nmod c {\n" + top[2] + "\n}\n"
            + top[3] + "\n" + top[4] + "\nfn body() {\n" + inside.joined(separator: "\n") + "\n}\n"
        try check("rustfmt", ["--edition", "2021", "--config", "max_width=1000,hard_tabs=true", "--color", "never",
                              "--emit", "stdout"], file: "a.rs", source)
    }

    func testSQLIsAccepted() throws {
        let script = """
        import sqlite3, sys
        db = sqlite3.connect(":memory:")
        db.executescript("create table table_name(columns, column_name, condition, left_id, right_id);"
                         "create table other(x);")
        text = open(sys.argv[1]).read().split("\\n----\\n")
        for statement in text[:-1]:
            db.execute("explain " + statement, [])
        db.execute("explain select 1 from other " + text[-1], [])
        """
        let statements = try ["select", "insert", "update", "delete"].map { try filled("sql", $0) }
            .map { $0.replacingOccurrences(of: "(value)", with: "(1)").replacingOccurrences(of: "= value", with: "= 1") }
        let create = try filled("sql", "create").replacingOccurrences(of: "table_name", with: "made")
        let join = try filled("sql", "join")
        try check("python3", ["-I", "-c", script], file: "a.sql",
                  (statements + [create, join]).joined(separator: "\n----\n"))
    }

    func testTypeScriptIsAccepted() throws {
        // Syntax only: the names of the fields are not declared anywhere.
        for s in Snippet.all(for: "typescript") {
            try check("tsc", ["--noEmit", "--noCheck"], file: "a.ts", s.expand(unit: "  ").text)
        }
    }

    func testEveryHTMLElementIsClosed() throws {
        let tag = try NSRegularExpression(pattern: "<(/?)([a-zA-Z][a-zA-Z0-9]*)[^<>]*>")
        for s in Snippet.all(for: "html") {
            let text = s.expand(unit: "\t").text as NSString
            var open: [String] = []
            for m in tag.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
                let name = text.substring(with: m.range(at: 2))
                if m.range(at: 1).length == 1 {
                    XCTAssertEqual(open.popLast(), name, s.trigger)
                } else if !HTMLTags.void.contains(name) {
                    open.append(name)
                }
            }
            XCTAssertEqual(open, [], s.trigger)
        }
    }

    // MARK: HTML tags

    private func closing(_ marked: String) -> String? {
        let at = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "") as NSString
        return HTMLTags.closingTag(in: text, greaterThanAt: at - 1, scanner: SyntaxHighlighter(language: .withID("html")!))
    }

    // FR-46, AC-28
    func testClosingTag() {
        XCTAssertEqual(closing("<div>|"), "</div>")
        XCTAssertEqual(closing("<p>x</p>\n<my-element class=\"a>b\" data-x = '<i>'>|"), "</my-element>")
        XCTAssertEqual(closing("<DIV\n  id=a>|"), "</DIV>")
        XCTAssertEqual(closing("<script>|"), "</script>")
        XCTAssertEqual(closing("<style media=\"all\">|"), "</style>")
        for name in ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr", "BR"] {
            XCTAssertNil(closing("<\(name)>|"), name)
            XCTAssertNil(closing("<\(name) a=\"1\">|"), name)
        }
        XCTAssertNil(closing("<div/>|"))
        XCTAssertNil(closing("<div />|"))
        XCTAssertNil(closing("</div>|"))
        XCTAssertNil(closing("<!DOCTYPE html>|"))
        XCTAssertNil(closing("<?xml version=\"1.0\"?>|"))
        XCTAssertNil(closing("<div title=\">|"))
        XCTAssertNil(closing("<!-- <div>|"))
        XCTAssertNil(closing("a >|"))
        XCTAssertNil(closing("<div></div> ->|"))
        XCTAssertNil(closing("<script>if (a<b && c>|"))
        XCTAssertNil(closing("<script>x = \"<div>|"))
        XCTAssertNil(closing("<style>a>|"))
    }

    func testNoSecondClosingTag() {
        // `>` typed again after an attribute was added: the closing tag of the first time is still there.
        XCTAssertNil(closing("<div class=\"a\">|</div>"))
        XCTAssertNil(closing("<DIV>|\n  <p>x</p>\n</div>"))
        XCTAssertNil(closing("<ul><li></li></ul>\n<ul class=\"a\">|<li></li></ul>"))
        XCTAssertNil(closing("<div>\n  <div>|</div>\n</div>"))
        XCTAssertNil(closing("<script defer>|\n</script>"))
        // Nested: the closing tag on the right belongs to the outer one.
        XCTAssertEqual(closing("<div><div>|</div>"), "</div>")
        XCTAssertEqual(closing("<div>\n  <div>|\n</DIV>"), "</div>")
        // Closing tags that belong to elements further on, other names, comments and scripts do not count.
        XCTAssertEqual(closing("<div>|\n<div></div>"), "</div>")
        XCTAssertEqual(closing("<div>|</span></divx>"), "</div>")
        XCTAssertEqual(closing("<div>|<!-- </div> -->"), "</div>")
        XCTAssertEqual(closing("<div>|<script>x = \"</div>\"</script>"), "</div>")
        XCTAssertEqual(closing("</div>\n<div>|"), "</div>")
        XCTAssertEqual(closing("<div/><div>|<div/>"), "</div>")
    }

    // The outer tag is farther back than a tag is looked for: the nested one is still closed.
    func testNestedTagInABigFileIsClosed() {
        let filler = String(repeating: "<p>text</p>\n", count: 3_000)
        XCTAssertEqual(closing("<div>\n" + filler + "<div>|\n</div>"), "</div>")
        XCTAssertNil(closing(filler + "<div>|</div>"))
        // Too far to pair the tags: closed as if nothing followed.
        let huge = String(repeating: filler, count: 8)
        XCTAssertEqual(closing(huge + "<div>|</div>"), "</div>")
    }

    func testCodeGoesBetweenTagsOnly() {
        func markup(_ marked: String) -> Bool {
            let at = (marked as NSString).range(of: "|").location
            let text = marked.replacingOccurrences(of: "|", with: "") as NSString
            return HTMLTags.isMarkup(in: text, at: at, scanner: SyntaxHighlighter(language: .withID("html")!))
        }
        XCTAssertTrue(markup("|ul"))
        XCTAssertTrue(markup("<body>\n  |ul"))
        XCTAssertTrue(markup("<br/>|ul"))
        XCTAssertTrue(markup("<script>a</script> |ul"))
        XCTAssertFalse(markup("<|ul"))
        XCTAssertFalse(markup("</|ul"))
        XCTAssertFalse(markup("<div |style"))
        XCTAssertFalse(markup("<div a=1 |style"))
        XCTAssertFalse(markup("<script>\n |for"))
        XCTAssertFalse(markup("<style>\n |ul"))
        // The `<script>` or `<style>` is farther back than a tag is looked for.
        let code = String(repeating: "let a = 1;\n", count: 2_000)
        XCTAssertFalse(markup("<script>\n" + code + "|table"))
        XCTAssertFalse(markup("<style>\n" + code + "|ul"))
        XCTAssertTrue(markup("<script>\n" + code + "</script>\n|ul"))
    }
}
