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

    /// Texts of the file itself that would be shown in English.
    private func untranslated(_ catalog: L10nCatalog) -> Int { catalog.untranslated(of: catalog).missing.count }

    // MARK: Translation template

    /// AC-10 and AC-28: the share counts the texts of the template, of znotes and of built-in plugins.
    func testShareOfTheTemplate() throws {
        let template = try read("""
        {"format": 1, "strings": {
          "znotes": {"A": {"text": ""}, "B": {"text": ""}, "C {0}": {"text": ""},
                     "{0} files": {"forms": {"one": "", "other": ""}}, "{0} tabs": {"forms": {"one": "", "other": ""}}},
          "dev.znotes.x": {"Split": {"text": ""}, "Source": {"text": ""}}}}
        """, "xx")
        let untouched = template.untranslated(of: template)
        XCTAssertEqual(untouched.total, 7)
        XCTAssertEqual(untouched.missing.count, 7)

        let translation = try read("""
        {"format": 1, "strings": {
          "znotes": {"A": {"text": "a"}, "C {0}": {"text": "no value"}, "Extra": {"text": "x"},
                     "{0} files": {"forms": {"one": "{0} f", "other": "{0} f"}}, "{0} tabs": {"text": "{0} t"}},
          "dev.znotes.x": {"Split": {"text": "s"}}}}
        """)
        let result = translation.untranslated(of: template)
        XCTAssertEqual(result.total, 7)
        XCTAssertEqual(result.missing, [.init(plugin: nil, key: "B"), .init(plugin: nil, key: "C {0}"),
                                        .init(plugin: nil, key: "{0} tabs"), .init(plugin: "dev.znotes.x", key: "Source")])
    }

    /// AC-32: of an older translation one text is unchanged, one has another meaning, one had a typo corrected.
    func testTranslationMadeForEarlierTexts() throws {
        let old = try read("""
        {"format": 1, "strings": {
          "znotes": {"Save": {"text": "Sichern"}, "Close the tab": {"text": "Tab schließen"}, "Opne {0}": {"text": "{0} öffnen"}},
          "dev.znotes.x": {"Splti": {"text": "Geteilt"}}}}
        """)
        L10n.language = german
        L10n.catalog = old.withFormerKeys(["znotes": ["Open {0}": ["Opne {0}"]], "dev.znotes.x": ["Split": ["Splti"]]])
        XCTAssertEqual(L("Сохранить", "Save"), "Sichern")
        XCTAssertEqual(L("Закрыть окно", "Close the window"), "Close the window")
        XCTAssertEqual(L("Открыть \(1)", "Open \(1)"), "1 öffnen")
        XCTAssertEqual(L10n.catalog?.text(plugin: "dev.znotes.x", "Split"), "Geteilt")
    }

    func testFormerKeyGivesWayToTheTranslationOfTheNewOne() {
        let former = ["znotes": ["New": ["Older", "Oldest"]]]
        func shown(_ entries: [String: L10nCatalog.Entry]) -> L10nCatalog.Entry? {
            L10nCatalog(language: german, entries: entries).withFormerKeys(former).entries["New"]
        }
        XCTAssertEqual(shown(["New": .text("neu"), "Older": .text("alt")]), .text("neu"))
        XCTAssertEqual(shown(["New": .text(""), "Older": .text("alt")]), .text("alt"), "not translated yet")
        XCTAssertEqual(shown(["Older": .text(""), "Oldest": .text("uralt")]), .text("uralt"))
        XCTAssertNil(shown([:]))
    }

    /// A former key may be a text of today with a former key of its own. Whatever the order, each gets its own translation.
    func testFormerKeyThatIsATextItself() {
        let texts = (0..<20).map { "T\($0)" }
        let former = ["znotes": Dictionary(uniqueKeysWithValues: zip(texts.dropFirst(), texts).map { ($0, [$1]) })]
        let old = L10nCatalog(language: german, entries: ["T0": .text("null")])
        let shown = old.withFormerKeys(former).entries
        XCTAssertEqual(shown, ["T0": .text("null"), "T1": .text("null")], "a translation found by a former key is not a former key's own")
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
        XCTAssertEqual([1, 3].map(files), ["1 file", "3 files"], "no form for one: never half in each language")
        XCTAssertEqual(untranslated(L10n.catalog!), 5)
        XCTAssertEqual(L("Хорошо", "Good"), "Gut")
    }

    // MARK: strings.json

    private func read(_ json: String, _ language: String = "de") throws -> L10nCatalog {
        try L10nCatalog(language: LanguageTag(language)!, strings: Data(json.utf8))
    }

    func testFileOfALanguagePlugin() throws {
        let catalog = try read("""
        {"format": 1, "later": true, "strings": {
          "znotes": {
            "Save": {"ru": "Сохранить", "text": "Sichern"}, "Number": 5, "Empty": {}, "Wrong": {"text": 7}, "New": {"text": ""},
            "{0} files": {"ru": {"one": "{0} файл"}, "forms": {"one": "{0} Datei", "other": "{0} Dateien", "dozen": "?"}}},
          "dev.znotes.x": {"Split": {"text": "Geteilt"}, "Lost {0}": {"text": "Verloren"}, "Forms": {"forms": {"other": "x"}}}}}
        """)
        XCTAssertEqual(catalog.entries["Save"], .text("Sichern"))
        XCTAssertEqual(catalog.entries["{0} files"], .forms([.one: "{0} Datei", .other: "{0} Dateien"]))
        XCTAssertEqual(["Number", "Empty", "Wrong"].map { catalog.entries[$0] }, [.unreadable, .unreadable, .unreadable])
        XCTAssertEqual(untranslated(catalog), 6)
        XCTAssertEqual(catalog.text(plugin: "dev.znotes.x", "Split"), "Geteilt")
        for key in ["Lost {0}", "Forms", "Nope"] { XCTAssertNil(catalog.text(plugin: "dev.znotes.x", key), key) }
        XCTAssertNil(catalog.text(plugin: "dev.znotes.y", "Split"))
    }

    func testDamagedFile() {
        for json in ["", "{", "[]", #"{"strings": {}}"#, #"{"format": 1}"#, #"{"format": 1, "strings": {"znotes": 5}}"#] {
            XCTAssertThrowsError(try read(json), json) {
                guard case L10nCatalog.FileError.invalid(let why) = $0 else { return XCTFail("\($0)") }
                XCTAssertFalse(why.isEmpty)
            }
        }
        XCTAssertThrowsError(try read(#"{"format": 2, "strings": 7}"#)) { XCTAssertEqual($0 as? L10nCatalog.FileError, .unknownFormat(2)) }
    }

    /// Forms that whole numbers never use are not asked for; every other one is.
    func testFormsALanguageNeeds() {
        for (code, needed) in ["de": "one other", "ru": "few many one", "pl": "few many one", "es": "many one other", "ja": "other",
                               "ar": "few many one other two zero"] {
            XCTAssertEqual(PluralCategory.ofWholeNumbers(LanguageTag(code)!).map(\.rawValue).sorted().joined(separator: " "), needed, code)
        }
        let forms: [PluralCategory: String] = [.one: "{0} plik", .few: "{0} pliki", .many: "{0} plików"]
        let polish = L10nCatalog(language: LanguageTag("pl")!, entries: ["{0} files": .forms(forms)])
        XCTAssertEqual(untranslated(polish), 0)
        L10n.language = polish.language
        L10n.catalog = polish
        XCTAssertEqual([1, 2, 5].map(files), ["1 plik", "2 pliki", "5 plików"])
    }

    /// Japanese has no `one`: the empty one of the template is left where it was.
    func testEmptyFormThatTheLanguageDoesNotUse() {
        let japanese = L10nCatalog(language: LanguageTag("ja")!, entries: ["{0} files": .forms([.one: "", .other: "{0}"])])
        XCTAssertEqual(untranslated(japanese), 0)
        let german = L10nCatalog(language: german, entries: ["{0} files": .forms([.one: "", .other: "{0} Dateien"])])
        XCTAssertEqual(untranslated(german), 1)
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
