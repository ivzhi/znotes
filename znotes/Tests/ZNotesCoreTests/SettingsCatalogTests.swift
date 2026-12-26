import XCTest
@testable import ZNotesCore

final class SettingsCatalogTests: XCTestCase {
    private func fields(of value: Any) -> [String] { Mirror(reflecting: value).children.compactMap(\.label) }

    /// A new setting has to get a place in the settings window. `Mirror` also sees the fields without a value, which are not
    /// in the saved JSON.
    func testEveryFieldIsInTheCatalog() {
        let s = AppSettings()
        let sections = ["colors", "terminal"]
        var paths = fields(of: s).filter { !sections.contains($0) && !SettingsCatalog.notSettings.contains($0) }
        paths += fields(of: s.terminal).map { "terminal.\($0)" }
        for theme in fields(of: s.colors) { paths += fields(of: s.colors.light).map { "colors.\(theme).\($0)" } }
        XCTAssertEqual(Set(paths).symmetricDifference(SettingsCatalog.entries.map(\.id)), [])
        XCTAssertEqual(SettingsCatalog.entries.count, paths.count, "each one once")
        XCTAssertTrue(Set(SettingsCatalog.notSettings).isSubset(of: fields(of: s)))
    }

    /// The names of the catalog are the keys of the file.
    func testEveryPathLeadsToAValue() throws {
        var s = AppSettings()
        (s.fontName, s.textFontName) = ("a", "b")
        (s.terminal.shell, s.terminal.externalTerminal, s.terminal.fontName, s.terminal.fontSize) = ("c", "d", "e", 20)
        let json = SettingsCatalog.json(s)
        for entry in SettingsCatalog.entries { XCTAssertNotEqual(entry.value(in: json), .null, entry.id) }
        XCTAssertEqual(SettingsCatalog.entries.filter { $0.isChanged(in: json) }.map(\.id),
                       ["textFontName", "fontName", "terminal.fontName", "terminal.fontSize", "terminal.shell", "terminal.externalTerminal"])
    }

    func testWhatCountsAsChanged() throws {
        func changed(_ settings: String) throws -> [String] {
            let json = SettingsCatalog.json(try JSONDecoder().decode(AppSettings.self, from: Data(settings.utf8)))
            return SettingsCatalog.entries.filter { $0.isChanged(in: json) }.map(\.id)
        }
        XCTAssertEqual(try changed("{}"), [])
        XCTAssertEqual(try changed(#"{"textFontName":"","fontName":null,"language":"not a language","terminal":{"fontSize":2}}"#), [])
        XCTAssertEqual(try changed(##"{"language":"es","treeColumns":["size"],"colors":{"dark":{"editorText":"#FFFFFF"}}}"##),
                       ["language", "colors.dark.editorText", "treeColumns"])
    }
}
