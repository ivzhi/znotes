import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The windows about plugins are in the languages that come with znotes, whatever the current translation says.
final class PluginQuestionsTests: XCTestCase {
    private let spanish = LanguageTag("es")!
    private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var saved: (LanguageTag, L10nCatalog?) = (.english, nil)

    override func setUp() {
        _ = NSApplication.shared
        saved = (L10n.language, L10n.catalog)
    }

    override func tearDown() { (L10n.language, L10n.catalog) = saved }

    private func manifest(_ json: String) throws -> PluginManifest { try JSONDecoder().decode(PluginManifest.self, from: Data(json.utf8)) }

    private func native(name: String = #""Dictionary""#, description: String = "Looks words up", permissions: String = #""network", "x.y""#) throws -> PluginCandidate {
        let m = try manifest(#"{"id": "org.example.x", "name": \#(name), "version": "1.2.3", "api_version": 1, "library": "libx.dylib", "#
            + #""description": "\#(description)", "permissions": [\#(permissions)]}"#)
        return PluginCandidate(folder: URL(fileURLWithPath: "/x"), manifest: m, quarantined: true, replaces: "org.example.x")
    }

    private func language() throws -> PluginCandidate {
        let m = try manifest(#"{"type": "language", "language": "de", "name": "Deutsch", "version": "1.0.0", "description": "Alles"}"#)
        return PluginCandidate(folder: URL(fileURLWithPath: "/x"), manifest: m, quarantined: false, replaces: nil)
    }

    private func shown(_ a: NSAlert) -> [String] { [a.messageText, a.informativeText] + a.buttons.map(\.title) }

    /// Every window this file is about, with all its variants.
    private func windows() throws -> [[String]] {
        let warnings = [PluginQuestions.languageWarning(next: "English", chosen: true), PluginQuestions.languageWarning(next: nil, chosen: false)]
        return [shown(PluginQuestions.install(try native())), shown(PluginQuestions.install(try language())),
                [false, true].map { PluginQuestions.crashed(name: "X", hostTwice: $0) },
                shown(PluginQuestions.enableAgain(message: "")),
                shown(PluginQuestions.disableLanguage(name: "X", warning: warnings[0])),
                shown(PluginQuestions.remove(name: "X", isLanguage: true, warning: warnings[1])),
                shown(PluginQuestions.remove(name: "X", isLanguage: false, warning: nil)),
                [PluginQuestions.permissions(try native().manifest)]]
    }

    private func windows(in language: LanguageTag, _ catalog: L10nCatalog? = nil) throws -> [[String]] {
        (L10n.language, L10n.catalog) = (language, catalog)
        return try windows()
    }

    private func shippedSpanish(own: Bool) throws -> L10nCatalog {
        var c = try L10nCatalog(language: spanish, strings: Data(contentsOf: packageRoot.appendingPathComponent("plugins/lang-es/strings.json")))
        c.isOwn = own
        return c
    }

    func testAnInstalledTranslationDoesNotChangeTheWindows() throws {
        let english = try windows(in: .english)
        XCTAssertEqual(english[0].suffix(2), ["Install", "Cancel"])
        // Has every text of these windows.
        let catalog = try shippedSpanish(own: false)
        XCTAssertEqual(try windows(in: spanish, catalog), english)
        XCTAssertEqual(L("Отмена", "Cancel"), "Cancelar", "the other windows are translated")
    }

    func testLanguagesThatComeWithZnotes() throws {
        let english = try windows(in: .english).joined()
        let translated = try windows(in: spanish, shippedSpanish(own: true))
        XCTAssertEqual(translated[0].suffix(2), ["Instalar", "Cancelar"])
        XCTAssertTrue(translated[0][1].hasPrefix("El plugin se ejecuta con sus permisos"), translated[0][1])
        XCTAssertTrue(translated[0][1].hasSuffix("Descripción del autor: Looks words up"), translated[0][1])
        let same = Set(translated.joined()).intersection(english)
        XCTAssertEqual(same, ["OK", ""], "every text has its translation")
        XCTAssertEqual(try windows(in: .russian)[0].suffix(2), ["Установить", "Отмена"])
        // The catalog of another language does not count.
        L10n.language = LanguageTag("de")!
        L10n.catalog = try shippedSpanish(own: true)
        XCTAssertEqual(L10n.ownLanguage, .english)
    }

    func testOrderAndLabels() throws {
        L10n.language = .english
        let s = PluginQuestions.installSummary(try native())
        XCTAssertEqual(s.title, "Install plugin “Dictionary”?")
        XCTAssertEqual(s.text.components(separatedBy: "\n\n"), [
            "The plugin runs with your permissions; there is no isolation. Install only plugins you trust.",
            "⚠︎ The plugin was downloaded from the internet: znotes will load its code with your permissions.",
            "The installed version will be replaced.", "Version: 1.2.3", "API: v1", "id: org.example.x",
            "Permissions:\n• access the network\n• unknown permission “x.y”", "Author's description: Looks words up",
        ])
        XCTAssertEqual(PluginQuestions.install(try native()).alertStyle, .critical)
        XCTAssertEqual(PluginQuestions.installSummary(try language()).title, "Install the language “Deutsch”?")
    }

    func testEveryPermissionIsInALanguageOfZnotes() throws {
        let ids = ["editor.read", "editor.write", "ui", "files.read", "files.write", "network", "process", "x.y"]
        let m = try native(permissions: ids.map { "\"\($0)\"" }.joined(separator: ", "))
        let english = ["read document text", "change document text", "add commands, buttons and panels", "read files", "write files",
                       "access the network", "run programs", "unknown permission “x.y”"]
        let spanishTexts = ["leer el texto de los documentos", "modificar el texto de los documentos", "añadir comandos, botones y paneles",
                            "leer archivos", "modificar archivos", "acceder a la red", "ejecutar programas", "permiso desconocido «x.y»"]

        func check(_ expected: [String], label: String, file: StaticString = #filePath, line: UInt = #line) {
            let parts = PluginQuestions.installSummary(m).text.components(separatedBy: "\n\n")
            let list = "\(label):\n" + expected.map { "• " + $0 }.joined(separator: "\n")
            XCTAssertTrue(parts.contains(list), parts.joined(separator: "\n"), file: file, line: line)
            XCTAssertEqual(PluginQuestions.permissions(m.manifest), "\(label): " + expected.joined(separator: ", "), file: file, line: line)
        }

        (L10n.language, L10n.catalog) = (spanish, try shippedSpanish(own: false))
        check(english, label: "Permissions")
        L10n.catalog = try shippedSpanish(own: true)
        check(spanishTexts, label: "Permisos")
    }

    func testCharactersThatLookEmptyAreSpaces() throws {
        L10n.language = .english
        // Braille blank and the Hangul fillers.
        for blank in ["\u{2800}", "\u{3164}", "\u{115F}", "\u{1160}", "\u{FFA0}"] {
            let text = "\(blank)\(blank)A\(blank) \(blank)B\(blank)"
            let c = try native(name: "\"\(text)\"", description: text)
            XCTAssertEqual(PluginQuestions.name(c.manifest, id: "x"), "A B")
            XCTAssertTrue(PluginQuestions.installSummary(c).text.hasSuffix("\n\nAuthor's description: A B"))
            XCTAssertEqual(PluginQuestions.name(try native(name: "\"\(blank)\"").manifest, id: "org.example.x"), "org.example.x")
        }
    }

    func testWordsOfTheAuthorStayInOneLine() throws {
        L10n.language = .english
        let long = String(repeating: "a", count: 600)
        let s = PluginQuestions.installSummary(try native(name: #""A\n\nB\u202e\u0007""#, description: #"First line,\n\n\u2028second line. \#(long)"#,
                                                          permissions: #""a\n\nb""#))
        XCTAssertEqual(s.title, "Install plugin “A B”?")
        let parts = s.text.components(separatedBy: "\n\n")
        XCTAssertTrue(parts.contains("Permissions:\n• unknown permission “a b”"), s.text)
        let label = "Author's description: "
        XCTAssertTrue(try XCTUnwrap(parts.last).hasPrefix(label + "First line, second line. aaa"), s.text)
        XCTAssertEqual(parts.last?.count, label.count + PluginQuestions.descriptionLimit)
        XCTAssertEqual(PluginQuestions.name(try native(name: "\"\(long)\"").manifest, id: "x").count, PluginQuestions.nameLimit)
        XCTAssertEqual(PluginQuestions.name(try native(name: #"" \n""#).manifest, id: "org.example.x"), "org.example.x")
        XCTAssertFalse(PluginQuestions.installSummary(try native(description: #"\n"#)).text.contains(label))
    }
}
