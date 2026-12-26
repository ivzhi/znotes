import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesTerminal

/// "Colors" of the settings window: schemes, single colors, samples and the color panel of macOS.
final class ColorsPaneTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var pane: ColorsPane { app.settingsWindow!.pane(.colors) as! ColorsPane }
    private var row: (ColorTheme, String) -> ColorRow {
        { [unowned self] theme, key in pane.rows.first { $0.entry.id == "colors.\(theme.rawValue).\(key)" } as! ColorRow }
    }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-colors-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "second", 1)
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
        try write(#"{"theme":"dark"}"#)
        app.showSettings(nil)
        app.settingsWindow!.show(.colors)
        pane.show(.light)
    }

    override func tearDown() {
        app.settingsWindow?.window?.close()
        for w in app.windowControllers { w.window?.close() }
        NSApp.appearance = nil
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func write(_ json: String) throws {
        app.flushSettings()
        try Data(json.utf8).write(to: AppPaths.settingsFile)
        app.reloadSettings()
    }

    /// What settings.json has for the colors.
    private func saved() throws -> ColorSettings {
        app.flushSettings()
        return AppSettings.load(from: AppPaths.settingsFile).colors
    }

    private func choose(_ title: String) {
        pane.schemePopUp.selectItem(withTitle: title)
        pane.schemePopUp.sendAction(pane.schemePopUp.action, to: pane.schemePopUp.target)
    }

    private func type(_ text: String, into cell: ColorCell) {
        cell.field.stringValue = text
        cell.field.sendAction(cell.field.action, to: cell.field.target)
    }

    /// As the color panel does while the mouse moves.
    private func pick(_ color: UInt32, in cell: ColorCell) {
        cell.well.color = Theme.color(HexColor(rgb: color))
        cell.well.sendAction(cell.well.action, to: cell.well.target)
    }

    private var questions: Int { Alerts.shown.filter { $0 == "replaceColors" }.count }
    private func hex(_ color: NSColor?) -> String? { color.flatMap { HexColor($0)?.string } }

    /// AC-6: a scheme changes one theme, at once in open tabs.
    func testSchemeChangesOneTheme() throws {
        let wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 600, height: 400))
        let doc = app.makeUntitledDocument(text: "one")
        wc.addDocument(doc)
        let before = questions
        XCTAssertEqual(pane.schemePopUp.itemTitles, [L("По умолчанию", "Default", note: "a ready set of colors"), "Solarized"])
        choose("Solarized")
        XCTAssertEqual(questions, before, "the default colors are nobody's own")
        XCTAssertEqual(try saved().light, .solarized)
        XCTAssertEqual(try saved().dark, .dark)
        XCTAssertEqual(pane.schemePopUp.titleOfSelectedItem, "Solarized")
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            XCTAssertEqual(hex(doc.editor?.textView.backgroundColor), "#FDF6E3")
            XCTAssertEqual(hex(doc.editor?.textView.textColor), "#475B62")
        }
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            XCTAssertEqual(hex(doc.editor?.textView.backgroundColor), "#2E3440")
        }
        XCTAssertFalse(doc.isDirty)
        // The other half: the dark theme. A terminal without a shell gets the colors as an open one does.
        let session = ConsoleSession(cwd: "/", settings: TerminalSettings(), font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        defer { ConsoleRegistry.shared.remove(session) }
        let terminal = session.view
        terminal.appearance = NSAppearance(named: .darkAqua)
        pane.show(.dark)
        XCTAssertEqual(pane.schemePopUp.itemTitles, [L("По умолчанию", "Default", note: "a ready set of colors"), "Nord"])
        XCTAssertEqual(pane.schemePopUp.indexOfSelectedItem, 0)
        choose("Nord")
        XCTAssertEqual(questions, before)
        XCTAssertEqual(try saved().light, .solarized)
        XCTAssertEqual(try saved().dark, .nord)
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            XCTAssertEqual(hex(doc.editor?.textView.backgroundColor), "#242933")
        }
        terminal.colors = app.settings.colors
        XCTAssertEqual(hex(terminal.nativeBackgroundColor), "#2E3440")
        XCTAssertEqual(hex(terminal.nativeForegroundColor), "#D8DEE9")
    }

    /// "Reset Section" and "Reset All Settings…": the section is one theme, and the question says which one.
    func testResetOfTheSectionLeavesTheOtherTheme() throws {
        let window = app.settingsWindow!
        type("#102030", into: row(.light, "editorText").cells[0])
        pane.show(.dark)
        XCTAssertFalse(window.resetSectionButton.isEnabled, "nothing of the dark theme is changed")
        type("#FFEEDD", into: row(.dark, "editorText").cells[0])
        let light = try saved().light
        setenv("ZNOTES_TEST_ALERT_ANSWER", "second", 1)
        window.resetAllButton.performClick(nil)
        for row in [row(.light, "editorText"), row(.dark, "editorText")] { XCTAssertTrue(window.lastResetQuestion.contains(row.fullName), row.fullName) }
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        // A color still on its way from the color panel is reset, too, and does not come back.
        pick(0x101010, in: row(.dark, "editorBackground").cells[0])
        pick(0x111111, in: row(.dark, "editorBackground").cells[0])
        window.resetSectionButton.performClick(nil)
        XCTAssertTrue(window.lastResetQuestion.contains(row(.dark, "editorBackground").fullName))
        XCTAssertFalse(window.lastResetQuestion.contains(row(.light, "editorText").fullName))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(try saved().dark, .dark)
        XCTAssertEqual(try saved().light, light)
        XCTAssertFalse(window.resetSectionButton.isEnabled)
        pane.show(.light)
        XCTAssertTrue(window.resetSectionButton.isEnabled)
        window.resetSectionButton.performClick(nil)
        XCTAssertEqual(try saved(), ColorSettings())
    }

    /// AC-7: the other theme keeps its scheme, the sample of the dark theme is there while the light one is changed.
    func testOwnColorsAreFoundForEachTheme() throws {
        choose("Solarized")
        try write(##"{"colors":{"light":\##(String(decoding: try JSONEncoder().encode(ThemeColors.solarized.json), as: UTF8.self)),"dark":{"terminalBackground":"#102030"}}}"##)
        XCTAssertEqual(pane.schemePopUp.titleOfSelectedItem, "Solarized")
        XCTAssertEqual(hex(pane.samples[.dark]!.terminal.fillColor), "#102030")
        XCTAssertEqual(hex(pane.samples[.light]!.terminal.fillColor), "#EEE8D5")
        XCTAssertFalse(pane.samples[.dark]!.isHiddenOrHasHiddenAncestor)
        pane.show(.dark)
        XCTAssertEqual(pane.schemePopUp.titleOfSelectedItem, L("Свои цвета", "Custom Colors"))
        XCTAssertFalse(pane.samples[.light]!.isHiddenOrHasHiddenAncestor)
    }

    /// AC-8.
    func testOwnColorsAreReplacedAfterAQuestion() throws {
        type("#102030", into: row(.light, "editorText").cells[0])
        let own = try saved(), before = questions
        choose("Solarized")
        XCTAssertEqual(questions, before + 1)
        XCTAssertEqual(try saved(), own)
        XCTAssertEqual(pane.schemePopUp.titleOfSelectedItem, L("Свои цвета", "Custom Colors"))
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        choose("Solarized")
        XCTAssertEqual(try saved().light, .solarized)
        XCTAssertEqual(try saved().dark, .dark)
        XCTAssertEqual(pane.schemePopUp.itemTitles.count, 2)
    }

    /// AC-26: a warning, and the color is saved and in effect.
    func testLowContrastIsSavedWithAWarning() throws {
        let text = row(.light, "editorText")
        XCTAssertTrue(text.message.isHidden)
        type("#aaaaaa", into: text.cells[0])
        XCTAssertFalse(text.message.isHidden)
        XCTAssertTrue(text.message.stringValue.contains("2") && text.message.stringValue.contains(":1"), text.message.stringValue)
        XCTAssertEqual(text.cells[0].field.stringValue, "#AAAAAA")
        XCTAssertEqual(try saved().light.editorText.string, "#AAAAAA")
        XCTAssertEqual(app.settings.colors.light.editorText.string, "#AAAAAA")
        // The other half of the pair counts, too.
        type("#000000", into: row(.light, "editorBackground").cells[0])
        XCTAssertTrue(text.message.isHidden)
        type("#383A42", into: row(.light, "terminalBackground").cells[0])
        XCTAssertFalse(row(.light, "terminalText").message.isHidden)
    }

    func testWrongTextIsMarkedAndNotWritten() throws {
        let palette = row(.light, "terminalAnsi"), before = try saved()
        for text in ["", "red", "#12345", "#1234567"] {
            type(text, into: palette.cells[3])
            XCTAssertFalse(palette.message.isHidden, text)
            XCTAssertEqual(palette.cells[3].field.textColor, .systemRed)
            XCTAssertEqual(try saved(), before)
        }
        // Another color leaves the mark, a right one takes it away.
        type("0a1b2c", into: palette.cells[12])
        XCTAssertEqual(palette.cells[3].field.stringValue, "#1234567")
        XCTAssertFalse(palette.message.isHidden)
        type(" #0A0B0C ", into: palette.cells[3])
        XCTAssertTrue(palette.message.isHidden)
        var expected = before
        expected.light.terminalAnsi[12] = HexColor(rgb: 0x0A1B2C)
        expected.light.terminalAnsi[3] = HexColor(rgb: 0x0A0B0C)
        XCTAssertEqual(try saved(), expected)
        type("red", into: palette.cells[3])
        app.settingsWindow!.window!.performClose(nil)
        XCTAssertEqual(palette.cells[3].field.stringValue, "#0A0B0C")
    }

    /// The samples follow the mouse at once, the tabs less often; the last color always gets there.
    func testPickingIsAppliedAtMostEvery100ms() throws {
        let cell = row(.light, "editorBackground").cells[0]
        var changes = 0
        let onChange = app.settingsStore.onChange
        app.settingsStore.onChange = { changes += 1; onChange($0, $1) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3)) // the window is drawn for the first time
        let start = ProcessInfo.processInfo.systemUptime
        var i: UInt32 = 0
        while ProcessInfo.processInfo.systemUptime - start < 0.55 || i < 30 {
            i += 1
            pick(0xF00000 + i, in: cell)
            XCTAssertEqual(hex(pane.samples[.light]!.editor.fillColor), HexColor(rgb: 0xF00000 + i).string)
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertGreaterThan(changes, 1)
        XCTAssertLessThanOrEqual(changes, Int(elapsed / 0.1) + 1)
        XCTAssertEqual(try saved().light.editorBackground, HexColor(rgb: 0xF00000 + i))
    }

    /// Two colors of the palette within 100 ms: neither is lost.
    func testDraftsOfOneListAddUp() throws {
        let cells = row(.light, "terminalAnsi").cells
        for i in 0..<4 { pick(UInt32(0x100000 + i), in: cells[i]) }
        XCTAssertEqual(try saved().light.terminalAnsi[0..<4].map(\.string), ["#100000", "#100001", "#100002", "#100003"])
    }

    /// The color panel has no color to change once the window, the section or the theme is left.
    func testLeavingEndsPicking() throws {
        let window = app.settingsWindow!
        let leave: [(String, () -> Void)] = [("theme", { self.pane.show(.dark) }), ("section", { window.show(.fonts) }),
                                             ("window", { window.window!.performClose(nil) })]
        for (name, leave) in leave {
            app.showSettings(nil)
            window.show(.colors)
            pane.show(.light)
            let cell = row(.light, "editorBackground").cells[0]
            cell.well.activate(true)
            let panel = NSColorPanel.shared
            panel.orderFront(nil)
            pick(0xABCDE0, in: cell)
            pick(0xABCDEF, in: cell) // still waits
            leave()
            XCTAssertFalse(cell.well.isActive, name)
            XCTAssertFalse(panel.isVisible, name)
            XCTAssertEqual(app.settings.colors.light.editorBackground.string, "#ABCDEF", name)
            panel.color = .red
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            XCTAssertEqual(try saved().light.editorBackground.string, "#ABCDEF", name)
        }
    }

    /// A text in the field, without Enter.
    private func typing(_ text: String, in cell: ColorCell) throws {
        XCTAssertTrue(app.settingsWindow!.window!.makeFirstResponder(cell.field))
        let editor = try XCTUnwrap(cell.field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    /// The color typed before a scheme is chosen is one of the user's own: it is asked about, and it does not come back.
    func testSchemeAfterATextStillBeingTyped() throws {
        let cell = row(.light, "editorText").cells[0], window = app.settingsWindow!.window!, before = questions
        try typing("#102030", in: cell)
        choose("Solarized")
        XCTAssertEqual(questions, before + 1)
        XCTAssertEqual(try saved().light.editorText.string, "#102030", "cancelled")
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        try typing("#102031", in: cell)
        choose("Solarized")
        XCTAssertEqual(questions, before + 2)
        window.makeFirstResponder(nil)
        XCTAssertEqual(try saved().light, .solarized)
        XCTAssertEqual(pane.schemePopUp.titleOfSelectedItem, "Solarized")
        XCTAssertEqual(cell.field.stringValue, "#475B62")
    }

    /// The last one counts: a color picked after a text was typed, a text typed before its well is opened.
    func testPickingAfterATextStillBeingTyped() throws {
        let cell = row(.light, "editorText").cells[0], window = app.settingsWindow!.window!
        try typing("#102030", in: cell)
        cell.well.activate(true)
        XCTAssertEqual(app.settings.colors.light.editorText.string, "#102030")
        XCTAssertEqual(hex(cell.well.color), "#102030")
        for (typed, picked) in [("#102031", 0xAA0000), ("red", 0xBB0000)] {
            try typing(typed, in: cell) // the panel is still open
            pick(UInt32(picked), in: cell)
            window.makeFirstResponder(nil)
            XCTAssertEqual(try saved().light.editorText, HexColor(rgb: UInt32(picked)))
            XCTAssertEqual(cell.field.stringValue, HexColor(rgb: UInt32(picked)).string)
            XCTAssertTrue(cell.isRefused == false && row(.light, "editorText").message.isHidden)
        }
    }

    /// The color panel sends its color also to the text of the main window, which is a document behind the settings.
    func testPanelDoesNotColorTexts() throws {
        let file = support.appendingPathComponent("a.txt")
        try Data("one two".utf8).write(to: file)
        let wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 700, height: 400))
        app.open([file], in: wc)
        let doc = try XCTUnwrap(wc.activeDocument), editor = try XCTUnwrap(doc.editor?.textView)
        wc.showReplaceBar(nil)
        let search = try XCTUnwrap(wc.window?.firstResponder as? BreakFieldEditor)
        search.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        let regex = RegexWindowController.show(from: wc)
        defer { regex.window?.close() }
        regex.testView.string = "abc"
        let cell = row(.light, "terminalBackground").cells[0]
        cell.well.activate(true)
        try typing("#1020", in: cell)
        let typed = try XCTUnwrap(cell.field.currentEditor() as? NSTextView)

        for (name, view) in [("document", editor), ("search", search), ("regex", regex.testView), ("color field", typed)] {
            func color() -> NSColor? { view.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor }
            for length in [0, 3] {
                view.setSelectedRange(NSRange(location: 0, length: length))
                let before = color(), typing = view.typingAttributes[.foregroundColor] as? NSColor
                NSColorPanel.shared.color = .red
                NSApp.sendAction(#selector(NSTextView.changeColor(_:)), to: view, from: NSColorPanel.shared)
                XCTAssertEqual(color(), before, name)
                XCTAssertEqual(view.typingAttributes[.foregroundColor] as? NSColor, typing, name)
            }
        }
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.undoManager.canUndo)
        pick(0xABCDEF, in: cell)
        XCTAssertEqual(try saved().light.terminalBackground.string, "#ABCDEF")
    }

    func testBrokenFileLocksTheColors() throws {
        let cell = row(.light, "editorBackground").cells[0]
        cell.well.activate(true)
        NSColorPanel.shared.orderFront(nil)
        try write("{")
        XCTAssertFalse(cell.well.isActive)
        XCTAssertFalse(NSColorPanel.shared.isVisible)
        XCTAssertFalse(cell.well.isEnabled)
        XCTAssertFalse(cell.field.isEnabled)
        XCTAssertFalse(pane.schemePopUp.isEnabled)
        XCTAssertEqual(try String(contentsOf: AppPaths.settingsFile, encoding: .utf8), "{")
        try write("{}")
        XCTAssertTrue(cell.well.isEnabled)
        XCTAssertTrue(pane.schemePopUp.isEnabled)
    }

    /// FR-15: the theme in use is marked, whichever one is being changed.
    func testThemeInUseIsMarked() throws {
        func labels() -> [String] { (0..<2).map { pane.themeSwitch.label(forSegment: $0) ?? "" } }
        let light = L("Светлая", "Light"), dark = L("Тёмная", "Dark")
        XCTAssertEqual(labels(), [light, L("Тёмная (сейчас)", "Dark (in use)", note: "theme")])
        XCTAssertEqual(pane.themeSwitch.selectedSegment, 0)
        try write(#"{"theme":"light"}"#)
        pane.viewDidChangeEffectiveAppearance()
        XCTAssertEqual(labels(), [L("Светлая (сейчас)", "Light (in use)", note: "theme"), dark])
    }
}
