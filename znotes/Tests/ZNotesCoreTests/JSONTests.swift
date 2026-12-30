import XCTest

@testable import ZNotesCore

final class JSONScannerTests: XCTestCase {
    private func error(_ text: String) -> JSONError? {
        do {
            try JSONScanner.check(text)
            return nil
        } catch {
            return error as? JSONError
        }
    }

    private func assert(_ text: String, _ kind: JSONError.Kind, _ offset: Int,
                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(error(text), JSONError(kind, at: offset), text.debugDescription, file: file, line: line)
    }

    func testValidTexts() {
        for text in [
            "{}", "[]", "0", "-0", "-12.50e+3", "1E5", "12345678901234567890", "\"\"", "true", "false", "null",
            " \t\r\n{ \"a\" : [ 1 , {} , [] ] } \r\n", #""\"\\\/\b\f\n\r\t\u0410\uD800""#,
            "\"привет 🙂 \u{2028}\u{7f}\"",
        ] {
            XCTAssertNil(error(text), text.debugDescription)
        }
    }

    func testRepeatedKeyIsNotAnError() {
        XCTAssertNil(error(#"{"a":1,"a":2}"#))
    }

    func testEmptyText() {
        assert("", .empty, 0)
        assert(" \r\n\t", .empty, 4)
    }

    func testTrailingComma() { // AC-13
        assert(#"{"a":1,}"#, .trailingComma, 6)
        assert("[1,\n]", .trailingComma, 2)
    }

    func testWhatRFC8259Forbids() { // FR-21
        assert("// a\n1", .comment, 0)
        assert("[1 /* a */]", .comment, 3)
        assert("{/**/}", .comment, 1)
        assert("1 // a", .comment, 2)
        assert("'a'", .singleQuote, 0)
        assert("{'a':1}", .singleQuote, 1)
        assert("NaN", .expectedValue, 0)
        assert("[Infinity]", .expectedValue, 1)
        assert("-Infinity", .invalidNumber, 0)
        assert("undefined", .expectedValue, 0)
        assert("\u{FEFF}{}", .expectedValue, 0)
        assert("\u{A0}1", .expectedValue, 0)
    }

    func testStructureErrors() {
        assert("{a:1}", .expectedKey, 1)
        assert(#"{"a":1,2}"#, .expectedKey, 7)
        assert(#"{"a" 1}"#, .expectedColon, 5)
        assert(#"{"a":}"#, .expectedValue, 5)
        assert("[,1]", .expectedValue, 1)
        assert("[1,,2]", .expectedValue, 3)
        assert("]", .expectedValue, 0)
        assert(#"{"a":]"#, .expectedValue, 5)
        assert("[1 2]", .expectedCommaOrBracket, 3)
        assert("[1}", .expectedCommaOrBracket, 2)
        assert(#"{"a":1 "b":2}"#, .expectedCommaOrBrace, 7)
        assert(#"{"a":1]"#, .expectedCommaOrBrace, 6)
        assert("{} {}", .trailingContent, 3)
        assert("1,", .trailingContent, 1)
        assert("[1]]", .trailingContent, 3)
    }

    func testUnexpectedEnd() {
        for text in ["[", "{", "[1", "[1,", #"{"a""#, #"{"a":"#, #"{"a":1"#, "[[]"] {
            assert(text, .unexpectedEnd, text.utf16.count)
        }
    }

    func testStringErrors() {
        assert(#""abc"#, .unterminatedString, 0)
        assert("{\"a\": \"b,\n\"c\": 1}", .unterminatedString, 6)
        assert("\"a\r\n\"", .unterminatedString, 0)
        assert("\"a\\", .unterminatedString, 0)
        assert("\"a\\\n\"", .unterminatedString, 0)
        assert("\"a\tb\"", .controlCharacter, 2)
        assert("\"\u{1}\"", .controlCharacter, 1)
        assert(#""\x""#, .invalidEscape, 1)
        assert(#""\u12G4""#, .invalidEscape, 1)
        assert(#""\u12""#, .invalidEscape, 1)
    }

    func testNumberErrors() {
        for text in ["01", "-", "-a", "1.", ".5", "+1", "1e", "1e+", "1.2.3", "2px", "1_000", "0x1F", "--1"] {
            assert(text, .invalidNumber, 0)
            assert("[\(text)]", .invalidNumber, 1)
        }
        for text in ["tru", "nulls", "True"] { assert(text, .expectedValue, 0) }
    }

    func testOffsetIsInUTF16() {
        let text = "{\"ключ 🙂\": 1,}"
        XCTAssertEqual(error(text)?.offset, (text as NSString).range(of: ",").location)
    }

    func testDepthOfAMillion() {
        let depth = 1_000_000
        let arrays = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        XCTAssertNil(error(arrays))
        XCTAssertNil(error(String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth)))
        assert(String(repeating: "[", count: depth), .unexpectedEnd, depth)
    }

    func testBridgedString() {
        let text = NSString(string: "{\"ключ\": [1, 2,]}") as String
        XCTAssertEqual(error(text), JSONError(.trailingComma, at: 14))
    }

    func testCancellation() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try JSONScanner.check("[1]")
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }
}

final class JSONFormatterTests: XCTestCase {
    private func format(_ text: String, _ indent: IndentStyle = .spaces(2), _ lineBreak: String = "\n") throws -> String {
        try JSONFormatter.format(text, indent: indent, lineBreak: lineBreak)
    }

    func testLayout() throws {
        XCTAssertEqual(try format(#"{"a":[1,true,{"b":null}],"c":{},"d":[ ],"e":{ "#
                                  + "\n" + #"}}"#), """
            {
              "a": [
                1,
                true,
                {
                  "b": null
                }
              ],
              "c": {},
              "d": [],
              "e": {}
            }
            """)
    }

    func testIndentAndLineBreakAreParameters() throws {
        XCTAssertEqual(try format("[[1]]", .tabs), "[\n\t[\n\t\t1\n\t]\n]")
        XCTAssertEqual(try format("[1,2]", .spaces(4), "\r\n"), "[\r\n    1,\r\n    2\r\n]")
        XCTAssertEqual(try format("[1]", .spaces(8), "\r"), "[\r        1\r]")
    }

    func testEmptyContainersAndScalarRoots() throws {
        for text in ["{}", "[]", "1.0", "-1e5", "\"a b\"", "true", "null"] {
            XCTAssertEqual(try format(text), text)
            XCTAssertEqual(try JSONFormatter.compact(text), text)
        }
    }

    func testFormatThenCompactGivesTheOriginal() throws { // AC-12
        let text = #"{"b":1.0,"a":12345678901234567890,"b":"\u0410"}"#
        let formatted = try format(text)
        XCTAssertEqual(formatted, """
            {
              "b": 1.0,
              "a": 12345678901234567890,
              "b": "\\u0410"
            }
            """)
        XCTAssertEqual(try JSONFormatter.compact(formatted), text)
    }

    func testOnlyWhitespaceBetweenElementsChanges() throws { // FR-17
        let text = "{ \"z \\n 🙂\" :\t\"  two  spaces  \" ,\r\n\"a\":[ 1E+5 , -0.0 ,\"\\/\" ] }"
        let compact = "{\"z \\n 🙂\":\"  two  spaces  \",\"a\":[1E+5,-0.0,\"\\/\"]}"
        XCTAssertEqual(try JSONFormatter.compact(text), compact)
        XCTAssertEqual(try JSONFormatter.compact(format(text, .tabs, "\r\n")), compact)
        XCTAssertEqual(try format(format(text)), try format(text))
    }

    func testWhitespaceAroundTheRootStays() throws {
        XCTAssertEqual(try format("\n [1] \r\n"), "\n [\n  1\n] \r\n")
        XCTAssertEqual(try JSONFormatter.compact("\t{ \"a\" : 1 }\n\n"), "\t{\"a\":1}\n\n")
    }

    func testInvalidTextThrows() { // AC-13
        XCTAssertThrowsError(try format(#"{"a":1,}"#)) {
            XCTAssertEqual($0 as? JSONError, JSONError(.trailingComma, at: 6))
        }
        XCTAssertThrowsError(try JSONFormatter.compact("[1] x")) {
            XCTAssertEqual($0 as? JSONError, JSONError(.trailingContent, at: 4))
        }
        XCTAssertThrowsError(try JSONFormatter.compact("  ")) {
            XCTAssertEqual($0 as? JSONError, JSONError(.empty, at: 2))
        }
    }

    func testResultLimit() throws {
        let exact = "[\n  1\n]\n"
        XCTAssertEqual(try JSONFormatter.format("[1]\n", indent: .spaces(2), lineBreak: "\n",
                                                resultLimit: exact.utf8.count), exact)
        XCTAssertThrowsError(try JSONFormatter.format("[1]\n", indent: .spaces(2), lineBreak: "\n",
                                                      resultLimit: exact.utf8.count - 1)) {
            XCTAssertEqual(($0 as? JSONError)?.kind, .resultTooLarge)
        }
    }

    func testDepthOfAMillion() throws {
        let depth = 1_000_000
        let text = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        XCTAssertEqual(try JSONFormatter.compact(text), text)
        // Formatted it would take terabytes: an error, before anything that large is allocated.
        XCTAssertThrowsError(try format(text)) {
            XCTAssertEqual(($0 as? JSONError)?.kind, .resultTooLarge)
        }
    }

    func testRandomValuesKeepTheirSignificantCharacters() throws {
        var random = TestRandom()
        let scalars = ["1", "-2.5e-3", "true", "null", "\"a,[b]{c}: d\"", "\"\\\"\"", "\"é🙂\""]
        func value(_ depth: Int) -> String {
            let space = [" ", "", "\n", "\r\n", "\t"].randomElement(using: &random)!
            switch depth < 4 ? Int.random(in: 0..<3, using: &random) : 0 {
            case 1:
                return "[" + space + (0..<Int.random(in: 0..<4, using: &random)).map { _ in value(depth + 1) }.joined(separator: ",") + space + "]"
            case 2:
                return "{" + space + (0..<Int.random(in: 0..<4, using: &random)).map { _ in "\"k\"" + space + ":" + value(depth + 1) }
                    .joined(separator: "," + space) + "}"
            default:
                return scalars.randomElement(using: &random)!
            }
        }
        for _ in 0..<500 {
            let text = value(0)
            let compact = try JSONFormatter.compact(text)
            let formatted = try format(text)
            XCTAssertEqual(try JSONFormatter.compact(formatted), compact, text)
            XCTAssertNoThrow(try JSONScanner.check(formatted))
        }
    }

    func testCancellation() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try JSONFormatter.compact("[1]")
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    /// Cancels the task it runs in once something is written.
    private struct CancellingOutput: JSONFormatter.Output {
        var count = 0
        private mutating func wrote(_ n: Int) {
            count += n
            withUnsafeCurrentTask { $0?.cancel() }
        }
        mutating func append(_: UInt8) { wrote(1) }
        mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) { wrote(bytes.count) }
        mutating func append(_ bytes: [UInt8], times: Int) { wrote(bytes.count * times) }
    }

    /// The input is shorter than the scanner's step, the output much longer.
    func testCancellationWhileWritingDeepNesting() async {
        let task = Task {
            var text = String(repeating: "[", count: 1_000) + String(repeating: "]", count: 1_000)
            try text.withUTF8 { bytes in
                var writer = JSONFormatter.Writer(input: bytes, output: CancellingOutput(),
                                                  layout: .init(indent: [0x20, 0x20], lineBreak: [0x0A]), limit: .max)
                try JSONScanner.walk(bytes, into: &writer)
            }
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }

    /// Cancels at the first bracket; the long string after it has no closing quote, so reading it to the end would
    /// report that instead.
    private struct CancellingSink: JSONSink {
        func open(_: UInt8, at _: Int) { withUnsafeCurrentTask { $0?.cancel() } }
        func close(_: UInt8, empty _: Bool, at _: Int) {}
        func comma(at _: Int) {}
        func colon() {}
        func scalar(_: Range<Int>) {}
    }

    func testCancellationInsideALongString() async {
        let task = Task {
            var text = "[\"" + String(repeating: "a", count: 4 * JSONScanner.cancellationStride)
            var sink = CancellingSink()
            try text.withUTF8 { try JSONScanner.walk($0, into: &sink) }
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }
}
