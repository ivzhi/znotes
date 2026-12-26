import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Every button without a readable title has a tooltip; the find bar fits its texts at any width.
/// The buttons that the terminal strip draws itself are in ConsoleStripToolTipTests.
final class ToolTipTests: XCTestCase {
    /// Window controllers hold their app `unowned` and AppKit still notifies closed windows later: apps outlive the test.
    private static var keepAlive: [Any] = []
    private var support: URL!
    private var app: AppController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-tips-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        Self.keepAlive.append(app!)
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    private func openWindow(tabs: Int = 1) -> MainWindowController {
        let wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        Self.keepAlive.append(wc)
        for _ in 0..<tabs {
            let doc = app.makeUntitledDocument(text: "")
            Self.keepAlive.append(doc)
            wc.addDocument(doc)
        }
        return wc
    }

    private func buttons(in view: NSView) -> [NSButton] {
        ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
    }

    /// Without a title, or with one that is a sign or an abbreviation: "Aa", "▶︎", "✕". A pop-up shows its value.
    private func needsToolTip(_ b: NSButton) -> Bool {
        if b is NSPopUpButton { return false }
        return b.imagePosition == .imageOnly || b.title.filter(\.isLetter).count < 3
    }

    /// The buttons without a title; fails for each that has no tooltip.
    @discardableResult
    private func check(_ window: NSWindow?, _ name: String, line: UInt = #line) throws -> Int {
        let found = buttons(in: try XCTUnwrap(window?.contentView, name, line: line)).filter(needsToolTip)
        for b in found {
            XCTAssertFalse(b.toolTip?.isEmpty ?? true, "\(name): “\(b.title)” \(b.accessibilityLabel() ?? "") \(b.frame) has no tooltip", line: line)
        }
        return found.count
    }

    func testEveryButtonWithoutTitleHasToolTip() throws {
        let wc = openWindow(tabs: 2)
        wc.pluginToolbar.update([
            PluginToolbarItem(pluginID: "p", kind: .button, state: 0, id: "bold", title: "Bold", symbol: "bold", commandID: "b", options: []),
            PluginToolbarItem(pluginID: "p", kind: .toggle, state: 0, id: "untitled", title: "", symbol: "italic", commandID: "i", options: []),
        ])
        wc.findBar.show(replace: true)
        // 14 commands and "more", × of two tabs, two of the plugin, Aa ◀︎ ▶︎ ✕ of the find bar.
        XCTAssertGreaterThanOrEqual(try check(wc.window, "main window"), 23)
        for b in [wc.statusBar.encodingButton, wc.statusBar.lineEndingButton, wc.statusBar.indentButton, wc.statusBar.consoleButton] {
            XCTAssertFalse(b.toolTip?.isEmpty ?? true, "status bar: \(b.title)")
        }

        let regex = RegexWindowController(stateURL: support.appendingPathComponent("regex.json"))
        let dates = DateCalcWindowController(style: DateInputStyle(locale: Locale(identifier: "ru_RU")))
        let settings = SettingsWindowController(app: app)
        Self.keepAlive.append(contentsOf: [regex, dates, settings])
        try check(regex.window, "regex editor")
        XCTAssertGreaterThan(try check(dates.window, "date calculator"), 0)
        try check(settings.window, "settings")
    }

    /// The tooltip of × is about closing, not the file name of the tab under it.
    func testTabCloseButtonSaysClose() {
        let wc = openWindow(tabs: 2)
        let tips = buttons(in: wc.tabBar).map(\.toolTip)
        XCTAssertEqual(tips, [L("Закрыть вкладку", "Close tab"), L("Закрыть вкладку (⌘W)", "Close tab (⌘W)")])
    }

    func testPluginButtonShowsTheShortcutOfItsCommand() {
        let bar = PluginToolbarView(frame: NSRect(x: 0, y: 0, width: 300, height: 30))
        let item = PluginToolbarItem(pluginID: "p", kind: .button, state: 0, id: "bold", title: "Bold", symbol: "bold", commandID: "b", options: [])
        bar.update([item])
        XCTAssertEqual(bar.button("bold")?.toolTip, "Bold")
        // The command may be registered after the button.
        bar.shortcut = { $0.commandID == "b" ? "⌥⌘B" : nil }
        bar.update([item])
        XCTAssertEqual(bar.button("bold")?.toolTip, "Bold (⌥⌘B)")
    }

    // MARK: Find bar

    func testReplacementMentionsGroupsOnlyForRegex() {
        let bar = FindBar(frame: NSRect(x: 0, y: 0, width: 800, height: 60))
        XCTAssertFalse(bar.replaceField.placeholderString!.contains("$1"))
        bar.regexBox.performClick(nil)
        XCTAssertTrue(bar.replaceField.placeholderString!.contains("$1"))
        XCTAssertTrue(bar.replaceField.placeholderString!.contains("\\1"))
        XCTAssertTrue(bar.replaceField.toolTip!.contains("$1"))
        bar.regexBox.performClick(nil)
        XCTAssertFalse(bar.replaceField.placeholderString!.contains("$1"))
        XCTAssertNil(bar.replaceField.toolTip)
    }

    func testFindBarFitsItsTextsAtAnyWidth() {
        let saved = L10n.language
        defer { L10n.language = saved }
        for language in InterfaceLanguage.choices {
            L10n.language = language
            for replace in [false, true] {
                // 420 is the narrowest window; the side panel leaves the editor even less.
                for width in [180, 240, 300, 420, 500, 640, 780, 900, 1400] as [CGFloat] {
                    let bar = FindBar(frame: NSRect(x: 0, y: 0, width: width, height: 30))
                    bar.show(replace: replace)
                    bar.setFrameSize(NSSize(width: width, height: bar.height(forWidth: width)))
                    bar.needsLayout = true
                    bar.layoutSubtreeIfNeeded()
                    let what = "\(language), width \(width), replace \(replace)"
                    let shown = bar.subviews.filter { !$0.isHidden && $0.frame.width > 0 }
                    for (i, v) in shown.enumerated() {
                        XCTAssertTrue(bar.bounds.contains(v.frame), "\(what): \(v) is outside")
                        for other in shown[(i + 1)...] { XCTAssertFalse(v.frame.intersects(other.frame), "\(what): \(v) and \(other) overlap") }
                        if let b = v as? NSButton, b.title != "✕" {
                            XCTAssertGreaterThanOrEqual(b.frame.width, b.fittingSize.width, "\(what): “\(b.title)” is cut")
                        }
                    }
                    guard width >= 420 else { continue }
                    XCTAssertGreaterThanOrEqual(bar.findField.frame.width, 150, "\(what): search field")
                    if replace {
                        bar.regexBox.state = .on
                        bar.refresh()
                        let hint = (bar.replaceField.placeholderString! as NSString).size(withAttributes: [.font: bar.replaceField.font!]).width
                        XCTAssertGreaterThanOrEqual(bar.replaceField.frame.width, hint + 8, "\(what): replacement hint")
                    }
                }
            }
        }
    }

    /// FR-21: "Escapes" is off at first, and new windows and the next launch get the last state.
    /// Changes that follow each other quickly are written together.
    private var savedSettings: AppSettings {
        app.settingsStore.flush()
        return AppSettings.load()
    }

    func testEscapesCheckboxIsRemembered() throws {
        let first = openWindow()
        XCTAssertEqual(first.findBar.specialsBox.state, .off)
        first.findBar.specialsBox.performClick(nil)
        XCTAssertTrue(savedSettings.searchSpecialCharacters)
        XCTAssertEqual(openWindow().findBar.specialsBox.state, .on)
        let next = AppController()
        Self.keepAlive.append(next)
        XCTAssertTrue(savedSettings.searchSpecialCharacters)
        first.findBar.specialsBox.performClick(nil)
        XCTAssertFalse(savedSettings.searchSpecialCharacters)
    }

    /// Narrowing the window adds a row to the bar and moves the text down, widening takes it back.
    func testEditorMakesRoomForTheRowsOfTheFindBar() throws {
        let wc = openWindow()
        let window = try XCTUnwrap(wc.window)
        wc.findBar.show(replace: true)
        func heights(_ width: CGFloat) throws -> CGFloat {
            window.setContentSize(NSSize(width: width, height: 500))
            for _ in 0..<3 { window.contentView!.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            let scroll = try XCTUnwrap(wc.activeDocument?.editor?.scrollView)
            XCTAssertEqual(scroll.frame.maxY, wc.findBar.frame.minY, "width \(width): the text starts under the bar")
            XCTAssertEqual(wc.findBar.frame.maxY, wc.editorHost.bounds.maxY, "width \(width)")
            return wc.findBar.frame.height
        }
        XCTAssertEqual(try heights(900), 2 * FindBar.rowHeight)
        XCTAssertEqual(try heights(420), 3 * FindBar.rowHeight)
        XCTAssertEqual(try heights(900), 2 * FindBar.rowHeight)
    }
}
