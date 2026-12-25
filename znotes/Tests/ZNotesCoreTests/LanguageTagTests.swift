import XCTest
@testable import ZNotesCore

final class LanguageTagTests: XCTestCase {
    private func tag(_ s: String) -> LanguageTag { LanguageTag(s)! }

    func testSpelling() {
        for (given, code) in ["ru": "ru", "PT_br": "pt-BR", "zh-hANT-tw": "zh-Hant-TW", "es-419": "es-419", "FIL": "fil",
                              "de-1996": "de-1996", "ca-ES-Valencia": "ca-ES-valencia"] {
            XCTAssertEqual(LanguageTag(given)?.code, code)
        }
        XCTAssertEqual(tag("pt_BR"), tag("pt-br"))
        for bad in ["", "r", "russian", "ru-", "-ru", "ру", "r1", "en-Ю", "en US", "../ru", "en-toolongpart"] {
            XCTAssertNil(LanguageTag(bad), bad)
        }
        let longest = "de" + String(repeating: "-abcdefgh", count: 3) + "-abcde" // 35
        XCTAssertEqual(longest.utf8.count, LanguageTag.maxLength)
        XCTAssertNotNil(LanguageTag(longest))
        XCTAssertNil(LanguageTag(longest + "f"))
        XCTAssertEqual(tag("zh-Hant-TW").withParents.map(\.code), ["zh-Hant-TW", "zh-Hant", "zh"])
        XCTAssertEqual(tag("pt-BR").language, "pt")
    }

    /// AC-1: the list of languages in macOS → the language of znotes.
    func testChoiceFromTheSystemList() {
        let all = ["ru", "en", "es", "pt-BR", "pt-PT"].map(tag)
        func choose(_ preferred: String..., from available: [LanguageTag]? = nil) -> String {
            LanguageTag.choose(preferred: preferred.map(tag), available: AvailableLanguages(own: available ?? all)).code
        }
        XCTAssertEqual(choose("ru"), "ru")
        XCTAssertEqual(choose("ru-RU"), "ru")
        XCTAssertEqual(choose("en-GB"), "en")
        XCTAssertEqual(choose("es-MX"), "es")
        XCTAssertEqual(choose("pt-BR"), "pt-BR")
        XCTAssertEqual(choose("pt"), "pt-BR")
        XCTAssertEqual(choose("pt-PT"), "pt-PT")
        XCTAssertEqual(choose("pt-AO"), "pt-PT")
        XCTAssertEqual(choose("de", "ru"), "ru")
        XCTAssertEqual(choose("de"), "en")
        XCTAssertEqual(LanguageTag.choose(preferred: [], available: AvailableLanguages(own: all)), .english)
        // The right Portuguese is off: the other one.
        let one = { (code: String) in all.filter { $0.language != "pt" } + [self.tag(code)] }
        XCTAssertEqual(choose("pt-PT", "ru", from: one("pt-BR")), "pt-BR")
        XCTAssertEqual(choose("pt", "ru", from: one("pt-PT")), "pt-PT")
        // The exact code comes before the rules.
        XCTAssertEqual(choose("es-MX", from: all + [tag("es-MX")]), "es-MX")
        XCTAssertEqual(choose("pt-AO", from: all + [tag("pt-AO")]), "pt-AO")
        // Any other language: the region does not matter, the script does.
        XCTAssertEqual(choose("de-AT", "ru", from: all + [tag("de")]), "de")
        XCTAssertEqual(choose("de", "ru", from: all + [tag("de-CH"), tag("de-AT")]), "de-AT", "always the same one")
        XCTAssertEqual(choose("zh-Hant-TW", "ru", from: all + [tag("zh-Hans")]), "ru")
        XCTAssertEqual(choose("zh-Hant-TW", "ru", from: all + [tag("zh-Hant")]), "zh-Hant")
    }

    func testOwnLanguagesGoBeforeInstalledOnes() {
        func choose(_ preferred: String..., installed: String...) -> String {
            LanguageTag.choose(preferred: preferred.map(tag), available: AvailableLanguages(own: ["ru", "en", "es"].map(tag), installed: installed.map(tag))).code
        }
        XCTAssertEqual(choose("es-MX", installed: "es-MX"), "es")
        XCTAssertEqual(choose("de", "ru", installed: "de"), "de", "the order of macOS is the first thing")
        XCTAssertEqual(choose("de-AT", "ru", installed: "de"), "de")
        XCTAssertEqual(choose("fr", installed: "de"), "en")
    }

    /// A region implies a script: Taiwan reads the traditional one.
    func testScriptFollowsFromTheRegion() {
        func match(_ wanted: String, _ available: String...) -> String? { tag(wanted).bestMatch(in: available.map(tag))?.code }
        for order in [["zh-Hans", "zh-Hant"], ["zh-Hant", "zh-Hans"]] {
            for (wanted, code) in ["zh-TW": "zh-Hant", "zh-HK": "zh-Hant", "zh-CN": "zh-Hans", "zh": "zh-Hans", "zh-Hant-CN": "zh-Hant"] {
                XCTAssertEqual(match(wanted, order[0], order[1]), code, wanted)
            }
        }
        XCTAssertNil(match("zh-TW", "zh-Hans"))
        XCTAssertNil(match("zh-TW", "zh"), "plain Chinese is simplified")
        XCTAssertEqual(match("zh-TW", "zh", "zh-HK"), "zh-HK")
        XCTAssertEqual(match("zh-CN", "zh"), "zh")
        XCTAssertEqual(match("sr-RS", "sr-Latn", "sr-Cyrl"), "sr-Cyrl")
        XCTAssertEqual(match("de-AT", "de-CH", "de"), "de")
    }
}
