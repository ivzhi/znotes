import Foundation
import XCTest
@testable import ZNotesCore

final class ColorSettingsTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-colors-\(UUID().uuidString).json")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: url) }

    private func write(_ json: String) throws { try Data(json.utf8).write(to: url) }
    private func root() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testDefaultsAreTheAgreedColors() {
        let c = AppSettings().colors
        XCTAssertEqual([c.light.editorBackground, c.light.editorText, c.light.terminalBackground, c.light.terminalText].map(\.string),
                       ["#FFFFFF", "#000000", "#FDF6E3", "#383A42"])
        XCTAssertEqual([c.dark.editorBackground, c.dark.editorText, c.dark.terminalBackground, c.dark.terminalText].map(\.string),
                       ["#2E3440", "#D8DEE9", "#21252B", "#ABB2BF"])
        XCTAssertEqual(c.dark.terminalAnsi[1...6].map(\.string), ["#E06C75", "#98C379", "#E5C07B", "#61AFEF", "#C678DD", "#56B6C2"])
        XCTAssertEqual([1, 2, 4, 5].map { c.light.terminalAnsi[$0].string }, ["#CD3131", "#107C10", "#0451A5", "#BC05BC"])
    }

    func testSolarizedHasTheAgreedColors() {
        let c = ThemeColors.solarized
        XCTAssertEqual([c.editorBackground, c.editorText, c.terminalBackground, c.terminalText].map(\.string),
                       ["#FDF6E3", "#475B62", "#EEE8D5", "#475B62"])
        XCTAssertEqual(c.terminalAnsi.map(\.string),
                       ["#073642", "#AE201D", "#536000", "#725600", "#1A5E8F", "#A62463", "#1A645E", "#586E75",
                        "#657B83", "#C72421", "#5E6C00", "#826200", "#1D6BA2", "#BD2971", "#1E726C", "#6C8086"])
    }

    func testNordHasTheAgreedColors() {
        let c = ThemeColors.nord
        XCTAssertEqual([c.editorBackground, c.editorText, c.terminalBackground, c.terminalText].map(\.string),
                       ["#242933", "#E5E9F0", "#2E3440", "#D8DEE9"])
        XCTAssertEqual(c.terminalAnsi.map(\.string),
                       ["#4C566A", "#D08B92", "#A3BE8C", "#EBCB8B", "#81A1C1", "#B793B1", "#88C0D0", "#D8DEE9",
                        "#8490A8", "#D89FA5", "#B7CCA5", "#F2DEB5", "#97B1CC", "#C3A5BE", "#A4CFDB", "#ECEFF4"])
    }

    /// NFR-5, for every scheme of both themes.
    func testSchemesAreReadable() {
        XCTAssertEqual(HexColor(rgb: 0).contrast(with: HexColor(rgb: 0xFFFFFF)), 21, accuracy: 0.01)
        XCTAssertEqual(HexColor(rgb: 0x0300B2).contrast(with: HexColor(rgb: 0x21252B)), 1.2, accuracy: 0.05)
        for theme in ColorTheme.allCases {
            for scheme in ColorScheme.all(for: theme) {
                let t = scheme.colors, name = "\(theme) \(scheme.name)"
                XCTAssertEqual(t.terminalAnsi.count, 16, name)
                XCTAssertGreaterThanOrEqual(t.editorText.contrast(with: t.editorBackground), 4.5, name)
                XCTAssertGreaterThanOrEqual(t.terminalText.contrast(with: t.terminalBackground), 4.5, name)
                // Bold text uses the bright colors, so they have to read as well.
                for i in Array(1...6) + Array(9...14) {
                    XCTAssertGreaterThanOrEqual(t.terminalAnsi[i].contrast(with: t.terminalBackground), 4.5, "\(name) ANSI \(i)")
                }
                for i in [7, 8, 15] {
                    XCTAssertGreaterThanOrEqual(t.terminalAnsi[i].contrast(with: t.terminalBackground), 3, "\(name) ANSI \(i)")
                }
                XCTAssertNotEqual(t.editorBackground, t.terminalBackground, name)
                if theme == .dark { XCTAssertFalse([t.editorBackground, t.terminalBackground].contains(HexColor(rgb: 0)), name) }
            }
        }
    }

    func testSchemesAreFoundByTheirColors() {
        for theme in ColorTheme.allCases {
            let all = ColorScheme.all(for: theme)
            XCTAssertEqual(all.first?.colors, ColorSettings()[theme])
            for scheme in all {
                XCTAssertEqual(ColorScheme.of(scheme.colors, in: theme), scheme)
                XCTAssertEqual(Set(scheme.edits(for: theme).map { $0.path.joined(separator: ".") }),
                               Set(SettingsCatalog.entries.map(\.id).filter { $0.hasPrefix("colors.\(theme.rawValue).") }))
            }
            var own = ColorSettings()[theme]
            own.terminalAnsi[15] = HexColor(rgb: 0x123456)
            XCTAssertNil(ColorScheme.of(own, in: theme))
        }
    }

    func testSoftenedColorHasTheContrastAndKeepsTheHue() {
        let background = ThemeColors.dark.editorBackground
        XCTAssertEqual(HexColor(rgb: 0x3F638B).softened(on: background, contrast: 1.45).string, "#374D69")
        // Any color a system may have, opaque or not.
        for rgb in stride(from: UInt32(0), to: 0xFFFFFF, by: 0x0F1D33) {
            for opacity in [0.25, 1] {
                let full = HexColor(rgb: rgb).softened(opacity: opacity, on: background, contrast: 21)
                let soft = HexColor(rgb: rgb).softened(opacity: opacity, on: background, contrast: 1.45)
                if full.contrast(with: background) <= 1.45 {
                    XCTAssertEqual(soft, full, "close to the background already")
                } else {
                    XCTAssertEqual(soft.contrast(with: background), 1.43, accuracy: 0.021, "\(HexColor(rgb: rgb).string) at \(opacity)")
                }
            }
        }
        XCTAssertEqual(HexColor(rgb: 0xFFFFFF).softened(opacity: 0.25, on: HexColor(rgb: 0), contrast: 21).string, "#404040")
    }

    func testHexParsing() {
        XCTAssertEqual(HexColor("#0a1B2c")?.string, "#0A1B2C")
        for bad in ["", "#", "0A1B2C", "#FFF", "#0A1B2", "#0A1B2C3", "#+A1B2C", "#GG0000", "#０A1B2", "red"] {
            XCTAssertNil(HexColor(bad), bad)
        }
    }

    // MARK: Reading

    func testNoSectionGivesDefaults() throws {
        try write(#"{"fontSize": 15}"#)
        XCTAssertEqual(AppSettings.load(from: url).colors, ColorSettings())
        for wrong in ["null", "5", "[]", #"{"light": 1, "dark": []}"#] {
            try write(#"{"fontSize": 15, "colors": \#(wrong)}"#)
            XCTAssertEqual(AppSettings.load(from: url).colors, ColorSettings(), wrong)
            XCTAssertEqual(AppSettings.load(from: url).fontSize, 15, "other settings still work")
        }
    }

    func testMissingAndWrongKeysFallBackOneByOne() throws {
        try write(##"""
        {"colors": {"dark": {"editorBackground": "#101112", "editorText": "white", "terminalBackground": 7, "note": "mine"},
                    "light": {"terminalText": "#010203"}}}
        """##)
        var expected = ColorSettings()
        expected.dark.editorBackground = HexColor(rgb: 0x101112)
        expected.light.terminalText = HexColor(rgb: 0x010203)
        XCTAssertEqual(AppSettings.load(from: url).colors, expected)
    }

    func testAnsiListFallsBackEntryByEntryAndNeedsSixteenColors() throws {
        var list = (0..<16).map { String(format: "\"#0000%02X\"", $0) }
        list[3] = "\"yellow\""
        list[4] = "null"
        try write(#"{"colors": {"dark": {"terminalAnsi": [\#(list.joined(separator: ","))]}}}"#)
        let got = AppSettings.load(from: url).colors
        XCTAssertEqual(got.dark.terminalAnsi[15].string, "#00000F")
        XCTAssertEqual(got.dark.terminalAnsi[3], ThemeColors.dark.terminalAnsi[3])
        XCTAssertEqual(got.dark.terminalAnsi[4], ThemeColors.dark.terminalAnsi[4])
        XCTAssertEqual(got.light, .light)

        try write(#"{"colors": {"dark": {"terminalAnsi": [\#(list.dropLast().joined(separator: ","))]}}}"#)
        XCTAssertEqual(AppSettings.load(from: url).colors, ColorSettings(), "positions are unclear in a short list")
    }

    func testRoundTrip() throws {
        var s = AppSettings()
        s.colors.light.terminalAnsi[7] = HexColor(rgb: 0xABCDEF)
        s.save(to: url)
        XCTAssertEqual(AppSettings.load(from: url), s)
    }

    // MARK: Adding the section to an existing file

    func testSectionIsAddedAndOtherKeysStay() throws {
        try write(#"{"fontSize": 13.5, "custom": [1, {"a": null}], "terminal": {"shell": "/bin/bash", "x": true}}"#)
        let before = try root()
        AppSettings.addColorsSection(at: url)
        var after = try root()
        let colors = try XCTUnwrap(after.removeValue(forKey: "colors") as? [String: [String: Any]])
        XCTAssertEqual(after as NSDictionary, before as NSDictionary)
        XCTAssertEqual(colors["dark"]?["terminalBackground"] as? String, "#21252B")
        XCTAssertEqual((colors["light"]?["terminalAnsi"] as? [String])?.count, 16)
        XCTAssertEqual(AppSettings.load(from: url).colors, ColorSettings())
    }

    func testExistingSectionBrokenAndMissingFilesAreLeftAlone() throws {
        for text in [##"{"colors": {"dark": {"editorText": "#111111", "x": 1}}}"##, #"{"colors": null}"#, #"{"colors": "#, "[1]"] {
            try write(text)
            AppSettings.addColorsSection(at: url)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
        }
        try FileManager.default.removeItem(at: url)
        AppSettings.addColorsSection(at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testNewFileHasTheSection() throws {
        try SettingsStore(url: url).createFileIfMissing()
        XCTAssertNotNil(try root()["colors"])
    }
}
