import AppKit
import XCTest
@testable import ZNotesCore
@testable import ZNotesTerminal

/// Changed settings in open terminal tabs.
final class ConsoleSettingsTests: XCTestCase {
    private func context(_ size: Double, optionAsMeta: Bool = false) -> ConsoleContext {
        var settings = TerminalSettings()
        settings.shell = "/bin/cat"
        settings.shellArgs = ["-u"]
        settings.optionAsMeta = optionAsMeta
        return ConsoleContext(settings: settings, editorFontName: nil, editorFontSize: size, restored: nil,
                              defaultCwd: { "/" }, appVersion: "1", localeIdentifier: "en_US")
    }

    private func terminal(in view: NSView) -> ZConsoleView? {
        (view as? ZConsoleView) ?? view.subviews.lazy.compactMap { self.terminal(in: $0) }.first
    }

    /// Any change of the settings gets here, also one that has nothing to do with the terminal.
    func testSelectionStaysUnlessTheFontChanges() throws {
        _ = NSApplication.shared
        let panel = ConsolePanelController(context: context(13))
        panel.root.frame = NSRect(x: 0, y: 0, width: 600, height: 200)
        defer { panel.terminateAll() }
        panel.startIfNeeded()
        let view = try XCTUnwrap(terminal(in: panel.root))
        view.feed(text: "some output")
        view.selectAll()
        XCTAssertTrue(view.selectionActive)
        panel.applySettings(context(13))
        XCTAssertTrue(view.selectionActive, "the same settings")
        panel.applySettings(context(13, optionAsMeta: true))
        XCTAssertTrue(view.selectionActive, "another setting")
        XCTAssertTrue(view.optionAsMetaKey)
        panel.applySettings(context(18))
        XCTAssertEqual(view.font.pointSize, 18)
    }
}
