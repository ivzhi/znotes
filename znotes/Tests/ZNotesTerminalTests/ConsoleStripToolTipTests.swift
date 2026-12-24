import AppKit
import XCTest
@testable import ZNotesCore
@testable import ZNotesTerminal

/// The strip draws ×, + and ▾ itself: each must have a tooltip, and the one of the button that a click there presses.
final class ConsoleStripToolTipTests: XCTestCase {
    func testEveryDrawnButtonHasItsToolTip() throws {
        let strip = ConsoleStrip(frame: NSRect(x: 0, y: 0, width: 600, height: ConsoleStrip.height))
        strip.titles = ["zsh", "a long title of a running program"]
        strip.selected = 1
        strip.layoutSubtreeIfNeeded()
        func tip(_ x: CGFloat) throws -> String { try XCTUnwrap(strip.toolTip(at: NSPoint(x: x, y: 12)), "x \(x)") }
        XCTAssertEqual(try tip(40), "zsh")
        XCTAssertEqual(try tip(200), "a long title of a running program", "a title that does not fit is shown in full")
        XCTAssertEqual(try tip(125), L("Закрыть вкладку терминала", "Close terminal tab"))
        XCTAssertEqual(try tip(255), L("Закрыть вкладку терминала (⌘W)", "Close terminal tab (⌘W)"))
        XCTAssertEqual(try tip(278), L("Новая вкладка терминала (⌃⇧`)", "New terminal tab (⌃⇧`)"))
        XCTAssertEqual(try tip(584), L("Скрыть терминал (⌃`)", "Hide the terminal (⌃`)"))
        XCTAssertNil(strip.toolTip(at: NSPoint(x: 400, y: 12)), "empty space")

        // Closing a tab moves the buttons, a wider window the last one.
        strip.titles = ["zsh"]
        strip.selected = 0
        strip.setFrameSize(NSSize(width: 800, height: ConsoleStrip.height))
        strip.needsLayout = true
        strip.layoutSubtreeIfNeeded()
        XCTAssertEqual(try tip(148), L("Новая вкладка терминала (⌃⇧`)", "New terminal tab (⌃⇧`)"))
        XCTAssertEqual(try tip(784), L("Скрыть терминал (⌃`)", "Hide the terminal (⌃`)"))
        XCTAssertNil(strip.toolTip(at: NSPoint(x: 278, y: 12)))
    }
}
