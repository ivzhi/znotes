import XCTest
@testable import ZNotesCore

final class InterfaceLanguageTests: XCTestCase {
    private func tags(_ codes: [String]) -> [LanguageTag] { codes.map { LanguageTag($0)! } }

    private func resolve(_ setting: String?, env: String? = nil, system: String...) -> String {
        InterfaceLanguage.resolve(setting: setting, environment: env, preferred: tags(system)).code
    }

    /// AC-1 for the languages znotes has now.
    func testAsInSystem() {
        XCTAssertEqual(resolve("system", system: "ru"), "ru")
        XCTAssertEqual(resolve("system", system: "en-GB"), "en")
        XCTAssertEqual(resolve("system", system: "de", "ru"), "ru")
        XCTAssertEqual(resolve("system", system: "de"), "en")
        XCTAssertEqual(resolve(nil, system: "ru-ES"), "ru")
        XCTAssertEqual(resolve("system"), "en", "no list at all")
    }

    func testRussianAndEnglishInAnySpelling() {
        for code in ["ru", "en", "en-US", "en-GB", "ru-RU", "eng", "rus", "eng-US", "en-XA", "en-Latn"] {
            XCTAssertTrue(InterfaceLanguage.isBase(LanguageTag(code)!), code)
        }
        for code in ["es", "de", "pt-BR", "uk", "be", "rue", "enm", "qps-Ploc", "xx"] {
            XCTAssertFalse(InterfaceLanguage.isBase(LanguageTag(code)!), code)
        }
    }

    /// AC-4, AC-5, AC-6.
    func testSettingAndVariable() {
        XCTAssertEqual(resolve("en", system: "ru"), "en")
        XCTAssertEqual(resolve("RU", system: "en"), "ru", "the spelling does not matter")
        for unknown in ["xx", "pt-PT", "", "not a language"] {
            XCTAssertEqual(resolve(unknown, system: "ru"), "ru", unknown)
            XCTAssertEqual(resolve("en", env: unknown, system: "ru"), "en", unknown)
        }
        XCTAssertEqual(resolve("ru", env: "en", system: "ru"), "en")
    }

    func testSettingInTheFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-language-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(try InterfaceLanguage.storedSetting(at: url), "no file")
        for (json, expected) in [(#"{"language":"ru","colors":7}"#, "ru"), (#"{"fontSize":13}"#, nil), (#"{"language":null}"#, nil)] {
            try Data(json.utf8).write(to: url)
            XCTAssertEqual(try InterfaceLanguage.storedSetting(at: url), expected, json)
        }
        for broken in ["{", #"{"language":7}"#] {
            try Data(broken.utf8).write(to: url)
            XCTAssertThrowsError(try InterfaceLanguage.storedSetting(at: url), broken)
            XCTAssertEqual(AppSettings.load(from: url).language, "system")
        }
        // An unknown code is kept: the language may come back.
        try Data(#"{"settingsVersion":1,"language":"xx"}"#.utf8).write(to: url)
        XCTAssertEqual(AppSettings.load(from: url).language, "xx")
        try SettingsFile.update(["wrapLines"], to: JSONValue(any: false), at: url)
        XCTAssertEqual(try InterfaceLanguage.storedSetting(at: url), "xx")
    }

    func testLanguagesAndRegionOfMacOS() throws {
        let name = "znotes-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(["de-AT", "???", "ru-ES"], forKey: "AppleLanguages")
        defaults.set("ru_ES", forKey: "AppleLocale")
        let system = SystemLanguages(defaults: defaults)
        XCTAssertEqual(system.preferred, tags(["de-AT", "ru-ES"]))
        XCTAssertEqual(system.locale, "ru_ES")
    }

    /// FR-34.
    func testNumbers() {
        func format(_ language: String, system: String) -> String {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.locale = InterfaceLanguage.locale(for: LanguageTag(language)!, system: system)
            return f.string(from: 1234567.5)!
        }
        XCTAssertEqual(format("ru", system: "en_US"), "1\u{a0}234\u{a0}567,5")
        XCTAssertEqual(format("en", system: "ru_RU"), "1,234,567.5")
        XCTAssertEqual(format("en", system: "en_DE"), "1.234.567,5", "the region of macOS, when it speaks the same language")
        XCTAssertEqual(InterfaceLanguage.locale(for: .russian, system: "ru_ES@currency=EUR").region?.identifier, "ES")
        XCTAssertEqual(InterfaceLanguage.locale(for: .english, system: "ru_ES").identifier, "en_US")
    }

    func testNamesInTheLanguageItself() {
        let names = tags(["ru", "en", "es", "pt-BR", "pt-PT"]).map(InterfaceLanguage.ownName)
        XCTAssertEqual(names, ["Русский", "English", "Español", "Português (Brasil)", "Português (Portugal)"])
        XCTAssertFalse(InterfaceLanguage.ownName(LanguageTag("xx")!).isEmpty)
    }
}
