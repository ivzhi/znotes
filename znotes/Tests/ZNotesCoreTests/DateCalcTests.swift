import Foundation
import XCTest
@testable import ZNotesCore

final class DateCalcTests: XCTestCase {
    private func date(_ y: Int, _ m: Int, _ d: Int) -> CivilDate { CivilDate(year: y, month: m, day: d)! }
    private let dmy = DateInputStyle(locale: Locale(identifier: "ru_RU"))
    private let mdy = DateInputStyle(locale: Locale(identifier: "en_US"))
    private let ymd = DateInputStyle(locale: Locale(identifier: "ja_JP"))

    func testOrderComesFromTheRegion() {
        XCTAssertEqual(dmy, DateInputStyle(order: .dayMonthYear, separator: "."))
        XCTAssertEqual(mdy, DateInputStyle(order: .monthDayYear, separator: "/"))
        XCTAssertEqual(ymd, DateInputStyle(order: .yearMonthDay, separator: "/"))
        // The same language, another region; another language, the same region.
        XCTAssertEqual(DateInputStyle(locale: Locale(identifier: "ru_US")).order, .monthDayYear)
        XCTAssertEqual(DateInputStyle(locale: Locale(identifier: "en_RU")).order, .dayMonthYear)
    }

    func testEveryInputForm() {
        let expected = date(1990, 12, 21)
        let inputs: [(DateInputStyle, [String])] = [
            (dmy, ["211290", "21121990", "21,12,1990", "21.12.1990", "21/12/1990", "21-12-1990", "21 12 1990", " 21.12.90 "]),
            (mdy, ["122190", "12211990", "12,21,1990", "12.21.1990", "12/21/1990", "12-21-1990", "12 21 1990"]),
            (ymd, ["901221", "19901221", "1990/12/21", "1990.12.21", "1990 12 21", "90/12/21", "1990. 12. 21."]),
        ]
        for (style, texts) in inputs {
            for text in texts { XCTAssertEqual(style.parse(text), expected, "\(style.order): \(text)") }
            XCTAssertEqual(style.parse("1990-12-21"), expected, "ISO in \(style.order)")
        }
        XCTAssertEqual(dmy.parse("1.2.2027"), date(2027, 2, 1))
        XCTAssertEqual(mdy.parse("1/2/2027"), date(2027, 1, 2))
        XCTAssertEqual(dmy.parse("01,01,27"), date(2027, 1, 1))
    }

    func testNoErrorIsDueWhileADateIsBeingTyped() {
        for (style, text) in [(dmy, "21.12.1990"), (dmy, "21121990"), (mdy, "12/21/1990"), (ymd, "1990/12/21"),
                              (ymd, "19901221"), (dmy, "1990-12-21")] {
            for length in 1..<text.count {
                let typed = String(text.prefix(length))
                XCTAssertTrue(style.parse(typed) != nil || !style.isComplete(typed), typed)
            }
            XCTAssertTrue(style.isComplete(text), text)
        }
        XCTAssertTrue(dmy.isComplete("31.02.2027"))
    }

    func testTwoDigitYears() {
        XCTAssertEqual(dmy.parse("010100")?.year, 2000)
        XCTAssertEqual(dmy.parse("010149")?.year, 2049)
        XCTAssertEqual(dmy.parse("010150")?.year, 1950)
        XCTAssertEqual(dmy.parse("010199")?.year, 1999)
    }

    func testRejectedInput() {
        for text in ["", "31.02.2027", "29.02.2027", "12/21/1990", "0.1.2027", "1.13.2027", "1.1.0000", "1.1.202", "1.1.7",
                     "2112", "2112199", "211290a", "21.12", "21.12.1990.1", "-211290", "١.١.٢٠٢٧"] {
            XCTAssertNil(dmy.parse(text), text)
        }
        XCTAssertNil(mdy.parse("21/12/1990"), "day and month are not swapped")
    }

    func testFormatAndRoundTrip() {
        let d = date(5, 3, 7)
        XCTAssertEqual(dmy.format(d), "07.03.0005")
        XCTAssertEqual(mdy.format(d), "03/07/0005")
        XCTAssertEqual(ymd.format(d), "0005/03/07")
        for style in [dmy, mdy, ymd] { XCTAssertEqual(style.parse(style.format(d)), d) }
    }

    func testDifference() {
        func diff(_ a: CivilDate, _ b: CivilDate, _ inclusive: Bool = false) -> DateDifference {
            DateDifference(from: a, to: b, inclusive: inclusive)
        }
        XCTAssertEqual(diff(date(2027, 1, 1), date(2027, 1, 2)).days, 1)
        XCTAssertEqual(diff(date(2027, 1, 1), date(2027, 1, 2)).hours, 24)
        XCTAssertEqual(diff(date(2027, 1, 1), date(2027, 1, 2), true).days, 2)
        XCTAssertEqual(diff(date(2027, 1, 1), date(2027, 1, 2), true).hours, 48)
        XCTAssertEqual(diff(date(2027, 1, 1), date(2027, 1, 1)).days, 0)
        XCTAssertEqual(diff(date(2027, 1, 1), date(2027, 1, 1), true).days, 1)
        XCTAssertEqual(diff(date(2028, 2, 28), date(2028, 3, 1)).days, 2)
        // Across the spring clock change of European and American time zones.
        XCTAssertEqual(diff(date(2027, 3, 1), date(2027, 4, 1)).hours, 31 * 24)
        let back = diff(date(2027, 1, 2), date(2027, 1, 1))
        XCTAssertEqual(back.days, 1)
        XCTAssertTrue(back.reversed)
        // No days are missing in October 1582.
        XCTAssertEqual(diff(date(1582, 10, 1), date(1582, 10, 31)).days, 30)
        XCTAssertEqual(diff(date(1, 1, 1), date(9999, 12, 31)).days, 3_652_058)
    }

    func testDayNumberRoundTripsOverTheWholeRange() {
        var previous = -1
        for year in 1...9999 {
            for (month, day) in [(1, 1), (2, CivilDate.daysIn(month: 2, year: year)), (3, 1), (12, 31)] {
                let d = date(year, month, day)
                XCTAssertGreaterThan(d.dayNumber, previous)
                previous = d.dayNumber
                XCTAssertEqual(CivilDate(dayNumber: d.dayNumber), d)
            }
        }
    }

    func testAddAndSubtract() {
        XCTAssertEqual(date(2028, 2, 29).adding(years: -1, months: 0, days: 0), date(2027, 2, 28))
        XCTAssertEqual(date(2027, 1, 31).adding(years: 0, months: 1, days: 1), date(2027, 3, 1))
        XCTAssertEqual(date(2027, 1, 31).adding(years: 0, months: 1, days: 0), date(2027, 2, 28))
        XCTAssertEqual(date(2027, 1, 31).adding(years: 1, months: 1, days: 0), date(2028, 2, 29))
        XCTAssertEqual(date(2027, 1, 1).adding(years: 0, months: 0, days: -1), date(2026, 12, 31))
        XCTAssertEqual(date(2027, 3, 31).adding(years: 0, months: -13, days: 0), date(2026, 2, 28))
    }

    func testResultOutsideTheRange() {
        XCTAssertNil(date(9999, 12, 31).adding(years: 0, months: 0, days: 1))
        XCTAssertNil(date(1, 1, 1).adding(years: 0, months: 0, days: -1))
        XCTAssertNil(date(1, 1, 1).adding(years: 0, months: -1, days: 0))
        XCTAssertNil(date(2027, 1, 1).adding(years: 8000, months: 0, days: 0))
        XCTAssertNil(date(2027, 1, 1).adding(years: .max, months: .max, days: .max))
        XCTAssertNil(date(2027, 1, 1).adding(years: 0, months: 0, days: CivilDate.amountLimit))
    }
}
