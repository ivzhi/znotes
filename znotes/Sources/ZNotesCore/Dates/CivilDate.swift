/// A day of the proleptic Gregorian calendar, years 1–9999. Plain integer arithmetic: no time of day, time zones or
/// daylight saving, and no switch to the Julian calendar before 1582 (Foundation's calendars have one).
public struct CivilDate: Equatable, Comparable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public static let years = 1...9999

    /// `nil` for a date that does not exist (31 February) or a year outside 1–9999.
    public init?(year: Int, month: Int, day: Int) {
        guard Self.years.contains(year), (1...12).contains(month),
              day >= 1, day <= Self.daysIn(month: month, year: year) else { return nil }
        self.year = year
        self.month = month
        self.day = day
    }

    public static func isLeap(_ year: Int) -> Bool { year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) }

    public static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 4, 6, 9, 11: return 30
        case 2: return isLeap(year) ? 29 : 28
        default: return 31
        }
    }

    public static func < (a: CivilDate, b: CivilDate) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }

    /// Days since 0001-01-01.
    public var dayNumber: Int {
        let y = year - 1
        var n = 365 * y + y / 4 - y / 100 + y / 400
        for m in 1..<month { n += Self.daysIn(month: m, year: year) }
        return n + day - 1
    }

    public init?(dayNumber n: Int) {
        guard n >= 0, n <= Self.lastDayNumber else { return nil }
        // The estimate is never more than one year off.
        var year = n * 400 / 146_097 + 1
        func start(_ year: Int) -> Int { let y = year - 1; return 365 * y + y / 4 - y / 100 + y / 400 }
        while year > 1, start(year) > n { year -= 1 }
        while start(year + 1) <= n { year += 1 }
        var rest = n - start(year)
        var month = 1
        while rest >= Self.daysIn(month: month, year: year) {
            rest -= Self.daysIn(month: month, year: year)
            month += 1
        }
        self.init(year: year, month: month, day: rest + 1)
    }

    private static let lastDayNumber = CivilDate(year: 9999, month: 12, day: 31)!.dayNumber

    /// Larger than any step that can stay inside years 1–9999; keeps the arithmetic far from integer overflow.
    public static let amountLimit = 10_000_000

    /// Years and months first (together), then days. A day the month does not have becomes its last day:
    /// 31 January + 1 month = 28 February. Negative amounts subtract. `nil` when the result leaves years 1–9999.
    public func adding(years: Int, months: Int, days: Int) -> CivilDate? {
        guard [years, months, days].allSatisfy({ abs($0) <= Self.amountLimit }) else { return nil }
        let total = (year - 1) * 12 + (month - 1) + years * 12 + months
        guard total >= 0, total < Self.years.upperBound * 12 else { return nil }
        let y = total / 12 + 1, m = total % 12 + 1
        guard let shifted = CivilDate(year: y, month: m, day: min(day, Self.daysIn(month: m, year: y))) else { return nil }
        return CivilDate(dayNumber: shifted.dayNumber + days)
    }
}

/// The length of a period. The order of the two dates does not matter; `reversed` says the first one is later.
public struct DateDifference: Equatable, Sendable {
    public let days: Int
    public let reversed: Bool
    public var hours: Int { days * 24 }

    /// `inclusive` counts both the first and the last day.
    public init(from: CivilDate, to: CivilDate, inclusive: Bool) {
        days = abs(to.dayNumber - from.dayNumber) + (inclusive ? 1 : 0)
        reversed = from > to
    }
}
