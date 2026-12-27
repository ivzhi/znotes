import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The sections "Editor" and "Terminal" of the settings window.
final class EditorTerminalPaneTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var window: SettingsWindowController { app.settingsWindow! }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-panes-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        app = AppController()
        app.externalTerminalHostOverride = Installed(ids: ["com.apple.Terminal", "com.googlecode.iterm2"])
        EditorToolbarTests.keepAlive.append(app!)
        try write("{}")
        app.showSettings(nil)
    }

    override func tearDown() {
        app.settingsWindow?.window?.close()
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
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

    private func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }

    /// Puts the cursor into the field and replaces its text, without leaving it.
    @discardableResult
    private func edit(_ id: String, _ text: String) -> NSTextView {
        let field = (window.row(id) as! TextRow).field
        window.window!.makeFirstResponder(field)
        let editor = field.currentEditor() as! NSTextView
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        return editor
    }

    private func leave() { window.window!.makeFirstResponder(nil) }

    /// AC-2.
    func testOneKeyIsWritten() throws {
        try write(#"{"x":1,"plugins":{"a":{"b":2}}}"#)
        let wc = app.makeWindow()
        wc.newDocument(nil)
        window.checkbox("wrapLines").performClick(nil)
        XCTAssertFalse(app.settings.wrapLines)
        XCTAssertEqual(wc.activeDocument?.editor?.textView.textContainer?.widthTracksTextView, false)
        XCTAssertEqual(try file(), try json(#"{"x":1,"plugins":{"a":{"b":2}},"wrapLines":false}"#))
    }

    /// AC-4.
    func testTabWidthAndScrollbackRefuseWhatIsNotAWholeNumberInRange() throws {
        for (id, texts) in ["tabWidth": ["99", "", "0", "1,0"], "terminal.scrollbackLines": ["10,000", "1,000", "10 000", "100001"]] {
            for text in texts {
                window.type(text, into: id)
                XCTAssertFalse(window.row(id).message.isHidden, text)
                XCTAssertEqual(try file(), .object([:]), text)
            }
        }
        window.type("10000", into: "terminal.scrollbackLines")
        XCTAssertEqual(app.settings.terminal.scrollbackLines, 10_000)
        for (text, size) in [("13,5", 13.5), ("14.5", 14.5)] {
            window.type(text, into: "fontSize")
            XCTAssertEqual(app.settings.fontSize, size)
        }
    }

    /// AC-5, AC-19.
    func testShellIsWrittenWhenTheFieldIsLeft() throws {
        XCTAssertEqual(window.row("terminal.shell").note?.stringValue, L("Для новых вкладок.", "For new tabs."))
        edit("terminal.shell", "/bin/sh")
        XCTAssertEqual(try file(), .object([:]))
        leave()
        XCTAssertEqual(app.settings.terminal.shell, "/bin/sh")
        for wrong in ["/no/such/shell", "sh", "/bin"] {
            window.type(wrong, into: "terminal.shell")
            XCTAssertFalse(window.row("terminal.shell").message.isHidden, wrong)
            XCTAssertEqual(app.settings.terminal.shell, "/bin/sh", wrong)
        }
        window.type("", into: "terminal.shell")
        XCTAssertNil(app.settings.terminal.shell)
        XCTAssertTrue(window.row("terminal.shell").message.isHidden)
    }

    func testShellChosenFromTheList() throws {
        let box = try XCTUnwrap((window.row("terminal.shell") as? ShellRow)?.field as? NSComboBox)
        let i = box.indexOfItem(withObjectValue: "/bin/bash")
        XCTAssertNotEqual(i, NSNotFound)
        box.selectItem(at: i)
        XCTAssertEqual(app.settings.terminal.shell, "/bin/bash")
    }

    /// A shell of the file that is not there stays.
    func testMissingShellOfTheFile() throws {
        try write(#"{"terminal":{"shell":"/no/such/shell"}}"#)
        let row = window.row("terminal.shell")
        XCTAssertFalse(row.message.isHidden)
        XCTAssertEqual((row as! TextRow).field.stringValue, "/no/such/shell")
        XCTAssertEqual(try file(), try json(#"{"terminal":{"shell":"/no/such/shell"}}"#))
    }

    /// AC-25: the shell gets one argument for each line.
    func testArgumentsAreLines() throws {
        window.type("/bin/sh", into: "terminal.shell")
        let editor = edit("terminal.shellArgs", "-c")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:))) // Enter does not leave the field
        editor.insertText(#"echo "a b"; exec zsh"#, replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertNil(try file()["terminal"]?["shellArgs"])
        leave()
        XCTAssertEqual(app.settings.terminal.shellArgs, ["-c", #"echo "a b"; exec zsh"#])

        let launch = try ShellResolver.resolve(settings: app.settings.terminal)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertTrue(String(decoding: printed, as: UTF8.self).hasPrefix("a b\n"))

        edit("terminal.shellArgs", "")
        leave()
        XCTAssertEqual(app.settings.terminal.shellArgs, [])
    }

    func testArgumentWithALineBreakIsOnlyShown() throws {
        let settings = #"{"terminal":{"shellArgs":["-c","a\nb"]}}"#
        try write(settings)
        let row = window.row("terminal.shellArgs") as! TextRow
        XCTAssertFalse(row.field.isEditable)
        XCTAssertFalse(row.message.isHidden)
        leave()
        XCTAssertEqual(try file(), try json(settings))
        row.resetButton.performClick(nil)
        XCTAssertTrue(row.field.isEditable)
        XCTAssertTrue(row.message.isHidden)
    }

    func testEnvironment() throws {
        edit("terminal.env", "B=x = y \nA=\n\nC= 1")
        leave()
        XCTAssertEqual(app.settings.terminal.env, ["A": "", "B": "x = y ", "C": " 1"])
        let row = window.row("terminal.env") as! TextRow
        XCTAssertEqual(row.field.stringValue, "A=\nB=x = y \nC= 1")
        for wrong in ["A", "=1", " =1", "A =1", "  B=2", "export FOO=bar", "A=1\nA=2"] {
            edit("terminal.env", wrong)
            leave()
            XCTAssertFalse(row.message.isHidden, wrong)
            XCTAssertEqual(row.field.stringValue, wrong)
            XCTAssertEqual(app.settings.terminal.env, ["A": "", "B": "x = y ", "C": " 1"], wrong)
        }
    }

    /// macOS does not correct what goes to the shell.
    func testNothingIsReplacedWhileTyping() {
        for id in ["terminal.shell", "terminal.shellArgs", "terminal.env"] {
            let editor = edit(id, "a")
            XCTAssertFalse(editor.isAutomaticQuoteSubstitutionEnabled, id)
            XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled, id)
            XCTAssertFalse(editor.isAutomaticTextReplacementEnabled, id)
            XCTAssertFalse(editor.isAutomaticSpellingCorrectionEnabled, id)
            leave()
        }
    }

    /// The field grows with the text.
    func testListFieldIsAsHighAsItsText() {
        let field = (window.row("terminal.env") as! TextRow).field
        window.window!.contentView!.layoutSubtreeIfNeeded()
        let empty = field.frame.height
        edit("terminal.env", (1...10).map { "A\($0)=1" }.joined(separator: "\n"))
        window.window!.contentView!.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(field.frame.height, empty * 2)
    }

    func testClipboardHasAnExplanation() {
        let note = window.row("terminal.allowClipboardWrite").note?.stringValue ?? ""
        XCTAssertTrue(note.contains(L("буфер обмена", "clipboard")), note)
    }

    func testExternalTerminal() throws {
        let popUp = window.popUp("terminal.externalTerminal")
        XCTAssertEqual(popUp.itemTitles, ["Terminal", "iTerm2"])
        XCTAssertNil(popUp.chosenSetting)
        XCTAssertTrue(popUp.chooseSetting("com.googlecode.iterm2"))
        XCTAssertEqual(app.settings.terminal.externalTerminal, "com.googlecode.iterm2")
        // The standard one named in the file is the standard one.
        try write(#"{"terminal":{"externalTerminal":"com.apple.Terminal"}}"#)
        XCTAssertEqual(popUp.titleOfSelectedItem, "Terminal")
        XCTAssertTrue(window.row("terminal.externalTerminal").message.isHidden)
        try write(#"{"terminal":{"externalTerminal":"org.alacritty"}}"#)
        XCTAssertEqual(popUp.chosenSetting, "org.alacritty")
        XCTAssertFalse(window.row("terminal.externalTerminal").message.isHidden)
    }

    /// AC-20, with "Reset Section" of the neighbour: the text being typed counts, the other section stays.
    func testResetOfTheSectionTerminal() throws {
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        defer { unsetenv("ZNOTES_TEST_ALERT_ANSWER") }
        try write(#"{"wrapLines":false,"terminal":{"shellArgs":["-c","a\nb"],"scrollbackLines":7}}"#)
        window.show(.terminal)
        edit("terminal.env", "A=1")
        window.resetSectionButton.performClick(nil)
        for name in [L("Аргументы shell", "Shell arguments"), L("Переменные окружения", "Environment variables")] {
            XCTAssertTrue(window.lastResetQuestion.contains(name), window.lastResetQuestion)
        }
        XCTAssertEqual(app.settings.terminal, TerminalSettings())
        XCTAssertFalse(app.settings.wrapLines)
        XCTAssertEqual((window.row("terminal.env") as! TextRow).field.stringValue, "")
        XCTAssertTrue((window.row("terminal.shellArgs") as! TextRow).field.isEditable)
        XCTAssertFalse(window.resetSectionButton.isEnabled)
    }

    /// AC-24.
    func testTemporarySizeStaysUntilTheSizeIsChosen() throws {
        app.changeFontSize(by: 3)
        window.checkbox("showLineNumbers").performClick(nil)
        XCTAssertEqual(app.effectiveSettings.fontSize, 16)
        window.type("14", into: "fontSize")
        XCTAssertEqual(app.effectiveSettings.fontSize, 14)
    }
}

private struct Installed: ExternalTerminalHost {
    let ids: [String]
    func applicationURL(bundleID: String) -> URL? { ids.contains(bundleID) ? URL(fileURLWithPath: "/Applications/x.app") : nil }
    func openFolder(_ folder: URL, withApplicationAt app: URL) throws {}
    func run(executable: URL, arguments: [String]) throws {}
}
