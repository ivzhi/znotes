import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

final class DateCalcWindowTests: XCTestCase {
    private var wc: DateCalcWindowController!
    private var pasteboard: NSPasteboard!
    private let today = CivilDate(year: 2027, month: 1, day: 2)!

    override func setUp() {
        _ = NSApplication.shared
        wc = DateCalcWindowController(style: DateInputStyle(locale: Locale(identifier: "ru_RU")), today: { [today] in today })
        pasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-dates-\(UUID().uuidString)"))
        for row in [wc.daysRow, wc.hoursRow, wc.resultRow] { row.pasteboard = pasteboard }
    }

    override func tearDown() {
        wc.window?.close()
        pasteboard.releaseGlobally()
        super.tearDown()
    }

    /// Typing into a field, as the field editor reports it.
    private func type(_ text: String, into field: NSTextField) {
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    private func leave(_ field: NSTextField) {
        field.delegate?.controlTextDidEndEditing?(Notification(name: NSControl.textDidEndEditingNotification, object: field))
    }

    private var clipboard: String? { pasteboard.string(forType: .string) }

    func testDifferenceAppearsWithBothDatesAndCopiesTheBareNumber() {
        type("01,01,2027", into: wc.fromInput.field)
        XCTAssertNil(wc.daysRow.value)
        XCTAssertFalse(wc.daysRow.copyButton.isEnabled)
        type("020127", into: wc.toInput.field)
        XCTAssertEqual(wc.daysRow.value, "1")
        XCTAssertEqual(wc.hoursRow.value, "24")
        wc.inclusiveBox.performClick(nil)
        XCTAssertEqual(wc.daysRow.value, "2")
        XCTAssertEqual(wc.hoursRow.value, "48")
        wc.daysRow.copyButton.performClick(nil)
        XCTAssertEqual(clipboard, "2")
        wc.hoursRow.copyButton.performClick(nil)
        XCTAssertEqual(clipboard, "48")
        XCTAssertTrue(wc.reversedLabel.isHidden)
        type("03.01.2027", into: wc.fromInput.field)
        XCTAssertFalse(wc.reversedLabel.isHidden)
    }

    func testWrongDateShowsAnErrorAndNoResult() {
        type("01.01.2027", into: wc.toInput.field)
        type("31.02.2027", into: wc.fromInput.field)
        XCTAssertNil(wc.daysRow.value)
        XCTAssertTrue(wc.fromInput.noteLabel.stringValue.hasPrefix("⚠︎"))
        leave(wc.fromInput.field)
        XCTAssertEqual(wc.fromInput.field.stringValue, "31.02.2027", "the input is left as typed")
    }

    func testTypingShowsNoEarlyErrorAndKeepsTheColumnWidth() {
        func width() -> CGFloat {
            wc.window!.contentView!.layoutSubtreeIfNeeded()
            return wc.fromInput.frame.width
        }
        let before = width()
        for typed in ["21.12.", "21.12.1", "21.12.199"] {
            type(typed, into: wc.fromInput.field)
            XCTAssertFalse(wc.fromInput.noteLabel.stringValue.hasPrefix("⚠︎"), typed)
        }
        leave(wc.fromInput.field)
        type("31.02.2027", into: wc.fromInput.field)
        XCTAssertTrue(wc.fromInput.noteLabel.stringValue.hasPrefix("⚠︎"))
        XCTAssertEqual(width(), before)
    }

    func testLeavingTheFieldRewritesTheDate() {
        type("211290", into: wc.fromInput.field)
        XCTAssertTrue(wc.fromInput.noteLabel.stringValue.contains("1990"))
        leave(wc.fromInput.field)
        XCTAssertEqual(wc.fromInput.field.stringValue, "21.12.1990")
        XCTAssertEqual(wc.fromInput.field.placeholderString, DateText.placeholder(wc.style))
    }

    func testTodayAndCalendarFillTheirOwnField() {
        wc.toInput.todayButton.performClick(nil)
        XCTAssertEqual(wc.toInput.field.stringValue, "02.01.2027")
        XCTAssertEqual(wc.fromInput.field.stringValue, "")
        XCTAssertEqual(wc.startInput.field.stringValue, "")

        type("21.12.1990", into: wc.fromInput.field)
        let picker = wc.fromInput.makePicker()
        picker.dateValue = picker.dateValue.addingTimeInterval(86_400)
        picker.sendAction(picker.action, to: picker.target)
        XCTAssertEqual(wc.fromInput.field.stringValue, "22.12.1990")
        XCTAssertEqual(wc.toInput.field.stringValue, "02.01.2027")
    }

    func testAddSubtractAndCopyTheDate() {
        wc.modeControl.selectedSegment = 1
        wc.recalculate()
        type("31.01.2027", into: wc.startInput.field)
        XCTAssertEqual(wc.resultRow.value, "31.01.2027", "empty amounts are zero")
        type("1", into: wc.monthsField)
        type("1", into: wc.daysField)
        XCTAssertEqual(wc.resultRow.value, "01.03.2027")
        wc.resultRow.copyButton.performClick(nil)
        XCTAssertEqual(clipboard, "01.03.2027")

        type("29.02.2028", into: wc.startInput.field)
        type("", into: wc.monthsField)
        type("", into: wc.daysField)
        type("1", into: wc.yearsField)
        wc.operationControl.selectedSegment = 1
        wc.recalculate()
        XCTAssertEqual(wc.resultRow.value, "28.02.2027")

        for wrong in ["-1", "1.5", "x"] {
            type(wrong, into: wc.yearsField)
            XCTAssertNil(wc.resultRow.value, wrong)
            XCTAssertTrue(wc.resultNote.stringValue.hasPrefix("⚠︎"), wrong)
        }
        for huge in ["3000", "99999999999999999999"] {
            type(huge, into: wc.yearsField)
            XCTAssertNil(wc.resultRow.value, huge)
            XCTAssertTrue(wc.resultNote.stringValue.contains("9999"), huge)
        }
    }

    func testEscapeInAFieldClosesTheWindow() {
        for field in [wc.fromInput.field, wc.yearsField] {
            wc.showWindow(nil)
            XCTAssertEqual(field.delegate?.control?(field, textView: NSTextView(),
                                                    doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
            XCTAssertFalse(wc.window!.isVisible)
        }
    }

    func testControlsHaveLabels() {
        for input in [wc.fromInput, wc.toInput, wc.startInput] {
            XCTAssertFalse(input.field.accessibilityLabel()?.isEmpty ?? true)
            XCTAssertFalse(input.calendarButton.accessibilityLabel()?.isEmpty ?? true)
            XCTAssertFalse(input.todayButton.accessibilityLabel()?.isEmpty ?? true)
        }
        for control in [wc.yearsField, wc.monthsField, wc.daysField, wc.modeControl, wc.operationControl,
                        wc.daysRow.copyButton, wc.hoursRow.copyButton, wc.resultRow.copyButton] as [NSControl] {
            XCTAssertFalse(control.accessibilityLabel()?.isEmpty ?? true)
        }
    }

    func testMenuCommandOpensOneWindow() throws {
        let item = try XCTUnwrap(MenuBuilder.searchMenu().items.first {
            $0.action == #selector(MainWindowController.showDateCalculator(_:))
        })
        XCTAssertFalse(item.title.isEmpty)
        let first = DateCalcWindowController.show()
        defer { first.window?.close() }
        XCTAssertTrue(DateCalcWindowController.show() === first)
        XCTAssertFalse(first.window!.isModalPanel)
        first.window?.close()
        XCTAssertTrue(DateCalcWindowController.show() === first, "the fields survive closing")
    }
}
