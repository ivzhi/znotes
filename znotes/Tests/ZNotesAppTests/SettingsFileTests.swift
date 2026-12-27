import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// settings.json changed, broken or deleted by another program while znotes runs.
final class SettingsFileTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!
    private var url: URL { AppPaths.settingsFile }
    private var window: SettingsWindowController { app.settingsWindow! }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-settings-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        AppSettings().save()
        launch()
    }

    private func launch() {
        app = AppController()
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        app.startSession()
        wc = app.windowControllers[0]
        EditorToolbarTests.keepAlive.append(contentsOf: [app!] + app.windowControllers)
    }

    override func tearDown() {
        chmod(support.path, 0o755)
        app.settingsWatcher?.cancel()
        app.settingsWindow?.window?.close()
        for doc in app.allDocuments { doc.isDirty = false }
        for w in app.windowControllers {
            if let sheet = w.window?.attachedSheet { w.window?.endSheet(sheet) }
            w.window?.close()
        }
        app.sessionQueue.sync {}
        PluginHost.shared = nil
        Document.onPluginTextChange = nil
        Document.diskLoader = nil
        Document.onPathChange = nil
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(15)
        while !condition(), Date() < end { pause(0.01) }
        XCTAssertTrue(condition(), what, line: line)
    }

    /// As another program does it: some write into the file, some replace it.
    private func edit(replacing: Bool = true, _ change: (inout [String: Any]) -> Void) throws {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        change(&root)
        try JSONSerialization.data(withJSONObject: root).write(to: url, options: replacing ? .atomic : [])
    }

    private var fontOnScreen: CGFloat { wc.activeDocument!.editor!.textView.font!.pointSize }

    /// AC-11, AC-22.
    func testOutsideChangeReachesTabsAndTheWindow() throws {
        let doc = wc.activeDocument!
        doc.editor!.textView.insertText("unsaved", replacementRange: NSRange(location: 0, length: 0))
        let version = doc.contentVersion
        try edit { $0["fontSize"] = 18 }
        waitUntil("replaced") { fontOnScreen == 18 }
        try edit(replacing: false) { $0["fontSize"] = 19 }
        waitUntil("written") { fontOnScreen == 19 }
        app.showSettings(nil)
        try edit { $0["fontSize"] = 20 }
        waitUntil("the open window") { window.sizeField.stringValue == "20" }
        XCTAssertEqual(doc.text, "unsaved")
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(doc.contentVersion, version)
    }

    /// The second write comes while the watcher moves on to the new file.
    func testTwoReplacementsInARowAreBothSeen() throws {
        for size in [21, 22] {
            try edit { $0["fontSize"] = size - 10 }
            pause(0.27) // the first one has been read, the new file is not watched yet
            try edit { $0["fontSize"] = size }
            waitUntil("\(size)") { app.settings.fontSize == Double(size) }
        }
    }

    func testFieldBeingEditedIsNotOverwrittenAndDoesNotBringTheOldValueBack() throws {
        app.showSettings(nil)
        let field = window.sizeField
        window.window?.makeFirstResponder(field)
        XCTAssertNotNil(field.currentEditor())
        try edit { $0["fontSize"] = 18 }
        waitUntil("applied") { app.settings.fontSize == 18 }
        window.window?.makeFirstResponder(nil)
        XCTAssertEqual(app.settings.fontSize, 18, "nothing was typed")
        XCTAssertEqual(field.stringValue, "18")

        window.window?.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("25", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try edit { $0["fontSize"] = 14 }
        waitUntil("applied") { app.settings.fontSize == 14 }
        XCTAssertEqual(field.currentEditor()?.string, "25")
        window.window?.makeFirstResponder(nil)
        XCTAssertEqual(app.settings.fontSize, 25)
        XCTAssertEqual(field.stringValue, "25")
    }

    /// AC-12.
    func testBrokenFileIsReportedAndLocksTheWindow() throws {
        try edit { $0["fontSize"] = 18 }
        waitUntil("18") { fontOnScreen == 18 }
        app.showSettings(nil)
        let good = try Data(contentsOf: url), broken = good.dropLast(3)
        try broken.write(to: url)
        waitUntil("the message") { wc.noticeBar.text.contains("settings.json") }
        XCTAssertFalse(wc.noticeBar.openSettingsButton.isHidden)
        XCTAssertEqual(fontOnScreen, 18)
        XCTAssertEqual(window.sizeField.stringValue, "18")
        XCTAssertFalse(window.unreadableWarning.isHidden)
        func enabled() -> [String] {
            window.sections.map(\.id).flatMap { section in
                window.show(section)
                return window.pane(section).rows.flatMap { row in (row.controls + [row.resetButton]).filter(\.isEnabled).map { _ in row.entry.id } }
            }
        }
        XCTAssertEqual(enabled(), [])
        XCTAssertTrue(window.openFileButton.isEnabled)
        XCTAssertEqual(try Data(contentsOf: url), broken)

        let second = app.makeWindow()
        EditorToolbarTests.keepAlive.append(second)
        XCTAssertFalse(second.noticeBar.text.isEmpty)
        second.noticeBar.close(nil)
        XCTAssertEqual(wc.noticeBar.text, "")

        try good.write(to: url)
        waitUntil("repaired") { window.unreadableWarning.isHidden }
        XCTAssertEqual(Set(enabled()).count, SettingsCatalog.entries.count, "every setting of the window")
        try broken.write(to: url)
        waitUntil("broken again") { !wc.noticeBar.text.isEmpty }
        wc.noticeBar.openSettingsButton.performClick(nil)
        XCTAssertEqual(app.keyWindowController?.activeDocument?.fileURL?.lastPathComponent, "settings.json")
    }

    func testBrokenFileAtLaunch() throws {
        try Data("{ broken".utf8).write(to: url)
        app.settingsWatcher?.cancel()
        launch()
        XCTAssertEqual(app.settings, AppSettings())
        XCTAssertTrue(wc.noticeBar.text.contains("settings.json"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{ broken")
    }

    /// The file is deleted, then a setting of a plugin is saved or the file is opened: nothing falls back to defaults.
    func testDeletedFileComesBackWithEverySetting() throws {
        let ways: [() -> Void] = [
            { XCTAssertTrue(self.app.plugins!.saveSettings("dev.x", ["a": .number(1)], in: nil)) },
            { self.app.openSettingsFile() },
            { self.app.toggleWrapLines(nil) },
        ]
        for (i, way) in ways.enumerated() {
            try edit { ($0["tabWidth"], $0["indentWithSpaces"]) = (2 + i, false) }
            waitUntil("applied") { app.settings.tabWidth == 2 + i }
            try FileManager.default.removeItem(at: url)
            pause(0.6)
            XCTAssertEqual(app.settings.tabWidth, 2 + i)
            way()
            app.settingsStore.flush()
            let restarted = SettingsStore()
            restarted.start()
            XCTAssertEqual(restarted.settings, app.settings, "\(i)")
            XCTAssertEqual(restarted.settings.tabWidth, 2 + i)
            XCTAssertFalse(restarted.settings.indentWithSpaces)
        }
        XCTAssertEqual(app.settings.plugins?["dev.x"]?["a"], .number(1))
        XCTAssertFalse(app.settings.wrapLines)
    }

    func testShellKeepsTheTemporarySizeAndANewSizeDoesNot() throws {
        app.changeFontSize(by: 3)
        app.writeTerminalSetting(["shell": "/bin/bash"])
        app.toggleLineNumbers(nil)
        XCTAssertEqual(app.settings.terminal.shell, "/bin/bash")
        XCTAssertEqual(fontOnScreen, 16)
        try edit { $0["fontSize"] = 14 }
        waitUntil("14") { fontOnScreen == 14 }
    }

    /// AC-23.
    func testFailedWriteChangesNothing() throws {
        try XCTSkipIf(getuid() == 0)
        chmod(url.path, 0o444)
        chmod(support.path, 0o555)
        app.showSettings(nil)
        window.type("20", into: "fontSize")
        XCTAssertEqual(window.sizeField.stringValue, "13")
        XCTAssertEqual(fontOnScreen, 13)
        XCTAssertEqual(app.settings.fontSize, 13)
        let sheet = wc.window?.attachedSheet?.contentView
        XCTAssertTrue(sheet != nil || Alerts.shown.contains("error"), "the user is told")
        chmod(support.path, 0o755)
    }

    /// A sheet would vanish with the app: the user has to see that the last change is lost.
    func testFailedWriteAtQuitWaitsForTheUser() throws {
        try XCTSkipIf(getuid() == 0)
        app.settingsStore.interval = 60 // on a busy machine every change takes longer than the usual one and is written at once
        for size in 14...20 { app.setSetting("fontSize", .number(Double(size))) }
        chmod(url.path, 0o444)
        chmod(support.path, 0o555)
        let before = Alerts.shown.count
        XCTAssertEqual(app.applicationShouldTerminate(NSApp), .terminateNow)
        XCTAssertEqual(Alerts.shown.dropFirst(before).filter { $0 == "settingsWriteFailed" }.count, 1)
        XCTAssertNil(wc.window?.attachedSheet)
        chmod(support.path, 0o755)
    }

    func testClosingTheWindowWritesWhatWaits() throws {
        app.showSettings(nil)
        app.settingsStore.interval = 60
        for size in 14...20 { app.setSetting("fontSize", .number(Double(size))) }
        XCTAssertNotEqual(AppSettings.load().fontSize, 20, "still waits")
        window.window?.performClose(nil)
        XCTAssertEqual(AppSettings.load().fontSize, 20)
    }

    /// An open file moved in the tree and a change of the settings from outside do not disturb each other.
    func testMovedOpenFileFollowsTheSettings() throws {
        let folder = support.appendingPathComponent("files/x")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = support.appendingPathComponent("files/a.txt")
        try Data("text".utf8).write(to: file)
        app.open([file], in: wc)
        let doc = wc.activeDocument!
        doc.editor!.textView.insertText("my ", replacementRange: NSRange(location: 0, length: 0))
        app.fileClipboard = FileClipboard(paths: [file.standardizedFileURL.path], isCut: true)
        app.paste(into: folder.standardizedFileURL.path, from: wc)
        waitUntil("moved") { app.transfer == nil && doc.fileURL?.deletingLastPathComponent().lastPathComponent == "x" }
        try edit { $0["fontSize"] = 17 }
        waitUntil("17") { fontOnScreen == 17 }
        XCTAssertEqual(doc.text, "my text")
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(wc.noticeBar.text, "")
    }
}
