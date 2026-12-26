import Foundation

/// How the user's region writes a date in digits: the order of day, month and year, and the separator.
public struct DateInputStyle: Equatable, Sendable {
    public enum Order: String, Sendable, CaseIterable { case dayMonthYear, monthDayYear, yearMonthDay }

    public var order: Order
    public var separator: String

    public init(order: Order, separator: String) {
        self.order = order
        self.separator = separator
    }

    /// From the region's short date format. `Locale.current` also carries the format chosen in macOS settings.
    public init(locale: Locale) {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateStyle = .short
        self.init(pattern: formatter.dateFormat ?? "")
    }

    /// From a date format pattern such as `dd.MM.y`.
    public init(pattern: String) {
        let d = pattern.firstIndex(of: "d")
        let m = pattern.firstIndex { $0 == "M" || $0 == "L" }
        let y = pattern.firstIndex { $0 == "y" || $0 == "u" }
        if let y, let m, y < m {
            order = .yearMonthDay
        } else if let m, let d, m < d {
            order = .monthDayYear
        } else {
            order = .dayMonthYear
        }
        separator = pattern.first { "./-".contains($0) }.map(String.init) ?? "/"
    }

    /// The pattern of a date with two digits for each part: `dd.MM.yy`.
    public var shortPattern: String {
        let parts = switch order {
        case .dayMonthYear: ["dd", "MM", "yy"]
        case .monthDayYear: ["MM", "dd", "yy"]
        case .yearMonthDay: ["yy", "MM", "dd"]
        }
        return parts.joined(separator: separator)
    }

    private static let separators: Set<Character> = [",", ".", "/", "-", " ", "\u{a0}"]

    /// `211290`, `21121990`, `21.12.1990`, … in the region's order; `1990-12-21` (year of four digits first) in any.
    /// `nil` when the text is not a date or the date does not exist: day and month are never swapped silently.
    public func parse(_ text: String) -> CivilDate? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = trimmed.split { Self.separators.contains($0) }.map(String.init)
        guard parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        var order = self.order
        if parts.count == 1 {
            // No separators: two digits for day and month, two or four for the year.
            let digits = parts[0]
            guard digits.count == 6 || digits.count == 8, trimmed == digits else { return nil }
            let yearLength = digits.count - 4
            let lengths = order == .yearMonthDay ? [yearLength, 2, 2] : [2, 2, yearLength]
            var start = digits.startIndex
            parts = lengths.map { length in
                let end = digits.index(start, offsetBy: length)
                defer { start = end }
                return String(digits[start..<end])
            }
        } else if parts.count == 3, parts[0].count == 4 {
            order = .yearMonthDay
        }
        guard parts.count == 3 else { return nil }
        let (y, m, d): (String, String, String)
        switch order {
        case .dayMonthYear: (d, m, y) = (parts[0], parts[1], parts[2])
        case .monthDayYear: (m, d, y) = (parts[0], parts[1], parts[2])
        case .yearMonthDay: (y, m, d) = (parts[0], parts[1], parts[2])
        }
        guard (1...2).contains(d.count), (1...2).contains(m.count), y.count == 2 || y.count == 4,
              let day = Int(d), let month = Int(m), var year = Int(y) else { return nil }
        // Two digits: 00–49 is 2000–2049, 50–99 is 1950–1999.
        if y.count == 2 { year += year < 50 ? 2000 : 1900 }
        return CivilDate(year: year, month: month, day: day)
    }

    /// Whether nothing more is expected to be typed: eight digits, or three parts with a four-digit year last, or with it
    /// first and two digits of the day. Until then an error would only flash on the way to a correct date.
    public func isComplete(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split { Self.separators.contains($0) }
        if parts.count == 1 { return trimmed == String(parts[0]) && trimmed.count >= 8 }
        guard parts.count == 3 else { return parts.count > 3 }
        return parts[2].count >= 4 || (parts[0].count == 4 || order == .yearMonthDay) && parts[2].count >= 2
    }

    /// The date in the region's order with a four-digit year.
    public func format(_ date: CivilDate) -> String {
        func pad(_ n: Int, _ width: Int) -> String {
            let s = String(n)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        return arrange(day: pad(date.day, 2), month: pad(date.month, 2), year: pad(date.year, 4))
    }

    /// Day, month and year names put in the region's order (for the input hint).
    public func arrange(day: String, month: String, year: String) -> String {
        let parts: [String]
        switch order {
        case .dayMonthYear: parts = [day, month, year]
        case .monthDayYear: parts = [month, day, year]
        case .yearMonthDay: parts = [year, month, day]
        }
        return parts.joined(separator: separator)
    }
}
