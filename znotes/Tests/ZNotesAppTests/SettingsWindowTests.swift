import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The sections of the settings window, their controls and "Reset".
final class SettingsWindowTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var window: SettingsWindowController { app.settingsWindow! }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-window-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "second", 1) // "Later" to the question about a restart
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
        try write("{}")
        app.showSettings(nil)
    }

    override func tearDown() {
        app.settingsWindow?.window?.close()
        PluginManagerWindowController.shared?.close()
        PluginManagerWindowController.shared = nil
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func write(_ json: String) throws {
        app.settingsStore.flush()
        try Data(json.utf8).write(to: AppPaths.settingsFile)
        app.reloadSettings()
    }

    private func file() throws -> JSONValue {
        app.settingsStore.flush()
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: AppPaths.settingsFile))
    }

    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

    /// AC-1, AC-18: a new setting has to get a control with a name for VoiceOver.
    func testEverySettingHasAControl() throws {
        var found: [String] = []
        for section in window.sections {
            window.show(section.id)
            let named = views(in: window.pane(section.id)).filter { v in SettingsCatalog.entry(v.identifier?.rawValue ?? "") != nil }
            for view in named {
                let id = view.identifier!.rawValue
                found.append(id)
                XCTAssertEqual(SettingsCatalog.entry(id)?.section, section.id, id)
            }
            for row in window.pane(section.id).rows {
                for control in row.controls + [row.resetButton] {
                    let name = (control.accessibilityLabel() ?? "") + (control.accessibilityTitle() ?? "")
                    XCTAssertFalse(name.isEmpty, "\(row.entry.id): \(type(of: control))")
                }
            }
        }
        XCTAssertEqual(Set(found).count, found.count, "each one once")
        XCTAssertEqual(Set(found), Set(SettingsCatalog.entries.map(\.id)))
    }

    /// AC-18: every control of a section can be reached from the list with Tab, and the list with the arrows.
    func testKeyboardReachesEveryControl() throws {
        let panel = window.window!
        XCTAssertTrue(panel.initialFirstResponder === window.sectionList)
        for (i, section) in window.sections.enumerated() {
            window.sectionList.selectRowIndexes([i], byExtendingSelection: false)
            XCTAssertEqual(window.section, section.id)
            panel.recalculateKeyViewLoop()
            var reached: [NSView] = [], next = window.sectionList.nextKeyView
            while let view = next, view !== window.sectionList, reached.count < 500 { reached.append(view); next = view.nextKeyView }
            for row in window.pane(section.id).rows where !row.view.isHiddenOrHasHiddenAncestor {
                for control in row.controls { XCTAssertTrue(reached.contains(control), "\(row.entry.id): \(type(of: control))") }
            }
            XCTAssertTrue(reached.contains(window.openFileButton), section.id.rawValue)
        }
    }

    /// AC-17.
    func testOneWindowThatRemembersItsSection() {
        let first = window
        window.show(.tree)
        app.showSettings(nil)
        XCTAssertTrue(window === first)
        XCTAssertEqual(window.section, .tree)
        window.window?.performClose(nil)
        XCTAssertFalse(window.window!.isVisible)
        app.showSettings(nil)
        XCTAssertTrue(window === first)
        XCTAssertEqual(window.section, .tree)
        XCTAssertEqual(window.sectionList.selectedRow, window.sections.firstIndex { $0.id == .tree })
    }

    /// AC-21.
    func testFileButtonIsInEverySection() throws {
        app.makeWindow()
        for section in window.sections {
            window.show(section.id)
            let content = window.window!.contentView!
            content.layoutSubtreeIfNeeded()
            let button = window.openFileButton
            XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(content.bounds.contains(button.convert(button.bounds, to: content)), section.id.rawValue)
        }
        window.openFileButton.performClick(nil)
        XCTAssertEqual(app.keyWindowController?.activeDocument?.fileURL?.lastPathComponent, "settings.json")
    }

    /// AC-16.
    func testPluginsOpenTheManager() throws {
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        defer {
            app.settingsWatcher?.cancel()
            PluginHost.shared = nil
            Document.onPluginTextChange = nil
            Document.diskLoader = nil
            Document.onPathChange = nil
        }
        window.show(.plugins)
        XCTAssertEqual(window.pane(.plugins).rows.count, 0)
        let button = try XCTUnwrap(views(in: window.pane(.plugins)).compactMap { $0 as? NSButton }.first)
        button.performClick(nil)
        XCTAssertEqual(PluginManagerWindowController.shared?.window?.isVisible, true)
    }

    /// AC-3: the menu and the window show the same.
    func testMenuAndWindowAgree() throws {
        app.toggleToolbar(nil)
        XCTAssertEqual(window.checkbox("showToolbar").state, .off)
        window.checkbox("showToolbar").performClick(nil)
        XCTAssertTrue(app.settings.showToolbar)
        let dark = NSMenuItem()
        dark.tag = AppSettings.Theme.allCases.firstIndex(of: .dark)!
        app.setTheme(dark)
        XCTAssertEqual(window.popUp("theme").chosenSetting, "dark")
        XCTAssertTrue(window.popUp("theme").chooseSetting("light"))
        dark.action = #selector(AppController.setTheme(_:))
        _ = app.validateMenuItem(dark)
        XCTAssertEqual(dark.state, .off)
        XCTAssertEqual(app.settings.theme, .light)
        XCTAssertTrue(window.popUp("theme").chooseSetting("system"))
    }

    /// AC-4: a wrong number is marked and not written, whatever is wrong with it.
    func testWrongNumberIsMarkedAndNotWritten() throws {
        try write(#"{"recentFilesLimit":20,"x":1}"#)
        let row = window.row("recentFilesLimit")
        for text in ["101", "-1", "", "2.5", "1,000", "1.0", "+5", "abc", "nan"] {
            window.type(text, into: "recentFilesLimit")
            XCTAssertFalse(row.message.isHidden, text)
            XCTAssertTrue(row.message.stringValue.contains("100"), row.message.stringValue)
            XCTAssertEqual(window.field("recentFilesLimit").stringValue, text)
            XCTAssertEqual(window.field("recentFilesLimit").textColor, .systemRed)
            XCTAssertEqual(try file()["recentFilesLimit"], .number(20))
        }
        // Another setting leaves the mark, the same number again or another one takes it away.
        app.toggleToolbar(nil)
        XCTAssertFalse(row.message.isHidden)
        XCTAssertEqual(window.field("recentFilesLimit").stringValue, "nan")
        window.type("20", into: "recentFilesLimit")
        XCTAssertTrue(row.message.isHidden)
        window.type("101", into: "recentFilesLimit")
        window.type(" 0 ", into: "recentFilesLimit")
        XCTAssertTrue(row.message.isHidden)
        XCTAssertEqual(window.field("recentFilesLimit").stringValue, "0")
        XCTAssertEqual(window.field("recentFilesLimit").textColor, .controlTextColor)
        XCTAssertEqual(app.recent.limit, 0)
        XCTAssertEqual(try file(), try JSONDecoder().decode(JSONValue.self, from: Data(#"{"recentFilesLimit":0,"showToolbar":false,"x":1}"#.utf8)))
        // So does a change from outside, and closing the window.
        window.type("101", into: "recentFilesLimit")
        try write(#"{"recentFilesLimit":30}"#)
        XCTAssertTrue(row.message.isHidden)
        XCTAssertEqual(window.field("recentFilesLimit").stringValue, "30")
        window.type("101", into: "recentFilesLimit")
        window.window?.performClose(nil)
        XCTAssertTrue(row.message.isHidden)
        XCTAssertEqual(window.field("recentFilesLimit").stringValue, "30")
    }

    /// The size of the terminal may be empty: then it is the size of the editor.
    func testEmptySizeOfTheTerminal() throws {
        window.type("20", into: "terminal.fontSize")
        XCTAssertEqual(app.settings.terminal.fontSize, 20)
        window.type("", into: "terminal.fontSize")
        XCTAssertNil(app.settings.terminal.fontSize)
        XCTAssertTrue(window.row("terminal.fontSize").message.isHidden)
        XCTAssertEqual(window.field("terminal.fontSize").placeholderString, "13")
        XCTAssertTrue(window.popUp("terminal.fontName").chooseSetting("Monaco"))
        XCTAssertEqual(app.settings.terminal.fontName, "Monaco")
        XCTAssertNil(app.settings.fontName)
    }

    /// AC-9, FR-16, for every setting of the window: the default is written, the rest of the file stays.
    func testResetWritesTheDefault() throws {
        let changed = AppSettings.changedForTests
        for entry in SettingsCatalog.entries {
            try write("{}")
            let button = window.row(entry.id).resetButton
            XCTAssertTrue(button.isHidden, entry.id)
            var root = SettingsCatalog.json(changed)
            root = SettingsFile.set(root, ["x"], .number(1))
            try write(String(decoding: JSONEncoder().encode(root), as: UTF8.self))
            XCTAssertFalse(button.isHidden, entry.id)
            button.performClick(nil)
            XCTAssertTrue(button.isHidden, entry.id)
            XCTAssertEqual(try file(), SettingsFile.set(root, entry.path[...], entry.defaultValue), entry.id)
        }
    }

    /// The text that was being typed does not come back after "Reset".
    func testResetEndsTyping() throws {
        try write(#"{"fontSize":20}"#)
        let field = window.sizeField, panel = window.window!
        panel.makeFirstResponder(field)
        (field.currentEditor() as! NSTextView).insertText("25", replacementRange: NSRange(location: 0, length: 2))
        window.row("fontSize").resetButton.performClick(nil)
        panel.makeFirstResponder(nil)
        XCTAssertEqual(app.settings.fontSize, 13)
        XCTAssertEqual(field.stringValue, "13")
        // Another section: what was typed counts.
        panel.makeFirstResponder(field)
        (field.currentEditor() as! NSTextView).insertText("25", replacementRange: NSRange(location: 0, length: 2))
        window.show(.tree)
        XCTAssertEqual(app.settings.fontSize, 25)
    }

    /// FR-36 of the languages: the question about a restart is asked only when the language in use changes.
    func testResetOfTheLanguage() throws {
        let language = L10n.language, variable = ProcessInfo.processInfo.environment["ZNOTES_LANG"]
        unsetenv("ZNOTES_LANG")
        defer {
            L10n.language = language
            if let variable { setenv("ZNOTES_LANG", variable, 1) }
        }
        let system = InterfaceLanguage.resolve(setting: "system"), other: LanguageTag = system == .english ? .russian : .english
        for (inUse, questions) in [(other, 1), (system, 0)] {
            L10n.language = inUse
            try write(#"{"language":"\#(other.code)"}"#)
            let before = Alerts.shown.filter { $0 == "restartForLanguage" }.count
            window.row("language").resetButton.performClick(nil)
            XCTAssertEqual(try file()["language"], .string("system"))
            XCTAssertEqual(window.languagePopUp.chosenSetting, "system")
            XCTAssertTrue(window.row("language").resetButton.isHidden)
            XCTAssertEqual(Alerts.shown.filter { $0 == "restartForLanguage" }.count, before + questions, inUse.code)
        }
    }

    /// NFR-1. The best of several: the machine may be busy.
    /// The goal is for Apple Silicon. The Intel runners of CI need 0.1 s, and up to 0.32 s when they are slow.
    func testOpensFast() {
        #if arch(arm64)
        let limit = 0.2
        #else
        let limit = 0.6
        #endif
        var best = Double.infinity
        for _ in 0..<5 {
            window.close()
            app.settingsWindow = nil
            let start = ProcessInfo.processInfo.systemUptime
            app.showSettings(nil)
            window.window?.displayIfNeeded()
            best = min(best, ProcessInfo.processInfo.systemUptime - start)
        }
        print("settings window: \(Int(best * 1000)) ms")
        XCTAssertLessThan(best, limit)
    }
}

private extension AppSettings {
    /// Every setting of the ready sections has another value than the default one.
    static var changedForTests: AppSettings {
        var s = AppSettings()
        (s.language, s.theme, s.askToSaveOnQuit, s.recentFilesLimit, s.showToolbar) = (L10n.language.code, .light, true, 3, false)
        (s.textFontName, s.fontName, s.fontSize) = ("Helvetica", "Menlo", 20)
        (s.terminal.fontName, s.terminal.fontSize) = ("Monaco", 14)
        (s.showHiddenFiles, s.treePageSize, s.treeSort, s.treeColumns, s.treeDateFormat) = (true, 50, .size, [.created], "YYYY-MM-DD")
        (s.wrapLines, s.showLineNumbers, s.showInvisibles, s.highlightCurrentLine) = (false, false, true, false)
        (s.limitMarkdownWidth, s.markdownWidthUnit, s.markdownWidthCharacters, s.markdownWidthPercent) = (true, .percent, 100, 50)
        (s.highlightBrackets, s.syntaxHighlighting, s.indentWithSpaces, s.tabWidth, s.textMargin) = (false, false, false, 2, 60)
        (s.defaultEncoding, s.defaultLineEnding, s.searchSpecialCharacters) = (.cp866, .crlf, true)
        (s.continueLists, s.validateJSON, s.autoComplete, s.closeHTMLTags, s.surroundSelection) = (false, false, false, false, false)
        (s.terminal.shell, s.terminal.shellArgs, s.terminal.env) = ("/bin/sh", ["-u"], ["A": "1"])
        (s.terminal.scrollbackLines, s.terminal.optionAsMeta, s.terminal.allowClipboardWrite) = (100, true, true)
        s.terminal.externalTerminal = "com.googlecode.iterm2"
        (s.colors.light, s.colors.dark) = (.dark, .light)
        return s
    }
}
