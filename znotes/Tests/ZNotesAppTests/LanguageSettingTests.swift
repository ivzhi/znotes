import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The language in the settings window. A real restart is in LanguageE2ETests.
final class LanguageSettingTests: XCTestCase {
    var support: URL!
    var app: AppController!
    private var savedLanguage = L10n.language
    private var savedVariable: String?
    var popUp: NSPopUpButton { app.settingsWindow!.languagePopUp }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        savedLanguage = L10n.language
        savedVariable = ProcessInfo.processInfo.environment["ZNOTES_LANG"]
        unsetenv("ZNOTES_LANG")
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-language-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "second", 1) // "Later": "Restart Now" would end the tests
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
    }

    override func tearDown() {
        app.settingsWindow?.window?.close()
        L10n.language = savedLanguage
        if let savedVariable { setenv("ZNOTES_LANG", savedVariable, 1) }
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func show(_ json: String, in language: LanguageTag) throws {
        L10n.language = language
        app.settingsStore.flush() // what waits would go over the new file
        try Data(json.utf8).write(to: AppPaths.settingsFile)
        app.reloadSettings()
        app.showSettings(nil)
    }

    private func choose(_ value: String) throws {
        popUp.selectItem(at: try XCTUnwrap(popUp.itemArray.firstIndex { $0.representedObject as? String == value }))
        popUp.sendAction(popUp.action, to: popUp.target)
    }

    private func stored() throws -> String? {
        app.settingsStore.flush()
        return try InterfaceLanguage.storedSetting()
    }
    private var questions: Int { Alerts.shown.filter { $0 == "restartForLanguage" }.count }

    /// FR-1, FR-4, AC-2.
    func testListAndQuestionOnlyWhenTheLanguageChanges() throws {
        try show(#"{"settingsVersion":1,"language":"en","myOwnKey":1}"#, in: .english)
        XCTAssertEqual(popUp.itemTitles, ["Same as System", "Русский", "English"])
        XCTAssertEqual(popUp.titleOfSelectedItem, "English")

        let before = questions
        try choose("ru")
        XCTAssertEqual(try stored(), "ru")
        XCTAssertEqual(questions, before + 1)
        XCTAssertEqual(L10n.language, .english, "until the restart")
        XCTAssertEqual(popUp.titleOfSelectedItem, "Русский")
        XCTAssertEqual(popUp.itemTitles.first, "Same as System")

        try choose("en")
        XCTAssertEqual(questions, before + 1, "back to the language in use: nothing to restart for")
        try choose("system")
        XCTAssertEqual(try stored(), "system")
        let system = InterfaceLanguage.resolve(setting: "system")
        XCTAssertEqual(questions, before + (system == .english ? 1 : 2))
        XCTAssertTrue(try String(contentsOf: AppPaths.settingsFile, encoding: .utf8).contains("myOwnKey"))
    }

    /// AC-5, FR-17.
    func testUnknownLanguageIsMarkedAndKept() throws {
        try show(#"{"settingsVersion":1,"language":"es"}"#, in: .english)
        XCTAssertEqual(popUp.titleOfSelectedItem, "Español (not available)")
        app.setBaseFontSize(15)
        XCTAssertEqual(try stored(), "es")
        XCTAssertEqual(popUp.titleOfSelectedItem, "Español (not available)")
        try choose("en")
        XCTAssertEqual(popUp.numberOfItems, 3)

        try show(#"{"settingsVersion":1,"language":"not a language"}"#, in: .english)
        XCTAssertEqual(popUp.titleOfSelectedItem, "Same as System")
    }

    func testBrokenFileKeepsTheChoice() throws {
        try show(#"{"settingsVersion":1,"language":"en"}"#, in: .english)
        try Data("{".utf8).write(to: AppPaths.settingsFile)
        let before = questions
        try choose("ru")
        XCTAssertEqual(popUp.titleOfSelectedItem, "English")
        XCTAssertEqual(questions, before)
        XCTAssertEqual(try String(contentsOf: AppPaths.settingsFile, encoding: .utf8), "{")
    }

    /// FR-34: the size of the font is written as the interface language does it, and read in both ways.
    func testFontSizeInTheLanguageOfTheInterface() throws {
        // Another region of the same language may have another separator.
        for language in [LanguageTag.russian, .english] {
            try show(#"{"settingsVersion":1,"fontSize":13.5}"#, in: language)
            let separator = try XCTUnwrap(L10n.locale.decimalSeparator)
            let field = app.settingsWindow!.sizeField
            XCTAssertEqual(field.stringValue, "13\(separator)5")
            for typed in ["14,5", "14.5"] {
                app.setBaseFontSize(12)
                field.stringValue = typed
                field.sendAction(field.action, to: field.target)
                XCTAssertEqual(app.settings.fontSize, 14.5)
            }
        }
        // Out of range in the file: the nearest size is in effect, and the file stays as long as nobody changes it.
        let json = #"{"settingsVersion":1,"fontSize":99.5}"#
        try show(json, in: .russian)
        app.settingsWindow!.sizeField.sendAction(app.settingsWindow!.sizeField.action, to: app.settingsWindow!.sizeField.target)
        XCTAssertEqual(app.settings.fontSize, 72)
        XCTAssertEqual(try String(contentsOf: AppPaths.settingsFile, encoding: .utf8), json)
    }

    /// The console gets the region of macOS, not of the interface.
    func testRegionOfTheConsole() {
        let wc = app.makeWindow()
        EditorToolbarTests.keepAlive.append(wc)
        defer { wc.window?.close() }
        for language in [LanguageTag.russian, .english] {
            L10n.language = language
            XCTAssertEqual(wc.makeConsoleContext(restored: nil).localeIdentifier, SystemLanguages.atLaunch.locale)
        }
    }

    func testWhatIsStartedAgain() {
        let args = ["note.txt", "-AppleLanguages", "(de, ru)", "-psn_0_1", "b.txt", "-Flag", "1", "--", "-x", "y"]
        XCTAssertEqual(AppController.defaultsOverrides(in: args), ["-AppleLanguages", "(de, ru)", "-Flag", "1"])
        XCTAssertEqual(AppController.filePaths(in: args), ["note.txt", "b.txt", "-x", "y"])
        let app = URL(fileURLWithPath: "/Applications/my notes.app"), bin = URL(fileURLWithPath: "/tmp/znotes")
        XCTAssertEqual(AppRestart.command(bundle: app, executable: bin, arguments: ["a.txt"], environment: ["HOME": "/", "ZNOTES_LANG": "ru"]),
                       ["/usr/bin/open", "-n", "--env", "ZNOTES_LANG=ru", "/Applications/my notes.app"])
        XCTAssertEqual(AppRestart.command(bundle: app, executable: bin, arguments: ["-Flag", "1"], environment: [:]),
                       ["/usr/bin/open", "-n", "/Applications/my notes.app", "--args", "-Flag", "1"])
        XCTAssertEqual(AppRestart.command(bundle: URL(fileURLWithPath: "/tmp"), executable: bin, arguments: ["-Flag", "1"], environment: [:]),
                       ["/tmp/znotes", "-Flag", "1"])
    }
}
