import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The build time in the "About" panel.
final class AboutPanelTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_798_364_519) // 2026-12-27 09:41:59 UTC
    private let savedLanguage = L10n.language
    private let savedInfo = AboutPanel.info
    private let savedZone = NSTimeZone.default

    override func setUp() {
        _ = NSApplication.shared
        L10n.language = .english
    }

    override func tearDown() {
        L10n.language = savedLanguage
        AboutPanel.info = savedInfo
        NSTimeZone.default = savedZone
    }

    private func line(_ info: [String: Any]) -> String? {
        (AboutPanel.options(info: info)[.credits] as? NSAttributedString)?.string
    }

    func testBuildTime() {
        XCTAssertEqual(line([AboutPanel.buildDateKey: date]), "Built: 2026-12-27 09:41 UTC")
        L10n.language = .russian
        XCTAssertEqual(line([AboutPanel.buildDateKey: date]), "Сборка: 2026-12-27 09:41 UTC")
    }

    func testAlwaysUTC() {
        for zone in ["Asia/Tokyo", "America/Los_Angeles"] { // there it is another hour, in Los Angeles also another half of the day
            NSTimeZone.default = TimeZone(identifier: zone)!
            XCTAssertEqual(line([AboutPanel.buildDateKey: date]), "Built: 2026-12-27 09:41 UTC", zone)
        }
    }

    func testNoLineWithoutBuildTime() {
        XCTAssertTrue(AboutPanel.options(info: [:]).isEmpty)
        XCTAssertTrue(AboutPanel.options(info: [AboutPanel.buildDateKey: ""]).isEmpty)
    }

    /// Both items, in the Help menu and in the system menu, open the panel with the line.
    func testBothMenuItemsShowIt() throws {
        AboutPanel.info = [AboutPanel.buildDateKey: date]
        let app = AppController()
        EditorToolbarTests.keepAlive.append(app)
        for menu in [MenuBuilder.helpMenu(), try XCTUnwrap(MenuBuilder.systemMainMenu().items[0].submenu)] {
            // Like an event of a running app: AppKit crashes when the panel is closed and opened again in the same pool.
            try autoreleasepool {
                let item = try XCTUnwrap(menu.items.first { $0.title == "About znotes" })
                let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: app, from: item))
                let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) })
                XCTAssertTrue(texts(try XCTUnwrap(panel.contentView)).contains("Built: 2026-12-27 09:41 UTC"))
                panel.performClose(nil)
            }
        }
    }

    private func texts(_ view: NSView) -> [String] {
        [(view as? NSTextView)?.string ?? (view as? NSTextField)?.stringValue].compactMap { $0 } + view.subviews.flatMap(texts)
    }
}
