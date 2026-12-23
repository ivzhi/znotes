import Foundation

public struct SearchOptions: Equatable, Sendable {
    public var caseSensitive = false
    public var wholeWord = false
    public var regex = false

    public init(caseSensitive: Bool = false, wholeWord: Bool = false, regex: Bool = false) {
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.regex = regex
    }
}

public enum SearchError: Error, Equatable {
    case emptyPattern
    case invalidPattern(String)
}

/// Find and replace over an NSString. Plain text, whole word and case options are compiled into one
/// regular expression; in regex mode the replacement may use groups as `$1` or `\1` (`$0` is the whole match).
public struct TextSearch {
    public let options: SearchOptions
    public let regex: NSRegularExpression
    private let template: String

    public init(pattern: String, replacement: String = "", options: SearchOptions) throws {
        guard !pattern.isEmpty else { throw SearchError.emptyPattern }
        self.options = options
        var p = options.regex ? pattern : NSRegularExpression.escapedPattern(for: pattern)
        if options.wholeWord { p = "(?<![\\p{L}\\p{N}_])(?:" + p + ")(?![\\p{L}\\p{N}_])" }
        var o: NSRegularExpression.Options = [.anchorsMatchLines]
        if !options.caseSensitive { o.insert(.caseInsensitive) }
        do {
            regex = try NSRegularExpression(pattern: p, options: o)
        } catch {
            throw SearchError.invalidPattern(pattern)
        }
        template = options.regex ? Self.convertBackreferences(replacement)
                                 : NSRegularExpression.escapedTemplate(for: replacement)
    }

    /// `\1` → `$1`; `\\` stays a literal backslash, `\n` and `\t` become a line break and a tab.
    static func convertBackreferences(_ s: String) -> String {
        var out = ""
        var it = Array(s)
        var i = 0
        while i < it.count {
            let c = it[i]
            if c == "\\", i + 1 < it.count {
                let n = it[i + 1]
                if n.isNumber { out += "$" + String(n) }
                else if n == "n" { out += "\n" }
                else if n == "t" { out += "\t" }
                else { out += "\\" + String(n) }
                i += 2
                continue
            }
            out.append(c)
            i += 1
        }
        it.removeAll()
        return out
    }

    /// Runs the regex over `range`. A partial range is searched in a copy of just its lines, so searching the
    /// visible part of a huge text does not copy the whole text (bridging a mutable NSString to String copies it).
    private func enumerate(_ s: NSString, _ range: NSRange, _ body: (NSTextCheckingResult, Int, String) -> Bool) {
        let (str, offset, local) = Self.slice(s, range)
        regex.enumerateMatches(in: str, options: Self.boundsOptions, range: local) { m, _, stop in
            guard let m, m.range.length > 0 else { return }
            if !body(m, offset, str) { stop.pointee = true }
        }
    }

    /// The search range is a window into the text, not its edges: `^`, `$`, `\b` and lookarounds must see the
    /// characters around it, so a range starting or ending mid-line does not count as a line start or end.
    static let boundsOptions: NSRegularExpression.MatchingOptions = [.withoutAnchoringBounds, .withTransparentBounds]

    static func slice(_ s: NSString, _ range: NSRange) -> (String, Int, NSRange) {
        if range.location == 0 && range.length == s.length { return (s as String, 0, range) }
        let maxScan = 1 << 16
        var a = range.location
        let aLimit = max(0, a - maxScan)
        while a > aLimit, s.character(at: a - 1) != 0x0A { a -= 1 }
        var b = NSMaxRange(range)
        let bLimit = min(s.length, b + maxScan)
        while b < bLimit, s.character(at: b) != 0x0A { b += 1 }
        let str = s.substring(with: NSRange(location: a, length: b - a))
        return (str, a, NSRange(location: range.location - a, length: range.length))
    }

    /// Non-empty matches inside `range`.
    public func matches(in s: NSString, range: NSRange? = nil, limit: Int = .max) -> [NSRange] {
        var out: [NSRange] = []
        enumerate(s, range ?? NSRange(location: 0, length: s.length)) { m, off, _ in
            out.append(NSRange(location: m.range.location + off, length: m.range.length))
            return out.count < limit
        }
        return out
    }

    public func count(in s: NSString, range: NSRange? = nil) -> Int {
        var n = 0
        enumerate(s, range ?? NSRange(location: 0, length: s.length)) { _, _, _ in n += 1; return true }
        return n
    }

    /// First match starting at or after `location`, wrapping around inside `range`.
    public func next(in s: NSString, from location: Int, range: NSRange? = nil, wrap: Bool = true) -> NSRange? {
        let full = range ?? NSRange(location: 0, length: s.length)
        let from = min(max(location, full.location), NSMaxRange(full))
        if let m = first(in: s, NSRange(location: from, length: NSMaxRange(full) - from)) { return m }
        guard wrap else { return nil }
        return first(in: s, NSRange(location: full.location, length: from - full.location))
    }

    /// Last match ending at or before `location`, wrapping around inside `range`.
    public func previous(in s: NSString, before location: Int, range: NSRange? = nil, wrap: Bool = true) -> NSRange? {
        let full = range ?? NSRange(location: 0, length: s.length)
        let to = min(max(location, full.location), NSMaxRange(full))
        if let m = last(in: s, NSRange(location: full.location, length: to - full.location)) { return m }
        guard wrap else { return nil }
        return last(in: s, NSRange(location: to, length: NSMaxRange(full) - to))
    }

    private func first(in s: NSString, _ r: NSRange) -> NSRange? { matches(in: s, range: r, limit: 1).first }

    private func last(in s: NSString, _ r: NSRange) -> NSRange? {
        // Search backwards in growing windows so a match near the end of a huge text is found quickly.
        var window = 4096
        while true {
            let start = max(r.location, NSMaxRange(r) - window)
            let found = matches(in: s, range: NSRange(location: start, length: NSMaxRange(r) - start))
            if let m = found.last { return m }
            if start == r.location { return nil }
            window *= 4
        }
    }

    /// Replacement text for the match at `range` (which must be a match of this search).
    public func replacement(forMatchAt range: NSRange, in s: NSString) -> String? {
        let (str, off, local) = Self.slice(s, range)
        guard let m = regex.firstMatch(in: str, options: Self.boundsOptions.union(.anchored), range: NSRange(location: local.location,
                                                                                    length: (str as NSString).length - local.location)),
              m.range == local else { return nil }
        _ = off
        return regex.replacementString(for: m, in: str, offset: 0, template: template)
    }

    /// Replaces every match in `range` with one edit spanning first to last match (one undo step).
    public func replaceAll(in s: NSString, range: NSRange? = nil) -> (edit: TextEdit?, count: Int) {
        let full = range ?? NSRange(location: 0, length: s.length)
        let out = NSMutableString()
        var pos = -1
        var start = 0
        var count = 0
        enumerate(s, full) { m, off, str in
            let loc = m.range.location + off
            if pos < 0 { pos = loc; start = loc }
            out.append(s.substring(with: NSRange(location: pos, length: loc - pos)))
            out.append(regex.replacementString(for: m, in: str, offset: 0, template: template))
            pos = loc + m.range.length
            count += 1
            return true
        }
        guard count > 0 else { return (nil, 0) }
        return (TextEdit(NSRange(location: start, length: pos - start), out as String), count)
    }
}
