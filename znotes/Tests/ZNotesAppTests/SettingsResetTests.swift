import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// "Reset Section" and "Reset All Settings…" of the settings window.
final class SettingsResetTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var window: SettingsWindowController { app.settingsWindow! }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-reset-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        answer("first")
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
        try write(.object([:]))
        app.showSettings(nil)
    }

    override func tearDown() {
        app.settingsWindow?.window?.close()
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    /// To the question about the reset; the one about a restart is always "Later".
    private func answer(_ button: String) { setenv("ZNOTES_TEST_ALERT_ANSWER", "\(button),restartForLanguage=second", 1) }

    private func write(_ root: JSONValue) throws {
        app.settingsStore.flush()
        try JSONEncoder().encode(root).write(to: AppPaths.settingsFile)
        app.reloadSettings()
    }

    private func file() throws -> JSONValue {
        app.settingsStore.flush()
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: AppPaths.settingsFile))
    }

    private func questions(_ id: String) -> Int { Alerts.shown.filter { $0 == id }.count }

    /// Every setting has another value than the default one, and there are keys that are not settings.
    private func everythingChanged() throws -> JSONValue {
        var s = AppSettings()
        (s.language, s.theme, s.askToSaveOnQuit, s.recentFilesLimit, s.showToolbar) = (L10n.language.code, .light, true, 3, false)
        (s.textFontName, s.fontName, s.fontSize) = ("Helvetica", "Menlo", 20)
        (s.terminal.fontName, s.terminal.fontSize) = ("Monaco", 14)
        (s.showHiddenFiles, s.treePageSize, s.treeSort, s.treeColumns, s.treeDateFormat) = (true, 50, .size, [.created], "YYYY-MM-DD")
        var root = SettingsCatalog.json(s)
        // The rest by its kind: true ↔ false, another color, a word or a number.
        let others: [String: JSONValue] = [
            "tabWidth": .number(2), "textMargin": .number(60),
            "limitMarkdownWidth": .bool(true), "markdownWidthUnit": .string("percent"), "markdownWidthCharacters": .number(100), "markdownWidthPercent": .number(50), "defaultEncoding": .string(TextEncoding.allCases.first { $0 != .utf8 }!.rawValue),
            "defaultLineEnding": .string(LineEnding.crlf.rawValue), "terminal.shell": .string("/bin/sh"),
            "terminal.shellArgs": .array([.string("-x")]), "terminal.env": .object(["A": .string("1")]),
            "terminal.scrollbackLines": .number(7), "terminal.externalTerminal": .string("com.example.terminal"),
        ]
        for entry in SettingsCatalog.entries where !entry.isChanged(in: root) {
            let value: JSONValue
            if let other = others[entry.id] { value = other }
            else if let on = entry.defaultValue.boolValue { value = .bool(!on) }
            else if case .array(let colors) = entry.defaultValue { value = .array(colors.map { _ in .string("#123456") }) }
            else { value = .string("#123456") }
            root = SettingsFile.set(root, entry.path[...], value)
        }
        root = SettingsFile.set(root, ["plugins"], .object(["a.b": .object(["key": .string("value")])]))
        root = SettingsFile.set(root, ["unknown"], .number(1))
        root = SettingsFile.set(root, ["terminal", "unknown"], .number(2))
        try write(root)
        XCTAssertEqual(changed(), SettingsCatalog.entries.map(\.id), "all of them, otherwise the tests check less than they say")
        return root
    }

    private func changed() -> [String] { SettingsWindowController.changed(SettingsCatalog.entries, in: app.settings).map(\.id) }

    private func withDefaults(_ entries: [SettingsCatalog.Entry], in root: JSONValue) -> JSONValue {
        entries.reduce(root) { SettingsFile.set($0, $1.path[...], $1.defaultValue) }
    }

    /// AC-10: also the settings that have no section in the window yet; plugins and unknown keys stay.
    func testResetAll() throws {
        let root = try everythingChanged()
        answer("second")
        window.resetAllButton.performClick(nil)
        XCTAssertEqual(try file(), root, "cancelled")
        answer("first")
        let before = questions("resetAllSettings")
        window.resetAllButton.performClick(nil)
        XCTAssertEqual(questions("resetAllSettings"), before + 1)
        XCTAssertEqual(try file(), withDefaults(SettingsCatalog.entries, in: root))
        XCTAssertEqual(changed(), [])
        XCTAssertEqual(app.settings.plugins?["a.b"], .object(["key": .string("value")]))
        XCTAssertFalse(window.resetAllButton.isEnabled)
        XCTAssertFalse(window.resetSectionButton.isEnabled)
    }

    /// AC-20: only the section that is shown.
    func testResetSection() throws {
        for section in window.sections where SettingsCatalog.entries.contains(where: { $0.section == section.id }) {
            let root = try everythingChanged()
            window.show(section.id)
            let entries = window.pane(section.id).entriesToReset
            XCTAssertTrue(entries.allSatisfy { $0.section == section.id })
            answer("second")
            window.resetSectionButton.performClick(nil)
            XCTAssertEqual(try file(), root, "cancelled: \(section.id)")
            answer("first")
            window.resetSectionButton.performClick(nil)
            XCTAssertEqual(try file(), withDefaults(entries, in: root), section.id.rawValue)
            XCTAssertFalse(window.resetSectionButton.isEnabled)
            XCTAssertTrue(window.resetAllButton.isEnabled)
            for row in window.pane(section.id).rows where entries.contains(row.entry) { XCTAssertTrue(row.resetButton.isHidden, row.entry.id) }
        }
    }

    /// A section may narrow what is reset, as the colors do with the theme.
    func testSectionResetsOnlyWhatItNames() throws {
        let root = try everythingChanged()
        window.show(.fonts)
        let size = SettingsCatalog.entry("fontSize")!
        window.pane(.fonts).entriesToReset = [size]
        XCTAssertTrue(window.resetSectionButton.isEnabled)
        window.resetSectionButton.performClick(nil)
        XCTAssertEqual(try file(), withDefaults([size], in: root))
        XCTAssertFalse(window.resetSectionButton.isEnabled, "nothing of its own is left to reset")
        window.pane(.fonts).entriesToReset = [SettingsCatalog.entry("fontName")!]
        XCTAssertTrue(window.resetSectionButton.isEnabled, "the button follows at once")
    }

    /// The question says how many recent files will be lost, and only when some will be.
    func testQuestionTellsAboutLostRecentFiles() throws {
        let limit = AppSettings().recentFilesLimit
        for (files, lost) in [(limit, false), (limit + 4, true)] {
            app.setSetting("recentFilesLimit", .number(50))
            app.recent.clear()
            for i in 0..<files { app.recent.add("/\(i)") }
            for button in [window.resetSectionButton, window.resetAllButton] {
                answer("second")
                button.performClick(nil)
                XCTAssertEqual(window.lastResetQuestion.contains(": 4."), lost, window.lastResetQuestion)
                XCTAssertEqual(app.recent.paths.count, files, "cancelled")
            }
        }
        app.setSetting("fontSize", .number(20))
        window.show(.fonts)
        window.resetSectionButton.performClick(nil)
        XCTAssertFalse(window.lastResetQuestion.contains(": 4."), "another section")
        answer("first")
        window.resetAllButton.performClick(nil)
        XCTAssertEqual(app.recent.paths.count, limit)
    }

    /// AC-20: no question where nothing is changed; the buttons follow the settings and the section.
    func testNothingToReset() throws {
        let before = Alerts.shown.count
        XCTAssertFalse(window.resetSectionButton.isEnabled)
        XCTAssertFalse(window.resetAllButton.isEnabled)
        window.resetSection(nil)
        window.resetAll(nil)
        XCTAssertEqual(Alerts.shown.count, before)
        app.setSetting("fontSize", .number(20))
        XCTAssertFalse(window.resetSectionButton.isEnabled, "another section")
        XCTAssertTrue(window.resetAllButton.isEnabled)
        window.show(.fonts)
        XCTAssertTrue(window.resetSectionButton.isEnabled)
        window.show(.plugins)
        XCTAssertFalse(window.resetSectionButton.isEnabled)
    }

    func testOffWhileTheFileCannotBeRead() throws {
        app.setSetting("showToolbar", .bool(false))
        app.settingsStore.flush()
        XCTAssertTrue(window.resetSectionButton.isEnabled)
        try Data("{".utf8).write(to: AppPaths.settingsFile)
        app.reloadSettings()
        XCTAssertFalse(window.resetSectionButton.isEnabled)
        XCTAssertFalse(window.resetAllButton.isEnabled)
        window.resetAll(nil)
        XCTAssertEqual(try Data(contentsOf: AppPaths.settingsFile), Data("{".utf8))
    }

    /// What is being typed does not come back after the reset, and a refused number goes.
    func testResetEndsTyping() throws {
        app.setSetting("terminal.fontSize", .number(20))
        let field = window.sizeField, panel = window.window!
        window.type("1000", into: "terminal.fontSize")
        XCTAssertFalse(window.row("terminal.fontSize").message.isHidden)
        panel.makeFirstResponder(field)
        (field.currentEditor() as! NSTextView).insertText("25", replacementRange: NSRange(location: 0, length: 2))
        window.resetSectionButton.performClick(nil)
        panel.makeFirstResponder(nil)
        XCTAssertEqual(app.settings.fontSize, 13)
        XCTAssertEqual(field.stringValue, "13")
        XCTAssertNil(app.settings.terminal.fontSize)
        XCTAssertEqual(window.field("terminal.fontSize").stringValue, "")
        XCTAssertTrue(window.row("terminal.fontSize").message.isHidden)
    }

    /// AC-27 of the languages: a restart is offered only when the language in use changes.
    func testLanguage() throws {
        let language = L10n.language, variable = ProcessInfo.processInfo.environment["ZNOTES_LANG"]
        unsetenv("ZNOTES_LANG")
        defer {
            L10n.language = language
            if let variable { setenv("ZNOTES_LANG", variable, 1) }
        }
        let system = InterfaceLanguage.resolve(setting: "system"), other: LanguageTag = system == .english ? .russian : .english
        window.show(.general)
        for button in [window.resetSectionButton, window.resetAllButton] {
            for (inUse, expected) in [(other, 1), (system, 0)] {
                L10n.language = inUse
                try write(.object(["language": .string(other.code)]))
                let before = questions("restartForLanguage")
                button.performClick(nil)
                XCTAssertEqual(try file()["language"], .string("system"))
                XCTAssertEqual(window.languagePopUp.chosenSetting, "system")
                XCTAssertEqual(questions("restartForLanguage"), before + expected, "\(button.title), \(inUse.code)")
            }
        }
        // The language was not among the changed settings: no question about it.
        L10n.language = other
        try write(.object(["showToolbar": .bool(false)]))
        let before = questions("restartForLanguage")
        window.resetAllButton.performClick(nil)
        XCTAssertEqual(questions("restartForLanguage"), before)
    }
}
