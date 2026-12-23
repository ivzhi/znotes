import XCTest
@testable import ZNotesApp

final class MenuHoverTests: XCTestCase {
    func testDwellAndSwitch() {
        var hover = MenuHover()
        XCTAssertNil(hover.move(to: 0, at: 0))
        XCTAssertNil(hover.move(to: 0, at: 0.249))
        XCTAssertEqual(hover.move(to: 0, at: 0.25), 0)
        XCTAssertNil(hover.move(to: nil, at: 1))
        XCTAssertEqual(hover.move(to: 1, at: 1), 1)
    }

    func testLeaveAndRestart() {
        var hover = MenuHover()
        XCTAssertNil(hover.move(to: 0, at: 0))
        XCTAssertNil(hover.move(to: nil, at: 0.2))
        XCTAssertNil(hover.move(to: nil, at: 1))
        XCTAssertNil(hover.move(to: 0, at: 2))
        XCTAssertNil(hover.move(to: 1, at: 2.2))
        XCTAssertNil(hover.move(to: 1, at: 2.449))
        XCTAssertEqual(hover.move(to: 1, at: 2.45), 1)
    }

    func testKeyboardOpenWithStationaryPointer() {
        var hover = MenuHover()
        hover.open(at: 2)
        XCTAssertNil(hover.move(to: 2, at: 1))
        XCTAssertEqual(hover.move(to: 3, at: 1), 3)
    }

    func testClickCloseAndReentry() {
        var hover = MenuHover()
        XCTAssertNil(hover.move(to: 0, at: 0))
        hover.open(at: 0)
        XCTAssertNil(hover.deadline)
        XCTAssertNil(hover.move(to: 0, at: 1))
        XCTAssertEqual(hover.move(to: 1, at: 1), 1)
        hover.close(at: 1)
        XCTAssertNil(hover.move(to: 1, at: 2))
        XCTAssertNil(hover.move(to: 1, at: 3))
        XCTAssertNil(hover.move(to: nil, at: 4))
        XCTAssertNil(hover.move(to: 1, at: 5))
        XCTAssertEqual(hover.move(to: 1, at: 6), 1)
    }

    func testOnlyFirstImmediateTitleClickReopens() {
        var hover = MenuHover()
        hover.beginPopup(fromHover: true, at: 1, interval: 0.5)
        XCTAssertTrue(hover.shouldReopen(clickAt: 1.1, onTitle: true, selected: false, switching: false))
        XCTAssertFalse(hover.shouldReopen(clickAt: 1.2, onTitle: true, selected: false, switching: false))
    }

    func testClickOrKeyboardOpeningDoesNotProtectTitle() {
        var hover = MenuHover()
        hover.beginPopup(fromHover: false, at: 1, interval: 0.5)
        XCTAssertFalse(hover.shouldReopen(clickAt: 1.1, onTitle: true, selected: false, switching: false))
    }

    func testDismissalsAndSwitchDoNotReopen() {
        var hover = MenuHover()
        for (time, title, selected, switching) in [
            (nil as Double?, true, false, false),  // Escape
            (1.1, false, false, false),  // outside
            (1.1, true, true, false),  // command
            (1.1, true, false, true),  // moving to another title
            (0.9, true, false, false),  // replay from an earlier popup
            (1.6, true, false, false),  // late click
        ] {
            hover.beginPopup(fromHover: true, at: 1, interval: 0.5)
            XCTAssertFalse(hover.shouldReopen(clickAt: time, onTitle: title, selected: selected, switching: switching))
        }
    }
}
