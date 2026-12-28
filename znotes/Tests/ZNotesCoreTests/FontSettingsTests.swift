import Foundation
import XCTest
@testable import ZNotesCore

final class FontSettingsTests: XCTestCase {
    func testSessionWrittenBeforeTheTwoFontsHasNoChoice() throws {
        let old = #"{"id":"6E1F0B2A-1111-4222-8333-944444444444","isDirty":false,"hasContent":false,"encoding":"utf8","hasBOM":false,"lineEnding":"lf","selection":[0,0],"scrollY":0}"#
        var tab = try JSONDecoder().decode(TabState.self, from: Data(old.utf8))
        XCTAssertNil(tab.monospaced, "nil is read as on")
        XCTAssertNil(tab.formattedMonospaced, "nil is read as off")
        (tab.monospaced, tab.formattedMonospaced) = (false, true)
        let again = try JSONDecoder().decode(TabState.self, from: JSONEncoder().encode(tab))
        XCTAssertEqual(again.monospaced, false)
        XCTAssertEqual(again.formattedMonospaced, true)
        XCTAssertEqual(SessionState.currentVersion, 1, "the session version did not change")
    }

    func testOldSettingsKeepTheirFontAsTheMonospacedOne() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontName":"Menlo","fontSize":14}"#.utf8))
        XCTAssertEqual(s.fontName, "Menlo")
        XCTAssertEqual(s.fontSize, 14)
        XCTAssertNil(s.textFontName, "the main font is the system one")
        let chosen = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"textFontName":"Helvetica"}"#.utf8))
        XCTAssertEqual(chosen.textFontName, "Helvetica")
    }

    func testMissingFontFallsBackAndStaysInTheFile() throws {
        XCTAssertNil(FontSettings.usableName("NoSuchFont", isInstalled: { _ in false }))
        XCTAssertNil(FontSettings.usableName("", isInstalled: { _ in true }))
        XCTAssertNil(FontSettings.usableName(nil, isInstalled: { _ in true }))
        XCTAssertEqual(FontSettings.usableName("Menlo", isInstalled: { _ in true }), "Menlo")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-font-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"textFontName":"NoSuchFont"}"#.utf8).write(to: url)
        XCTAssertEqual(AppSettings.load(from: url).textFontName, "NoSuchFont")
    }

    func testSizeRange() {
        XCTAssertEqual(FontSettings.clampedSize(2), 6)
        XCTAssertEqual(FontSettings.clampedSize(100), 72)
        XCTAssertEqual(FontSettings.clampedSize(13.5), 13.5)
    }
}
