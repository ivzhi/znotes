import Foundation
import XCTest
@testable import ZNotesCore

final class L10nTests: XCTestCase {
    private let german = LanguageTag("de")!
    private let hostile = "%@ {0} %d.txt"

    private var savedLanguage = L10n.language

    override func setUp() { savedLanguage = L10n.language }

    override func tearDown() {
        L10n.language = savedLanguage
        L10n.catalog = nil
    }

    private func inEveryLanguage(_ body: () -> String) -> [String] {
        [LanguageTag.russian, .english, german].map { L10n.language = $0; return body() }
    }

    private func useGerman(_ entries: [String: L10nCatalog.Entry]) {
        L10n.language = german
        L10n.catalog = L10nCatalog(language: german, entries: entries)
    }

    // MARK: Templates

    func testTemplateKeepsValuesApart() {
        let text: LText = "\(1) of {n,m} \("x")!"
        XCTAssertEqual(text.template, "{0} of {n,m} {1}!")
        XCTAssertEqual(text.string, "1 of {n,m} x!")
        XCTAssertEqual(LTemplate.placeholders(text.template), [0, 1])
        XCTAssertEqual(LTemplate.fill("{1}, {0}, {1}, {, {}, {7}, {x}, {0", ["a", "b"]), "b, a, b, {, {}, {7}, {x}, {0")
        XCTAssertEqual(LTemplate.fill("{0}{1}", ["{1}", "{0}"]), "{1}{0}", "values are not read as templates")
        XCTAssertEqual(LTemplate.fill("{99999999999999999999}", []), "{99999999999999999999}")
    }

    /// AC-25
    func testFileNameThatLooksLikeATemplateIsShownAsItIs() {
        L10n.catalog = L10nCatalog(language: german, entries: ["File not found: {0}": .text("Datei nicht gefunden: {0}")])
        XCTAssertEqual(inEveryLanguage { L("Файл не найден: \(hostile)", "File not found: \(hostile)") },
                       ["Файл не найден: \(hostile)", "File not found: \(hostile)", "Datei nicht gefunden: \(hostile)"])
        let stored = LMessage("Файл не найден: \(hostile)", "File not found: \(hostile)")
        XCTAssertEqual(inEveryLanguage { stored.text() },
                       ["Файл не найден: \(hostile)", "File not found: \(hostile)", "Datei nicht gefunden: \(hostile)"])
    }

    // MARK: Numbers

    /// AC-19, the whole table: also the languages that come later.
    func testPluralCategories() {
        let numbers = [0, 1, 2, 5, 11, 21, 1_000_000]
        let expected: [String: [PluralCategory]] = [
            "ru": [.many, .one, .few, .many, .many, .one, .many],
            "en": [.other, .one, .other, .other, .other, .other, .other],
            "es": [.other, .one, .other, .other, .other, .other, .many],
            "pt-BR": [.one, .one, .other, .other, .other, .other, .many],
            "pt-PT": [.other, .one, .other, .other, .other, .other, .many],
        ]
        for (code, categories) in expected {
            XCTAssertEqual(numbers.map { PluralCategory($0, LanguageTag(code)!) }, categories, code)
        }
    }

    private func files(_ n: Int) -> String {
        LPlural(n, ru: [.one: "\(n) файл", .few: "\(n) файла", .many: "\(n) файлов"], en: [.one: "\(n) file", .other: "\(n) files"])
    }

    func testFormsOfANumber() {
        let numbers = [0, 1, 2, 5, 11, 21, 1_000_000]
        L10n.language = .russian
        XCTAssertEqual(numbers.map(files), ["0 файлов", "1 файл", "2 файла", "5 файлов", "11 файлов", "21 файл", "1000000 файлов"])
        L10n.language = .english
        XCTAssertEqual(numbers.map(files), ["0 files", "1 file", "2 files", "5 files", "11 files", "21 files", "1000000 files"])
        useGerman(["{0} files": .forms([.one: "{0} Datei", .other: "{0} Dateien"])])
        XCTAssertEqual([1, 2].map(files), ["1 Datei", "2 Dateien"])
    }

    // MARK: Translations

    func testValuesMayChangePlaces() {
        useGerman(["{0} of {1}": .text("von {1}: {0}")])
        XCTAssertEqual(L("\(1) из \(2)", "\(1) of \(2)"), "von 2: 1")
    }

    func testContextTellsEqualEnglishTextsApart() {
        useGerman(["Paste": .text("Einsetzen"), "@undo:Paste": .text("Einfügen")])
        XCTAssertEqual(L("Вставить", "Paste"), "Einsetzen")
        XCTAssertEqual(L("Вставка", "Paste", context: "undo"), "Einfügen")
        XCTAssertEqual(LMessage("Вставка", "Paste", context: "undo").text(), "Einfügen")
    }

    func testTextWithoutAGoodTranslationIsEnglish() {
        useGerman([
            "Empty": .text(""), "Lost {0}": .text("Verloren"), "Extra {0}": .text("{0} {1}"), "Forms": .forms([.other: "Formen"]),
            "{0} files": .forms([.other: "{0} Dateien"]), "Good": .text("Gut"),
        ])
        XCTAssertEqual(L("Нет", "Missing"), "Missing")
        XCTAssertEqual(L("Пусто", "Empty"), "Empty")
        XCTAssertEqual(L("Потеря \(1)", "Lost \(1)"), "Lost 1")
        XCTAssertEqual(L("Лишнее \(1)", "Extra \(1)"), "Extra 1")
        XCTAssertEqual(L("Формы", "Forms"), "Forms")
        XCTAssertEqual(files(1), "1 file", "no form for one")
        XCTAssertEqual(files(3), "3 Dateien")
        XCTAssertEqual(L("Хорошо", "Good"), "Gut")
    }

    // MARK: Stored messages

    func testStoredMessageIsShownInAnotherLanguage() throws {
        let message = LMessage("Код \(5): \(hostile)", "Code \(5): \(hostile)")
        let read = try JSONDecoder().decode(LMessage.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(read, message)
        XCTAssertEqual(read.text(in: .russian), "Код 5: \(hostile)")
        XCTAssertEqual(read.text(in: .english), "Code 5: \(hostile)")
        XCTAssertEqual(read.text(in: german), "Code 5: \(hostile)")
        XCTAssertEqual(LMessage(verbatim: "boom {0}").text(in: .english), "boom {0}")
    }

    /// AC-7: errors of encodings.
    func testEncodingErrorsFollowTheLanguage() {
        for error in [TextCodecError.cannotDecode(.windows1251), .cannotEncode(.koi8r)] {
            L10n.language = .english
            XCTAssertNil(error.localizedDescription.range(of: "[а-яё]", options: [.regularExpression, .caseInsensitive]), error.localizedDescription)
            L10n.language = .russian
            XCTAssertNotNil(error.localizedDescription.range(of: "кодировке"), error.localizedDescription)
        }
    }
}
