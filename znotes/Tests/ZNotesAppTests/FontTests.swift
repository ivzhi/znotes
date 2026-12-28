import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Two fonts: the per-tab choice, the settings window and settings.json, next to the real app and window controllers.
final class FontTests: XCTestCase {
    var support: URL!
    var app: AppController!
    var wc: MainWindowController!
    var doc: Document { wc.activeDocument! }
    var tv: ZTextView { doc.editor!.textView }
    var settingsWindow: SettingsWindowController { app.settingsWindow! }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-font-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1)
        AppSettings().save()
        app = AppController()
        EditorToolbarTests.keepAlive.append(app!)
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        EditorToolbarTests.keepAlive.append(wc!)
        add(text: "hello")
        wc.showWindow(nil)
    }

    override func tearDown() {
        app.settingsWindow?.window?.close()
        for w in app.windowControllers {
            if let sheet = w.window?.attachedSheet { w.window?.endSheet(sheet) }
            w.window?.close()
        }
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    @discardableResult
    private func add(text: String) -> Document {
        let d = app.makeUntitledDocument(text: text)
        EditorToolbarTests.keepAlive.append(d)
        wc.addDocument(d)
        d.undoManager.groupsByEvent = false
        return d
    }

    private func spin(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// A dead key or an input method leaves marked text. NSTextView brings the attributes from its start back when it
    /// ends, so a size changed meanwhile must not leave anything typed later in the old one.
    func testSizeChangeDuringCompositionLeavesOneSize() {
        for delta in [1.0, -1, 0] {
            app.changeFontSize(by: 0)
            if delta == 0 { app.changeFontSize(by: 3) }
            add(text: "first\nsecond\n")
            doc.undoManager.groupsByEvent = true
            spin()
            tv.setSelectedRange(NSRange(location: 5, length: 0))
            tv.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: tv.selectedRange())
            spin()
            app.changeFontSize(by: delta)
            XCTAssertFalse(tv.hasMarkedText(), "the composition has ended, \(delta)")
            XCTAssertEqual(tv.string, "first´\nsecond\n", "\(delta)")
            tv.setSelectedRange(NSRange(location: tv.text.length, length: 0))
            tv.insertText("third", replacementRange: tv.selectedRange())
            spin()
            let size = CGFloat(app.effectiveSettings.fontSize)
            let storage = tv.textStorage!
            storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) { font, range, _ in
                XCTAssertEqual((font as? NSFont)?.pointSize, size,
                               "\(delta): \((storage.string as NSString).substring(with: range).debugDescription)")
            }
            XCTAssertEqual((tv.typingAttributes[.font] as? NSFont)?.pointSize, size, "\(delta)")
        }
    }

    private func writeSettings(_ json: String) throws {
        try Data(json.utf8).write(to: AppPaths.settingsFile)
        app.reloadSettings()
    }

    private func file() throws -> [String: Any] {
        app.settingsStore.flush() // changes that follow each other quickly are written together
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.settingsFile)) as? [String: Any])
    }

    /// The font of every character of the tab, which must be one and the same.
    private func font(of d: Document, file: StaticString = #filePath, line: UInt = #line) throws -> NSFont {
        let storage = try XCTUnwrap(d.editor?.textView.textStorage, file: file, line: line)
        var range = NSRange()
        let f = try XCTUnwrap(storage.attribute(.font, at: 0, longestEffectiveRange: &range,
                                                in: NSRange(location: 0, length: storage.length)) as? NSFont, file: file, line: line)
        XCTAssertEqual(range.length, storage.length, "one font for the whole text", file: file, line: line)
        return f
    }

    private var systemMono: String { NSFont.monospacedSystemFont(ofSize: 13, weight: .regular).fontName }
    private var systemMain: String { NSFont.systemFont(ofSize: 13).fontName }

    private func choose(_ popUp: NSPopUpButton, _ name: String?, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(popUp.chooseSetting(name), "\(name ?? "system") offered", file: file, line: line)
    }

    private func type(_ size: String) {
        settingsWindow.type(size, into: "fontSize")
    }

    private var monoButton: (enabled: Bool, on: Bool) {
        wc.editorToolbar.refreshNow()
        return wc.editorToolbar.state(of: "monospaced")!
    }

    private func menuCheck() -> NSControl.StateValue {
        let item = NSMenuItem(title: "", action: #selector(MainWindowController.toggleMonospacedFont(_:)), keyEquivalent: "")
        XCTAssertTrue(wc.validateMenuItem(item))
        return item.state
    }

    // MARK: FR-9, FR-10, FR-11, NFR-4

    func testButtonAndMenuFollowTheTabAndSwitchingDoesNotTouchTheText() throws {
        let first = doc
        XCTAssertTrue(first.monospaced, "a new tab is monospaced")
        XCTAssertTrue(monoButton.on)
        XCTAssertEqual(menuCheck(), .on)
        XCTAssertEqual(try font(of: first).fontName, systemMono)
        XCTAssertNotNil(MenuBuilder.viewMenu().items.first { $0.action == #selector(MainWindowController.toggleMonospacedFont(_:)) })

        let version = first.contentVersion
        wc.editorToolbar.perform("monospaced")
        XCTAssertFalse(first.monospaced)
        XCTAssertFalse(monoButton.on)
        XCTAssertEqual(menuCheck(), .off)
        XCTAssertEqual(try font(of: first).fontName, systemMain)
        XCTAssertEqual(try font(of: first).pointSize, 13, "one size for both fonts")
        XCTAssertEqual(first.text, "hello")
        XCTAssertEqual(first.contentVersion, version)
        XCTAssertFalse(first.isDirty)
        XCTAssertFalse(first.undoManager.canUndo, "not an edit")

        let second = add(text: "world")
        XCTAssertTrue(monoButton.on, "the new tab")
        XCTAssertEqual(try font(of: second).fontName, systemMono)
        wc.activate(0)
        XCTAssertFalse(monoButton.on, "back to the first")
        XCTAssertEqual(menuCheck(), .off)
    }

    // MARK: FR-12

    func testReopenedClosedTabKeepsTheChoiceAndAFileOpenedAgainDoesNot() throws {
        let url = support.appendingPathComponent("note.txt")
        try Data("x".utf8).write(to: url)
        app.open([url], in: wc)
        doc.monospaced = false
        wc.removeTab(at: wc.activeIndex)
        app.reopenClosedTab(in: wc)
        XCTAssertEqual(doc.fileURL?.lastPathComponent, "note.txt")
        XCTAssertFalse(doc.monospaced, "reopened tab")
        XCTAssertFalse(monoButton.on)
        XCTAssertEqual(try font(of: doc).fontName, systemMain)

        wc.removeTab(at: wc.activeIndex)
        app.open([url], in: wc)
        XCTAssertTrue(doc.monospaced, "opened anew")
        XCTAssertEqual(wc.sessionState().tabs.map(\.monospaced), [true, true])
    }

    // MARK: Formatted text has its own choice

    func testFormattedTextHasItsOwnChoice() throws {
        let first = doc, version = first.contentVersion
        first.setTextColumn(true, plugin: "test")
        XCTAssertFalse(monoButton.on)
        XCTAssertEqual(menuCheck(), .off)
        XCTAssertEqual(try font(of: first).fontName, systemMain)

        wc.editorToolbar.perform("monospaced")
        XCTAssertTrue(monoButton.on)
        XCTAssertEqual(try font(of: first).fontName, systemMono)
        XCTAssertTrue(first.monospaced, "the source keeps its own")
        wc.editorToolbar.perform("monospaced")

        first.setTextColumn(false, plugin: "test")
        XCTAssertTrue(monoButton.on)
        XCTAssertEqual(menuCheck(), .on)
        XCTAssertEqual(try font(of: first).fontName, systemMono)
        wc.editorToolbar.perform("monospaced")
        XCTAssertEqual(try font(of: first).fontName, systemMain)
        XCTAssertFalse(first.formattedMonospaced)

        XCTAssertEqual(first.text, "hello")
        XCTAssertEqual(first.contentVersion, version)
        XCTAssertFalse(first.isDirty)
        XCTAssertFalse(first.undoManager.canUndo)
    }

    /// The button follows the mode by itself; the choice of the mode that is not shown does not touch the text.
    func testTheButtonFollowsTheModeAndAHiddenChoiceLaysNothingOut() throws {
        doc.setTextColumn(true, plugin: "test")
        let deadline = Date().addingTimeInterval(5)
        while wc.editorToolbar.button("monospaced")?.state != .off, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(wc.editorToolbar.button("monospaced")?.state, .off)
        doc.monospaced = false
        XCTAssertEqual(try font(of: doc).fontName, systemMain)
        doc.monospaced = true
        XCTAssertEqual(try font(of: doc).fontName, systemMain)
    }

    func testBothChoicesSurviveClosingTheTab() throws {
        let url = support.appendingPathComponent("note.txt")
        try Data("x".utf8).write(to: url)
        app.open([url], in: wc)
        (doc.monospaced, doc.formattedMonospaced) = (false, true)
        wc.removeTab(at: wc.activeIndex)
        app.reopenClosedTab(in: wc)
        XCTAssertFalse(doc.monospaced)
        XCTAssertTrue(doc.formattedMonospaced)
        doc.setTextColumn(true, plugin: "test")
        XCTAssertEqual(try font(of: doc).fontName, systemMono)

        wc.removeTab(at: wc.activeIndex)
        app.open([url], in: wc)
        XCTAssertFalse(doc.formattedMonospaced, "opened anew")
    }

    // MARK: AC-10, FR-15

    func testNewMainFontChangesOnlyMainTabsAndKeepsOtherKeys() throws {
        try writeSettings(#"{"fontName":"Menlo","fontSize":14,"myOwnKey":{"a":1},"wrapLines":false}"#)
        let main = doc
        main.monospaced = false
        let mono = add(text: "code")
        app.showSettings(nil)
        try choose(settingsWindow.textFontPopUp, "Helvetica")

        // A hidden tab gets the font when it is shown.
        wc.activate(0)
        XCTAssertEqual(try font(of: main).fontName, "Helvetica")
        XCTAssertEqual(try font(of: mono).fontName, "Menlo-Regular")
        XCTAssertEqual(try font(of: mono).pointSize, 14)
        let json = try file()
        XCTAssertEqual(json["textFontName"] as? String, "Helvetica")
        XCTAssertEqual(json["fontName"] as? String, "Menlo", "written by the user, not respelled")
        XCTAssertEqual(json["fontSize"] as? Int, 14)
        XCTAssertEqual(json["wrapLines"] as? Bool, false)
        XCTAssertEqual((json["myOwnKey"] as? [String: Int])?["a"], 1)

        try choose(settingsWindow.monoFontPopUp, "Monaco")
        wc.activate(1)
        XCTAssertEqual(try font(of: mono).fontName, "Monaco")
        XCTAssertEqual(try font(of: main).fontName, "Helvetica")
        try choose(settingsWindow.textFontPopUp, nil)
        wc.activate(0)
        XCTAssertEqual(try font(of: main).fontName, systemMain)
        XCTAssertNil(app.settings.textFontName)
    }

    // MARK: AC-11, FR-18

    func testTerminalTakesTheMonospacedFontInAMainFontTab() throws {
        try writeSettings(#"{"fontName":"Menlo","textFontName":"Helvetica"}"#)
        doc.monospaced = false
        XCTAssertEqual(try font(of: doc).fontName, "Helvetica")
        XCTAssertEqual(wc.makeConsoleContext(restored: nil).editorFontName, "Menlo")
    }

    // MARK: AC-12, FR-16

    func testBrokenSettingsFileIsNotOverwritten() throws {
        app.showSettings(nil)
        let broken = Data("{ \"fontName\": ".utf8)
        try broken.write(to: AppPaths.settingsFile)
        let before = Alerts.shown.filter { $0 == "settingsParseError" }.count

        try choose(settingsWindow.textFontPopUp, "Helvetica")
        XCTAssertEqual(try Data(contentsOf: AppPaths.settingsFile), broken)
        XCTAssertEqual(Alerts.shown.filter { $0 == "settingsParseError" }.count, before + 1)
        XCTAssertNil(app.settings.textFontName, "not applied")
        XCTAssertNil(settingsWindow.textFontPopUp.chosenSetting, "the control shows what is in effect")

        type("20")
        XCTAssertEqual(try Data(contentsOf: AppPaths.settingsFile), broken)
        XCTAssertEqual(try font(of: doc).pointSize, 13)
        XCTAssertEqual(settingsWindow.sizeField.stringValue, "13")
    }

    // MARK: FR-14

    func testSettingsWindowListsSizeLimitsAndSingleInstance() throws {
        try writeSettings(#"{"fontName":"Helvetica"}"#) // a proportional font chosen by hand as the monospaced one
        app.showSettings(nil)
        let window = try XCTUnwrap(settingsWindow.window)
        let mono = settingsWindow.monoFontPopUp.itemArray.compactMap { ($0.representedObject as? JSONValue)?.stringValue }
        XCTAssertTrue(mono.contains("Menlo-Regular") && mono.contains("Monaco"), "\(mono)")
        for name in mono where name != "Helvetica" {
            let f = try XCTUnwrap(NSFont(name: name, size: 13), name)
            let traits = NSFontManager.shared.traits(of: f)
            XCTAssertTrue(f.isFixedPitch || traits.contains(.fixedPitchFontMask), "\(name) is monospaced")
        }
        XCTAssertEqual(settingsWindow.monoFontPopUp.chosenSetting, "Helvetica", "the current one")
        XCTAssertEqual(settingsWindow.textFontPopUp.numberOfItems, FontCatalog.installed(monospacedOnly: false).count + 1,
                       "every installed family and the system font")

        for size in ["6", "72", "13,5"] {
            type(size)
            XCTAssertEqual(app.settings.fontSize, Double(size.replacingOccurrences(of: ",", with: ".")))
        }
        for size in ["100", "5,9", "abc", ""] {
            type(size)
            XCTAssertEqual(try file()["fontSize"] as? Double, 13.5, "not written: \(size)")
        }
        let stepper = try XCTUnwrap(settingsWindow.row("fontSize") as? NumberRow).stepper
        XCTAssertEqual(stepper.minValue, 6)
        XCTAssertEqual(stepper.maxValue, 72)

        app.showSettings(nil) // ⌘, again
        XCTAssertTrue(settingsWindow.window === window)
        XCTAssertTrue(MenuBuilder.systemMainMenu().items[0].submenu!.items.contains {
            $0.action == #selector(AppController.showSettings(_:)) && $0.keyEquivalent == ","
        })
    }

    func testSizeFromTheWindowReplacesTheTemporaryZoom() throws {
        app.showSettings(nil)
        app.changeFontSize(by: 3)
        XCTAssertEqual(try font(of: doc).pointSize, 16)
        XCTAssertEqual(settingsWindow.sizeField.stringValue, "13", "the window shows the saved size")
        try choose(settingsWindow.monoFontPopUp, "Monaco")
        XCTAssertEqual(try font(of: doc).pointSize, 16, "a font choice keeps the zoom")
        type("20")
        XCTAssertEqual(try font(of: doc).pointSize, 20)
        XCTAssertEqual(app.effectiveSettings.fontSize, 20)
    }

    // MARK: FR-17

    func testMissingFontIsReportedAndItsNameKept() throws {
        try writeSettings(#"{"textFontName":"NoSuchFont-42"}"#)
        doc.monospaced = false
        XCTAssertEqual(try font(of: doc).fontName, systemMain)
        app.showSettings(nil)
        XCTAssertFalse(settingsWindow.row("textFontName").message.isHidden)
        XCTAssertTrue(settingsWindow.row("textFontName").message.stringValue.contains("NoSuchFont-42"))
        XCTAssertTrue(settingsWindow.row("fontName").message.isHidden)
        XCTAssertEqual(settingsWindow.textFontPopUp.chosenSetting, "NoSuchFont-42")
        type("15")
        XCTAssertEqual(try file()["textFontName"] as? String, "NoSuchFont-42")
    }

    // MARK: settings.json open in a tab

    private func openSettingsTab() -> Document {
        app.showSettings(nil)
        settingsWindow.openFileButton.performClick(nil)
        XCTAssertEqual(doc.fileURL?.lastPathComponent, "settings.json")
        return doc
    }

    func testCleanSettingsTabIsRereadSilently() throws {
        let tab = openSettingsTab(), asked = Alerts.shown.count
        try choose(settingsWindow.monoFontPopUp, "Monaco")
        spin(0.8) // the file watcher fires after 0.25 s
        XCTAssertEqual(Array(Alerts.shown.dropFirst(asked)), [], "no question")
        XCTAssertTrue(tab.text.contains("Monaco"), tab.text)
        XCTAssertFalse(tab.isDirty)
    }

    func testEditedSettingsTabStillAsks() throws {
        let tab = openSettingsTab(), asked = Alerts.shown.count
        tab.undoManager.groupsByEvent = true
        tv.insertText(" ", replacementRange: NSRange(location: 0, length: 0))
        try choose(settingsWindow.monoFontPopUp, "Monaco")
        // The file watcher asks after 0.25 s, later on a loaded machine. The deadline only stops a hung test.
        let deadline = Date().addingTimeInterval(10)
        while Alerts.shown.count == asked && Date() < deadline { spin(0.01) }
        XCTAssertEqual(Array(Alerts.shown.dropFirst(asked)), ["changedOnDisk"], "the watcher asks")
        // The answer of the test is queued on the main queue: let it arrive, then look at the file once more.
        let answered = expectation(description: "answered")
        DispatchQueue.main.async { answered.fulfill() }
        wait(for: [answered], timeout: 10)
        app.checkDisk(tab, in: wc)
        XCTAssertEqual(Array(Alerts.shown.dropFirst(asked)), ["changedOnDisk"], "asked once")
        XCTAssertFalse(tab.text.contains("Monaco"), "the edits are still there")
    }

    func testRereadOfTheSettingsTabKeepsTheCursorAndSelection() throws {
        let tab = openSettingsTab()
        for selection in [NSRange(location: 10, length: 0), NSRange(location: 5, length: 12)] {
            tv.setSelectedRange(selection)
            type(selection.length == 0 ? "15" : "16")
            app.settingsStore.flush()
            XCTAssertEqual(tv.selectedRange(), selection)
            try choose(settingsWindow.monoFontPopUp, selection.length == 0 ? "Monaco" : nil)
            app.settingsStore.flush()
            XCTAssertEqual(tv.selectedRange(), selection)
        }
        XCTAssertFalse(tab.isDirty)
    }

    func testSelectionStaysInsideAShorterRereadText() throws {
        try writeSettings(#"{"fontName":"Menlo","myOwnKey":"\#(String(repeating: "x", count: 2000))"}"#)
        let tab = openSettingsTab()
        let long = (tab.text as NSString).length
        tv.setSelectedRange(NSRange(location: 3, length: long - 3))
        try Data(#"{"fontName":"Menlo"}"#.utf8).write(to: AppPaths.settingsFile)
        type("15")
        let short = (tab.text as NSString).length
        XCTAssertLessThan(short, long)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 3, length: short - 3))

        tv.setSelectedRange(NSRange(location: short, length: 0))
        try Data("{}".utf8).write(to: AppPaths.settingsFile)
        type("16")
        app.settingsStore.flush()
        XCTAssertEqual(tv.selectedRange(), NSRange(location: (tab.text as NSString).length, length: 0))
    }

    func testSelectionBelowAChangedLineStaysOnItsText() throws {
        app.showSettings(nil)
        try choose(settingsWindow.monoFontPopUp, "Monaco") // the file in the layout the app writes
        let tab = openSettingsTab()
        XCTAssertTrue(tab.text.range(of: "wrapLines")!.lowerBound > tab.text.range(of: "fontName")!.lowerBound, "below")
        func select(_ s: String) { tv.setSelectedRange((tab.text as NSString).range(of: s)) }
        func selected() -> String { (tab.text as NSString).substring(with: tv.selectedRange()) }
        // A longer value, a shorter one and a longer one again.
        for name in ["Menlo-Regular", "Monaco", "Menlo-Regular"] {
            select(#""wrapLines""#)
            try choose(settingsWindow.monoFontPopUp, name)
            app.settingsStore.flush()
            XCTAssertTrue(tab.text.contains(name))
            XCTAssertEqual(selected(), #""wrapLines""#, name)
        }
        select(#""wrapLines""#)
        try choose(settingsWindow.textFontPopUp, "Helvetica")
        app.settingsStore.flush()
        XCTAssertEqual(selected(), #""wrapLines""#, "another line changed")

        let cursor = (tab.text as NSString).range(of: #""wrapLines""#).location
        tv.setSelectedRange(NSRange(location: cursor, length: 0))
        try choose(settingsWindow.monoFontPopUp, "Monaco")
        app.settingsStore.flush()
        XCTAssertEqual(tv.selectedRange().location, (tab.text as NSString).range(of: #""wrapLines""#).location)
    }

    // MARK: the settings window with unusual input

    /// The window asks the current layout what key 13 gives with ⌘, so the characters of the event stand for
    /// what a Russian layout would put there.
    private func press(_ characters: String, ignoringModifiers: String, _ flags: NSEvent.ModifierFlags,
                       keyCode: UInt16 = 13) throws -> Bool {
        let window = try XCTUnwrap(settingsWindow.window)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                   windowNumber: window.windowNumber, context: nil, characters: characters,
                                                   charactersIgnoringModifiers: ignoringModifiers, isARepeat: false,
                                                   keyCode: keyCode))
        return window.performKeyEquivalent(with: event)
    }

    func testCommandWClosesTheSettingsWindowInAnyLayoutAndWithCapsLock() throws {
        for (characters, ignoring, flags) in [("w", "w", NSEvent.ModifierFlags.command),
                                              ("w", "ц", .command),
                                              ("W", "W", [.command, .capsLock]),
                                              ("W", "Ц", [.command, .capsLock]),
                                              ("Ц", "Ц", [.command, .capsLock])] { // "Russian – PC"
            app.showSettings(nil)
            XCTAssertTrue(settingsWindow.window!.isVisible)
            XCTAssertTrue(try press(characters, ignoringModifiers: ignoring, flags), "\(characters) \(flags.rawValue)")
            XCTAssertFalse(settingsWindow.window!.isVisible, "\(characters) \(flags.rawValue)")
        }
        app.showSettings(nil)
        _ = try press("w", ignoringModifiers: "w", [.command, .option])
        XCTAssertTrue(settingsWindow.window!.isVisible, "⌥⌘W is another command")
        _ = try press("q", ignoringModifiers: "q", .command, keyCode: 12)
        XCTAssertTrue(settingsWindow.window!.isVisible, "another key")
    }

    func testHugeSizeInTheFileOpensTheSettingsWindow() throws {
        try writeSettings(#"{"fontSize":1e20}"#)
        app.showSettings(nil)
        XCTAssertEqual(settingsWindow.sizeField.stringValue, "72")
    }

    func testFontLabelsShareTheBaselineOfTheirPopUps() throws {
        app.showSettings(nil)
        let content = try XCTUnwrap(settingsWindow.window?.contentView)
        for id in ["language", "theme", "textFontName", "fontName", "terminal.fontName", "treeSort"] {
            let row = settingsWindow.row(id)
            content.layoutSubtreeIfNeeded()
            let label = try XCTUnwrap(row.caption), popUp = row.view
            // Auto Layout aligns alignment rects, and the baseline offset counts from their bottom. The frame of a
            // pop-up button reaches below that on macOS 15, so measuring from the frame is 4 points off there.
            func baseline(_ v: NSView) throws -> CGFloat {
                let r = try XCTUnwrap(v.superview).convert(v.alignmentRect(forFrame: v.frame), to: content)
                return content.isFlipped ? r.maxY - v.lastBaselineOffsetFromBottom : r.minY + v.lastBaselineOffsetFromBottom
            }
            XCTAssertEqual(try baseline(label), try baseline(popUp), accuracy: 0.5, id)
        }
    }

    // MARK: undo and redo keep the current look

    private func edit(_ change: () -> Void) {
        doc.undoManager.beginUndoGrouping()
        change()
        doc.undoManager.endUndoGrouping()
    }

    private func assertCurrentLook(_ d: Document, _ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let storage = try XCTUnwrap(d.editor?.textView.textStorage)
        let current = d.editor!.textView.typingAttributes
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { a, range, _ in
            XCTAssertEqual(a[.font] as? NSFont, current[.font] as? NSFont, "\(message): font at \(range)", file: file, line: line)
            XCTAssertEqual(a[.foregroundColor] as? NSColor, current[.foregroundColor] as? NSColor,
                           "\(message): color at \(range)", file: file, line: line)
            XCTAssertEqual(a[.paragraphStyle] as? NSParagraphStyle, current[.paragraphStyle] as? NSParagraphStyle,
                           "\(message): paragraph at \(range)", file: file, line: line)
        }
    }

    func testUndoAndRedoUseTheCurrentFontSizeAndColor() throws {
        edit { tv.insertText(" world", replacementRange: NSRange(location: 5, length: 0)) }
        edit { tv.insertText("", replacementRange: NSRange(location: 0, length: 11)) }
        // Everything about the look changes while the text is away.
        doc.monospaced = false
        try writeSettings(##"{"textFontName":"Helvetica","fontSize":19,"tabWidth":8,"colors":{"light":{"editorText":"#FF0000"},"dark":{"editorText":"#00FF00"}}}"##)
        doc.undoManager.undo()
        XCTAssertEqual(tv.string, "hello world")
        XCTAssertEqual(try font(of: doc).fontName, "Helvetica")
        XCTAssertEqual(try font(of: doc).pointSize, 19)
        try assertCurrentLook(doc, "undo of a deletion")

        doc.undoManager.undo()
        XCTAssertEqual(tv.string, "hello")
        app.changeFontSize(by: 4)
        doc.monospaced = true
        doc.undoManager.redo()
        XCTAssertEqual(tv.string, "hello world")
        XCTAssertEqual(try font(of: doc).fontName, systemMono)
        XCTAssertEqual(try font(of: doc).pointSize, 23)
        try assertCurrentLook(doc, "redo of typing")
    }
}
