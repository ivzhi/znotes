import XCTest
@testable import ZNotesCore

final class TextCodecTests: XCTestCase {
    let russian = "Съешь же ещё этих мягких французских булок, да выпей чаю.\nВторая строка: ёлка, ЁЖ, «кавычки» — тире.\n"

    private func bytes(_ text: String, _ enc: TextEncoding, bom: Bool, _ le: LineEnding) throws -> Data {
        try TextCodec.encode(text, encoding: enc, hasBOM: bom, lineEnding: le)
    }

    /// Open → save without edits must reproduce the file byte for byte.
    private func assertRoundTrip(_ data: Data, expect enc: TextEncoding, bom: Bool, le: LineEnding,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let decoded = try TextCodec.decode(data)
        XCTAssertEqual(decoded.encoding, enc, "encoding", file: file, line: line)
        XCTAssertEqual(decoded.hasBOM, bom, "BOM", file: file, line: line)
        XCTAssertEqual(decoded.lineEnding, le, "line ending", file: file, line: line)
        XCTAssertFalse(decoded.text.contains("\r"), "text is LF-normalized", file: file, line: line)
        let saved = try TextCodec.encode(decoded.text, encoding: decoded.encoding, hasBOM: decoded.hasBOM,
                                         lineEnding: decoded.lineEnding)
        XCTAssertEqual(saved, data, "byte-exact round trip", file: file, line: line)
    }

    func testUTF8RoundTripLFAndCRLF() throws {
        for le in LineEnding.allCases {
            try assertRoundTrip(try bytes(russian, .utf8, bom: false, le), expect: .utf8, bom: false, le: le)
            try assertRoundTrip(try bytes(russian, .utf8, bom: true, le), expect: .utf8, bom: true, le: le)
        }
    }

    func testWindows1251RoundTrip() throws {
        for le in LineEnding.allCases {
            try assertRoundTrip(try bytes(russian, .windows1251, bom: false, le), expect: .windows1251, bom: false, le: le)
        }
    }

    func testWindows1251UndefinedByte() throws {
        for count in [1, 3] {
            var data = try bytes("Привет", .windows1251, bom: false, .lf)
            data.append(Data(repeating: 0x98, count: count))
            data.append(try bytes("мир!", .windows1251, bom: false, .lf))
            let expected = "Привет" + String(repeating: "\u{0098}", count: count) + "мир!"
            try assertRoundTrip(data, expect: .windows1251, bom: false, le: .lf)
            XCTAssertEqual(try TextCodec.decode(data).text, expected)
            XCTAssertEqual(try TextCodec.decode(data, forced: .windows1251).text, expected)
            XCTAssertTrue(TextCodec.canEncode(expected, as: .windows1251))
        }
    }

    func testWindows1251EditPreservesUndefinedBytes() throws {
        var data = Data([0x98]) + (try bytes("строка 1", .windows1251, bom: false, .lf)) + Data([0x98])
        let decoded = try TextCodec.decode(data)
        let edited = decoded.text.replacingOccurrences(of: "1", with: "2")
        data[data.count - 2] = 0x32
        XCTAssertEqual(try bytes(edited, decoded.encoding, bom: false, .lf), data)
    }

    func testWindows1251UndefinedByteDoesNotAllowLossyEncoding() {
        let text = "\u{0098}🙂"
        XCTAssertFalse(TextCodec.canEncode(text, as: .windows1251))
        XCTAssertThrowsError(try bytes(text, .windows1251, bom: false, .lf)) {
            XCTAssertEqual($0 as? TextCodecError, .cannotEncode(.windows1251))
        }
    }

    func testKOI8RLessThanOrEqual() throws {
        let data = try bytes("значение ", .koi8r, bom: false, .lf) + Data([0x98])
        try assertRoundTrip(data, expect: .koi8r, bom: false, le: .lf)
        XCTAssertEqual(try TextCodec.decode(data).text, "значение ≤")
    }

    func testKOI8RRoundTrip() throws {
        // KOI8-R has no guillemets or em dash.
        let koiText = "Съешь же ещё этих мягких французских булок, да выпей чаю.\nВторая строка: ёлка, ЁЖ, \"кавычки\" - дефис.\n"
        for le in LineEnding.allCases {
            try assertRoundTrip(try bytes(koiText, .koi8r, bom: false, le), expect: .koi8r, bom: false, le: le)
        }
    }

    func testUTF16RoundTrip() throws {
        for le in [LineEnding.lf, .crlf] {
            try assertRoundTrip(try bytes(russian, .utf16LE, bom: true, le), expect: .utf16LE, bom: true, le: le)
            try assertRoundTrip(try bytes(russian, .utf16BE, bom: true, le), expect: .utf16BE, bom: true, le: le)
            try assertRoundTrip(try bytes(russian, .utf16LE, bom: false, le), expect: .utf16LE, bom: false, le: le)
        }
    }

    func testShortCyrillicWordsAreDetected() throws {
        XCTAssertEqual(try TextCodec.decode(try bytes("Привет, мир\n", .windows1251, bom: false, .lf)).encoding, .windows1251)
        XCTAssertEqual(try TextCodec.decode(try bytes("Привет, мир\n", .koi8r, bom: false, .lf)).encoding, .koi8r)
        XCTAssertEqual(try TextCodec.decode(try bytes("Привет, мир\n", .windows1251, bom: false, .lf)).text, "Привет, мир\n")
    }

    func testEditThenSaveKeepsEncodingAndEndings() throws {
        let original = try bytes("строка 1\nстрока 2\n", .windows1251, bom: false, .crlf)
        var d = try TextCodec.decode(original)
        d.text += "строка 3\n"
        let saved = try TextCodec.encode(d.text, encoding: d.encoding, hasBOM: d.hasBOM, lineEnding: d.lineEnding)
        XCTAssertEqual(saved, try bytes("строка 1\nстрока 2\nстрока 3\n", .windows1251, bom: false, .crlf))
    }

    func testNoTrailingNewlineIsPreserved() throws {
        let data = Data("a\r\nb".utf8)
        try assertRoundTrip(data, expect: .utf8, bom: false, le: .crlf)
    }

    func testASCIIUsesDefaultEncoding() throws {
        XCTAssertEqual(try TextCodec.decode(Data("plain\n".utf8), defaultEncoding: .windows1251).encoding, .windows1251)
        XCTAssertEqual(try TextCodec.decode(Data("plain\n".utf8)).encoding, .utf8)
    }

    func testFileWithoutLineBreaksUsesDefaultEnding() throws {
        XCTAssertEqual(try TextCodec.decode(Data("x".utf8), defaultLineEnding: .crlf).lineEnding, .crlf)
    }

    func testMixedLineEndingsAreReported() throws {
        let d = try TextCodec.decode(Data("a\r\nb\r\nc\n".utf8))
        XCTAssertEqual(d.lineEnding, .crlf)
        XCTAssertTrue(d.mixedLineEndings)
        XCTAssertEqual(d.text, "a\nb\nc\n")
    }

    func testUnencodableCharactersThrow() {
        XCTAssertThrowsError(try TextCodec.encode("emoji 🙂", encoding: .windows1251, hasBOM: false, lineEnding: .lf))
        XCTAssertFalse(TextCodec.canEncode("日本", as: .koi8r))
        XCTAssertTrue(TextCodec.canEncode("ёж", as: .koi8r))
    }

    func testForcedEncodingReinterprets() throws {
        let data = try bytes("Привет", .koi8r, bom: false, .lf)
        XCTAssertEqual(try TextCodec.decode(data, forced: .koi8r).text, "Привет")
        XCTAssertNotEqual(try TextCodec.decode(data, forced: .windows1251).text, "Привет")
    }

    func testFilesOnDiskRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-codec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (enc, le) in [(TextEncoding.utf8, LineEnding.lf), (.utf8, .crlf), (.windows1251, .lf), (.windows1251, .crlf)] {
            let url = dir.appendingPathComponent("\(enc.rawValue)-\(le.rawValue).txt")
            let original = try bytes(russian, enc, bom: false, le)
            try original.write(to: url)
            let d = try TextCodec.decode(try Data(contentsOf: url))
            try AtomicFile.write(try TextCodec.encode(d.text, encoding: d.encoding, hasBOM: d.hasBOM, lineEnding: d.lineEnding), to: url)
            XCTAssertEqual(try Data(contentsOf: url), original, "\(enc) \(le)")
        }
    }
}

/// Line endings kept as they are: what the app will use when it stops normalizing them.
final class LineEndingCodecTests: XCTestCase {
    private let samples = ["a\nb\n", "a\rb\r", "a\r\nb\r\n", "a\r\nb\nc\rd", "\r\r\n\n\r", "без переводов", ""]

    func testPreservingDecodeAndEncodeKeepEveryByte() throws {
        for text in samples {
            for encoding in [TextEncoding.utf8, .utf16LE, .utf16BE, .windows1251] {
                let data = try TextCodec.encode(text, encoding: encoding, hasBOM: false, lineEnding: .lf,
                                                preservingLineEndings: true)
                let decoded = try TextCodec.decode(data, forced: encoding, preservingLineEndings: true)
                XCTAssertEqual(Array(decoded.text.utf16), Array(text.utf16), "\(encoding) \(Array(text.utf8))")
                for ending in LineEnding.allCases {
                    XCTAssertEqual(try TextCodec.encode(decoded.text, encoding: encoding, hasBOM: false,
                                                        lineEnding: ending, preservingLineEndings: true), data)
                }
            }
        }
        let mixed = Data("\u{FEFF}a\r\nb\nc\rd".utf8)
        let decoded = try TextCodec.decode(mixed, preservingLineEndings: true)
        XCTAssertTrue(decoded.mixedLineEndings)
        XCTAssertEqual(try TextCodec.encode(decoded.text, encoding: .utf8, hasBOM: true, lineEnding: .lf,
                                            preservingLineEndings: true), mixed)
    }

    func testNormalizingIsStillTheDefault() throws {
        let decoded = try TextCodec.decode(Data("a\r\nb\nc\rd".utf8))
        XCTAssertEqual(decoded.text, "a\nb\nc\nd")
        XCTAssertEqual(try TextCodec.encode("a\r\nb\nc", encoding: .utf8, hasBOM: false, lineEnding: .cr),
                       Data("a\rb\rc".utf8))
    }

    func testConversionMakesEveryBreakTheSame() {
        for text in samples {
            for ending in LineEnding.allCases {
                let expected = TextCodec.normalizeLineEndings(text).replacingOccurrences(of: "\n", with: ending.sequence)
                XCTAssertEqual(TextCodec.convertLineEndings(text, to: ending).map { Array($0.utf8) }, Array(expected.utf8),
                               "\(ending) \(Array(text.utf8))")
            }
        }
        // A pair on the border of two steps stays one break.
        for shift in -2...1 {
            let head = String(repeating: "x", count: TextCodec.conversionStep + shift)
            XCTAssertEqual(TextCodec.convertLineEndings(head + "\r\ny", to: .lf), head + "\ny", "\(shift)")
        }
    }

    func testConversionOf50MBCanBeCancelled() {
        let text = String(repeating: "строка\r\nline\nlast\r", count: 50 * 1024 * 1024 / 24)
        let size = text.utf8.count
        XCTAssertGreaterThan(size, 49 * 1024 * 1024)
        var asked = 0
        XCTAssertNil(TextCodec.convertLineEndings(text, to: .lf) { asked += 1; return asked == 3 })
        XCTAssertEqual(asked, 3, "nothing is done after the answer")
        XCTAssertEqual(text.utf8.count, size)
        XCTAssertTrue(text.hasPrefix("строка\r\nline\nlast\r"), "the source text is untouched")

        asked = 0
        XCTAssertNotNil(TextCodec.convertLineEndings(text, to: .lf) { asked += 1; return false })
        XCTAssertGreaterThan(asked, size / TextCodec.conversionStep, "it asks all the way through")
        let last = asked
        asked = 0
        XCTAssertNil(TextCodec.convertLineEndings(text, to: .lf) { asked += 1; return asked == last },
                     "even the last question cancels")
    }

    func testSelectionMovesFromNormalizedText() {
        let text = "a\r\nbb\nc\r\r\nd🙂\r\n"
        let normalized = TextCodec.normalizeLineEndings(text) as NSString
        for location in 0...normalized.length {
            for length in 0...(normalized.length - location) {
                let moved = TextCodec.selection([location, length], fromLFTo: text)
                let part = (text as NSString).substring(with: NSRange(location: moved[0], length: moved[1]))
                let before = normalized.substring(with: NSRange(location: location, length: length))
                XCTAssertEqual(TextCodec.normalizeLineEndings(part), before, "\(location) \(length)")
            }
        }
        XCTAssertEqual(TextCodec.selection([2, 2], fromLFTo: "a\r\nbb"), [3, 2])
        XCTAssertEqual(TextCodec.selection([9, 1], fromLFTo: "a\r\nb"), [10, 1])
        XCTAssertEqual(TextCodec.selection([], fromLFTo: text), [])
        XCTAssertEqual(TextCodec.selection([-1, 0], fromLFTo: text), [-1, 0])
        XCTAssertNoThrow(TextCodec.selection([Int.max, Int.max], fromLFTo: text))
    }
}
