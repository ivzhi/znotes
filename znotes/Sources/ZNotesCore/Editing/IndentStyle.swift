import Foundation

/// How one indent level is written in a tab: a tab character or N spaces. Stored per tab and independent of
/// the display width of a tab character (`AppSettings.tabWidth`).
public enum IndentStyle: Equatable, Sendable, Codable {
    case tabs
    case spaces(Int)

    public static let spaceWidths = [2, 4, 8]

    /// Spaces per level, or nil for tabs.
    public var spaceCount: Int? {
        if case .spaces(let n) = self { return n }
        return nil
    }

    /// Text of one level.
    public var unit: String {
        switch self {
        case .tabs: return "\t"
        case .spaces(let n): return String(repeating: " ", count: max(1, n))
        }
    }

    /// Columns of one level; tabs count as `tabWidth`.
    public func levelWidth(tabWidth: Int) -> Int { spaceCount.map { max(1, $0) } ?? max(1, tabWidth) }

    /// What Tab inserts at visual column `column`: a tab, or spaces up to the next level boundary.
    public func tabInsertion(atColumn column: Int) -> String {
        guard let n = spaceCount.map({ max(1, $0) }) else { return "\t" }
        return String(repeating: " ", count: n - column % n)
    }

    // MARK: Codable ("tab" / "spaces:4"); an unreadable value falls back to 4 spaces instead of failing the session.

    public var token: String {
        switch self {
        case .tabs: return "tab"
        case .spaces(let n): return "spaces:\(n)"
        }
    }

    public init(token: String) {
        if token == "tab" { self = .tabs; return }
        if token.hasPrefix("spaces:"), let n = Int(token.dropFirst(7)), (1...16).contains(n) { self = .spaces(n); return }
        self = .spaces(4)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.init(token: (try? c.decode(String.self)) ?? "")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(token)
    }

    // MARK: Detection (FR-2)

    /// Style used by most indented lines: tabs or spaces, and for spaces the most frequent step (2, 4 or 8) by which
    /// the indent grows. Nil when the text has no indentation or the majority is a tie, so the default applies.
    /// Looks at the first `maxLines` lines and `maxCharacters` characters only, so the cost does not depend on the file size.
    public static func detect(in text: NSString, defaultStyle: IndentStyle, maxLines: Int = 10_000,
                              maxCharacters: Int = 200_000) -> IndentStyle? {
        let n = min(text.length, maxCharacters)
        var tabLines = 0, spaceLines = 0
        var steps = [Int: Int]()
        var previous = 0 // space indent of the previous non-blank line
        var i = 0, lineNo = 0
        while i < n, lineNo < maxLines {
            lineNo += 1
            var j = i
            while j < n, text.character(at: j) == 0x20 || text.character(at: j) == 0x09 { j += 1 }
            let blank = j >= n || text.character(at: j) == 0x0A || text.character(at: j) == 0x0D
            if !blank {
                if j == i {
                    previous = 0
                } else if text.character(at: i) == 0x09 {
                    tabLines += 1
                    previous = 0
                } else {
                    spaceLines += 1
                    let indent = j - i
                    let grow = indent - previous
                    if IndentStyle.spaceWidths.contains(grow) { steps[grow, default: 0] += 1 }
                    previous = indent
                }
            }
            // next line
            var k = j
            while k < n, text.character(at: k) != 0x0A, text.character(at: k) != 0x0D { k += 1 }
            i = k + 1
            if k + 1 < n, text.character(at: k) == 0x0D, text.character(at: k + 1) == 0x0A { i += 1 }
        }
        if tabLines == 0 && spaceLines == 0 { return nil }
        if tabLines == spaceLines { return nil }
        if tabLines > spaceLines { return .tabs }
        guard let top = steps.values.max() else { return defaultStyle.spaceCount == nil ? .spaces(4) : defaultStyle }
        let best = steps.filter { $0.value == top }.map(\.key).sorted()
        if let d = defaultStyle.spaceCount, best.contains(d) { return .spaces(d) }
        return .spaces(best[0])
    }
}
