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
