import XCTest
@testable import ZNotesCore

final class EncodingRepairTests: XCTestCase {
    private let newEncodings: [TextEncoding] = [.cp866, .macCyrillic, .iso88595, .windows1252, .iso88591]

    // FR-36, FR-38: every byte survives a round trip.
    func testBytesWithoutLineBreaksRoundTripExactly() throws {
        let data = Data((0...255).filter { $0 != 0x0A && $0 != 0x0D }.map(UInt8.init))
        for encoding in TextEncoding.allCases where encoding.isSingleByte {
            let decoded = try TextCodec.decode(data, forced: encoding)
            let saved = try TextCodec.encode(decoded.text, encoding: encoding, hasBOM: false, lineEnding: .lf)
            XCTAssertEqual(saved, data, "\(encoding)")
            XCTAssertTrue(TextCodec.canEncode(decoded.text, as: encoding))
        }
    }

    func testWindows1252UndefinedBytesAreKept() throws {
        let data = Data([0x81, 0x8D, 0x8F, 0x90, 0x9D, 0x80, 0x99])
        let decoded = try TextCodec.decode(data, forced: .windows1252)
        XCTAssertEqual(decoded.text, "\u{81}\u{8D}\u{8F}\u{90}\u{9D}€™")
        XCTAssertEqual(try TextCodec.encode(decoded.text, encoding: .windows1252, hasBOM: false, lineEnding: .lf), data)
    }

    // AC-25
    func testCP866RoundTrip() throws {
        let data = Data([0x8F, 0xE0, 0xA8, 0xA2, 0xA5, 0xE2])
        let decoded = try TextCodec.decode(data, forced: .cp866)
        XCTAssertEqual(decoded.text, "Привет")
        XCTAssertEqual(try TextCodec.encode(decoded.text, encoding: .cp866, hasBOM: false, lineEnding: .lf), data)
    }

    func testISO88595AndMacCyrillic() throws {
        XCTAssertEqual(try TextCodec.decode(Data([0xBF, 0xE0, 0xD8]), forced: .iso88595).text, "При")
        XCTAssertEqual(try TextCodec.decode(Data([0x8F, 0xF0, 0xE8]), forced: .macCyrillic).text, "При")
        XCTAssertEqual(try TextCodec.decode(Data([0xE9, 0xA9]), forced: .iso88591).text, "é©")
    }

    func testNewEncodingsAreNeverAutoDetected() throws {
        let samples = ["Привет, мир! Съешь ещё этих мягких булок.", "Hello", "caf\u{E9}"]
        for sample in samples {
            for encoding in [TextEncoding.windows1251, .koi8r, .cp866] where TextCodec.canEncode(sample, as: encoding) {
                let data = try TextCodec.encode(sample, encoding: encoding, hasBOM: false, lineEnding: .lf)
                XCTAssertFalse(newEncodings.contains(try TextCodec.decode(data).encoding), "\(sample) \(encoding)")
            }
        }
    }

    func testMissingCharacterIsReportedWithItsPlace() {
        XCTAssertNil(TextCodec.firstUnencodable(in: "Привет", as: .utf8))
        XCTAssertNil(TextCodec.firstUnencodable(in: "Привет\nмир", as: .cp866))
        let found = TextCodec.firstUnencodable(in: "abc\n😀 Привет", as: .cp866)
        XCTAssertEqual(found?.scalar, "😀")
        XCTAssertEqual(found?.line, 2)
        XCTAssertEqual(found?.column, 1)
        XCTAssertEqual(found?.utf16Offset, 4)
        let latin = TextCodec.firstUnencodable(in: "caf\u{E9} и", as: .iso88591)
        XCTAssertEqual(latin?.scalar, "и")
        XCTAssertEqual(latin?.column, 6)
        XCTAssertFalse(TextCodec.canEncode("и", as: .windows1252))
    }

    func testMissingCharacterLineCountsCRAndCRLF() {
        for (text, line) in [("a\r😀", 2), ("a\r\n😀", 2), ("a\r\r😀", 3), ("a\n\r😀", 3), ("a\r\n\r\n😀", 3),
                             ("a\rb\nc\r\n😀", 4)] {
            let found = TextCodec.firstUnencodable(in: text, as: .cp866)
            XCTAssertEqual(found?.line, line, text.debugDescription)
            XCTAssertEqual(found?.column, 1, text.debugDescription)
            XCTAssertEqual(found?.utf16Offset, text.utf16.count - 2, text.debugDescription)
        }
        let found = TextCodec.firstUnencodable(in: "a\r\nбв😀", as: .cp866)
        XCTAssertEqual([found?.line, found?.column, found?.utf16Offset], [2, 3, 5])
    }

    // AC-24
    func testRepairUTF8ReadAsWindows1251() throws {
        let result = try MojibakeRepair.repair("РџСЂРёРІРµС‚", readAs: .windows1251, actual: .utf8)
        XCTAssertEqual(result, MojibakeRepair.Result(text: "Привет", unrecoverable: 0))
    }

    func testRepairOtherPairs() throws {
        let text = "Привет, мир"
        let cp866AsWin = try TextCodec.decode(TextCodec.encode(text, encoding: .cp866, hasBOM: false, lineEnding: .lf), forced: .windows1251).text
        XCTAssertNotEqual(cp866AsWin, text)
        XCTAssertEqual(try MojibakeRepair.repair(cp866AsWin, readAs: .windows1251, actual: .cp866).text, text)
        let koiAsWin = try TextCodec.decode(TextCodec.encode(text, encoding: .koi8r, hasBOM: false, lineEnding: .lf), forced: .windows1251).text
        XCTAssertEqual(try MojibakeRepair.repair(koiAsWin, readAs: .windows1251, actual: .koi8r).text, text)
        let utf8AsLatin = String(decoding: Data(text.utf8), as: UTF8.self)
        let latin = try TextCodec.decode(Data(utf8AsLatin.utf8), forced: .windows1252).text
        XCTAssertEqual(try MojibakeRepair.repair(latin, readAs: .windows1252, actual: .utf8).text, text)
    }

    func testRepairTextLiesInUTF16() throws {
        let data = Data("Привет".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        let wrong = try TextCodec.decode(data, forced: .windows1251).text
        XCTAssertEqual(try MojibakeRepair.repair(wrong, readAs: .windows1251, actual: .utf16LE).text, "Привет")
        let odd = try MojibakeRepair.repair("a", readAs: .windows1251, actual: .utf16LE)
        XCTAssertEqual(odd.unrecoverable, 1)
        let lone = Data([0x00, 0xD8, 0x41, 0x00]) // lone high surrogate, then "A"
        let loneText = try TextCodec.decode(lone, forced: .windows1251).text
        let result = try MojibakeRepair.repair(loneText, readAs: .windows1251, actual: .utf16LE)
        XCTAssertEqual(result, MojibakeRepair.Result(text: "\u{FFFD}A", unrecoverable: 1))
    }

    // AC-26, FR-40, FR-38: nothing is dropped silently.
    func testUnrecoverableCharactersAreCounted() throws {
        // «И» is D0 98; the undefined 0x98 was replaced by «?» on the way.
        let broken = try MojibakeRepair.repair("РџСЂР?РІРµС‚", readAs: .windows1251, actual: .utf8)
        XCTAssertEqual(broken.unrecoverable, 1)
        XCTAssertTrue(broken.text.hasPrefix("Пр\u{FFFD}"))
        let outside = try MojibakeRepair.repair("Пλ", readAs: .iso88595, actual: .iso88595)
        XCTAssertEqual(outside.unrecoverable, 1)
        XCTAssertEqual(outside.text, "П\u{FFFD}")
        let replacement = try MojibakeRepair.repair("\u{FFFD}\u{FFFD}", readAs: .windows1251, actual: .utf8)
        XCTAssertEqual(replacement.unrecoverable, 2)
        let invalid = try MojibakeRepair.repair("\u{E2}\u{E2}", readAs: .iso88591, actual: .utf8)
        XCTAssertEqual(invalid.unrecoverable, 2)
    }

    // FR-40: U+FFFD is lost text whatever the text was read as.
    func testReplacementCharacterIsCountedForUTF8AndUTF16Sources() throws {
        for readAs in [TextEncoding.utf8, .utf16LE, .utf16BE] {
            let result = try MojibakeRepair.repair("\u{FFFD}\u{FFFD}ab", readAs: readAs, actual: readAs)
            XCTAssertEqual(result, MojibakeRepair.Result(text: "\u{FFFD}\u{FFFD}ab", unrecoverable: 2), "\(readAs)")
        }
    }

    // FR-38: a file that cannot be saved back byte for byte is not opened.
    func testBrokenUnicodeFilesAreRejected() {
        let samples: [(Data, TextEncoding)] = [
            (Data([0x61, 0xC3, 0x28]), .utf8),
            (Data([0x00, 0xD8, 0x41, 0x00]), .utf16LE),
            (Data([0xD8, 0x00, 0x00, 0x41]), .utf16BE),
            (Data([0x41, 0x00, 0x42]), .utf16LE),
            (Data([0xFF, 0xFE, 0x41, 0x00, 0x42]), .utf16LE),
            (Data([0x00, 0x41, 0x42]), .utf16BE),
        ]
        for (data, encoding) in samples {
            XCTAssertThrowsError(try TextCodec.decode(data, forced: encoding), "\(encoding) \(Array(data))") {
                XCTAssertEqual($0 as? TextCodecError, .cannotDecode(encoding))
            }
        }
    }

    func testNormalTextGetsNoSuggestion() {
        for text in ["ПРИВЕТ МИР КАК ДЕЛА", "Grüße, straße", "café déjà vu", "Привет, PDF-файл"] {
            XCTAssertNil(MojibakeRepair.suggest(for: text), text)
        }
    }

    // IVZH-233: words without vowels made a lowercase reading, Windows-1251 → KOI8-R, look better.
    func testAbbreviationsGetNoSuggestion() {
        for text in ["ОАО «РЖД»", "ТВ, ПК, СМС", "ОАО «РЖД» И ПАО «МТС»", "ТВ, ПК, СМС и др.", "НДС", "СССР", "ИНН, КПП, ОГРН",
                     "ДОГОВОР ОАО РЖД", "ПРИКАЗ МВД РФ № 12", "ЖКХ, ЖЭК, ТСЖ", "ПН ВТ СР ЧТ ПТ СБ ВС", "ВХОД", "СТАРТ"] {
            XCTAssertNil(MojibakeRepair.suggest(for: text), text)
        }
    }

    /// Lowercase KOI8-R read as Windows-1251, and the other way round, is all capitals like the abbreviations.
    func testShortTextInCapitalsIsStillSuggested() throws {
        let pangram = "съешь ещё этих мягких французских булок"
        let samples: [(actual: TextEncoding, readAs: TextEncoding, texts: [String])] = [
            (.koi8r, .windows1251, ["привет", "мир", "договор", "как дела", "отчёт за год", "цех фарфор", pangram,
                                     "Цена 100 руб."]),
            (.windows1251, .koi8r, ["мир", "дом", "договор", "где мой кот", "отчёт за год", pangram,
                                     "Рецепт борща", "Конец"]),
        ]
        for (actual, readAs, texts) in samples {
            for text in texts {
                let data = try TextCodec.encode(text, encoding: actual, hasBOM: false, lineEnding: .lf)
                let wrong = try TextCodec.decode(data, forced: readAs).text
                XCTAssertEqual(MojibakeRepair.suggest(for: wrong), MojibakeRepair.Pair(readAs: readAs, actual: actual), text)
            }
        }
    }

    /// The abbreviations themselves are repaired when their bytes are valid UTF-8 or the wrong text is not Russian.
    func testGarbledAbbreviationsAreSuggested() throws {
        for text in ["ОАО «РЖД»", "ТВ, ПК, СМС"] {
            let utf8 = try TextCodec.decode(Data(text.utf8), forced: .windows1251).text
            XCTAssertEqual(MojibakeRepair.suggest(for: utf8), MojibakeRepair.Pair(readAs: .windows1251, actual: .utf8), text)
        }
    }

    func testUppercaseMojibakeIsStillSuggested() throws {
        let text = "привет мир, это обычный текст на русском языке"
        let koi = try TextCodec.encode(text, encoding: .koi8r, hasBOM: false, lineEnding: .lf)
        let wrong = try TextCodec.decode(koi, forced: .windows1251).text
        XCTAssertEqual(MojibakeRepair.suggest(for: wrong), MojibakeRepair.Pair(readAs: .windows1251, actual: .koi8r))
    }

    // IVZH-203: capitals used to lose to a lowercase reading of the same bytes, Windows-1251 → ISO-8859-5.
    func testUTF8CapitalsAreSuggested() throws {
        for text in ["ПРИВЕТ МИР КАК ДЕЛА", "ЩУКА", "ДОГОВОР № 15 ОТ 12.03.2024 Г.", "ЦЕХ ФАРФОР", "СЪЕШЬ ЕЩЁ ЭТИХ МЯГКИХ БУЛОК"] {
            for readAs in [TextEncoding.windows1251, .windows1252, .koi8r, .cp866, .macCyrillic] {
                let wrong = try TextCodec.decode(Data(text.utf8), forced: readAs).text
                XCTAssertEqual(MojibakeRepair.suggest(for: wrong), MojibakeRepair.Pair(readAs: readAs, actual: .utf8), "\(text) \(readAs)")
            }
        }
    }

    /// The byte 0x98 of «И» is often lost on the way. The right pair or none, but not a wrong one.
    func testUTF8CapitalsWithLostBytesGetNoWrongSuggestion() throws {
        let wrong = try TextCodec.decode(Data("ПРИВЕТ МИР КАК ДЕЛА".utf8), forced: .windows1251).text
        for lost in ["?", "\u{FFFD}", ""] {
            let pair = MojibakeRepair.suggest(for: wrong.replacingOccurrences(of: "\u{98}", with: lost))
            XCTAssertTrue(pair == nil || pair == MojibakeRepair.Pair(readAs: .windows1251, actual: .utf8), "\(lost) \(String(describing: pair))")
        }
    }

    func testSuggestionsForEveryCaseOfUsualText() throws {
        let text = "Министерство внутренних дел, отчёт за год"
        for actual in [TextEncoding.windows1251, .cp866, .koi8r, .macCyrillic, .iso88595] {
            let data = try TextCodec.encode(text, encoding: actual, hasBOM: false, lineEnding: .lf)
            let wrong = try TextCodec.decode(data, forced: .windows1252).text
            let pair = try XCTUnwrap(MojibakeRepair.suggest(for: wrong), "\(actual)")
            XCTAssertEqual(try MojibakeRepair.repair(wrong, readAs: pair.readAs, actual: pair.actual).text, text, "\(actual)")
        }
        for plain in [text, text.uppercased(), text.lowercased()] { XCTAssertNil(MojibakeRepair.suggest(for: plain), plain) }
    }

    func testEncodingsThatReadAFile() {
        let single = TextEncoding.allCases.filter(\.isSingleByte)
        XCTAssertEqual(TextCodec.encodings(thatRead: Data([0xFF, 0xFE, 0x41, 0x00, 0x42])), single)
        XCTAssertEqual(TextCodec.encodings(thatRead: Data("ab".utf8)), TextEncoding.allCases)
        XCTAssertEqual(TextCodec.encodings(thatRead: Data([0xEF, 0xBB, 0xBF, 0xC3, 0x28])), single)
        for encoding in single { XCTAssertNoThrow(try TextCodec.decode(Data((0...255).map(UInt8.init)), forced: encoding)) }
    }

    func testMissingCharacterSkipsWhatWindows1251CanStore() {
        let decomposed = "\u{438}\u{306}"
        let text = decomposed + " 😀"
        let found = TextCodec.firstUnencodable(in: text, as: .windows1251)
        XCTAssertTrue(TextCodec.canEncode(decomposed, as: .windows1251))
        XCTAssertEqual(found?.scalar, "😀")
    }

    func testRepairIsCancellable() async {
        let text = String(repeating: "РџСЂРёРІРµС‚ ", count: 100_000)
        let task = Task.detached { try MojibakeRepair.repair(text, readAs: .windows1251, actual: .utf8) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled work finished")
        } catch is CancellationError {}
        catch { XCTFail("\(error)") }
    }

    // FR-41
    func testSuggestsTheLikelyPair() throws {
        XCTAssertEqual(MojibakeRepair.suggest(for: "РџСЂРёРІРµС‚, РјРёСЂ! Р­С‚Рѕ РѕР±С‹С‡РЅС‹Р№ С‚РµРєСЃС‚."),
                       MojibakeRepair.Pair(readAs: .windows1251, actual: .utf8))
        let text = "Привет, мир! Это обычный текст на русском языке."
        let utf8AsLatin = try TextCodec.decode(Data(text.utf8), forced: .windows1252).text
        XCTAssertEqual(MojibakeRepair.suggest(for: utf8AsLatin), MojibakeRepair.Pair(readAs: .windows1252, actual: .utf8))
        let cp866AsWin = try TextCodec.decode(TextCodec.encode(text, encoding: .cp866, hasBOM: false, lineEnding: .lf), forced: .windows1251).text
        XCTAssertEqual(MojibakeRepair.suggest(for: cp866AsWin), MojibakeRepair.Pair(readAs: .windows1251, actual: .cp866))
        XCTAssertNil(MojibakeRepair.suggest(for: text))
        XCTAssertNil(MojibakeRepair.suggest(for: "plain ascii text"))
    }
}
