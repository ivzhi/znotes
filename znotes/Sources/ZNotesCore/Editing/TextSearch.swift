import Foundation

public struct SearchOptions: Equatable, Sendable {
    public var caseSensitive = false
    public var wholeWord = false
    public var regex = false
    /// Without `regex`: `\n`, `\r`, `\t` and `\\` in the pattern and the replacement mean LF, CR, a tab and a backslash.
    /// A regular expression reads them so anyway.
    public var specialCharacters = false

    public init(caseSensitive: Bool = false, wholeWord: Bool = false, regex: Bool = false, specialCharacters: Bool = false) {
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.regex = regex
        self.specialCharacters = specialCharacters
    }
}

public enum SearchError: Error, Equatable {
    case emptyPattern
    case invalidPattern(String)
}

/// Time limit and cancellation for searches that may run long (a regex like `(a+)+$` backtracks exponentially).
/// Once stopped, further scans with the same budget find nothing; `stopReason` tells why.
public final class SearchBudget: @unchecked Sendable {
    public enum Clock: Sendable {
        /// One limit for every scan together, from the start of the first one.
        case total
        /// The limit applies to each scan (highlighting the visible text).
        case perScan
        /// The limit is the longest time without a new match: a long search that keeps finding is not stopped.
        case sinceMatch
    }

    public enum StopReason: Equatable, Sendable {
        case timeLimit
        case cancelled
        /// The engine gave up (ICU ran out of backtracking stack): the matches found so far are not all of them.
        case tooComplex
    }

    private let nanos: UInt64?
    private let clock: Clock
    private let onStop: (@Sendable (StopReason) -> Void)?
    private let lock = NSLock()
    private var started: UInt64?
    private var reason: StopReason?

    /// `seconds` nil: no time limit, only cancellation. `onStop` is called once, but not for `cancel()`.
    public init(seconds: TimeInterval?, clock: Clock = .total, onStop: (@Sendable (StopReason) -> Void)? = nil) {
        nanos = seconds.map { UInt64(max(0, $0) * 1_000_000_000) }
        self.clock = clock
        self.onStop = onStop
    }

    public var stopReason: StopReason? { lock.withLock { reason } }
    public var isExhausted: Bool { stopReason != nil }

    public func cancel() { lock.withLock { if reason == nil { reason = .cancelled } } }

    /// Starts a scan; false if the budget is already exhausted.
    func begin() -> Bool {
        lock.withLock {
            if started == nil || clock == .perScan { started = DispatchTime.now().uptimeNanoseconds }
            return reason == nil
        }
    }

    /// Called for every match and progress report; false once the scan must stop.
    func allows(foundMatch: Bool) -> Bool {
        let tripped: Bool? = lock.withLock {
            guard reason == nil else { return nil }
            guard let nanos, let started else { return false }
            let now = DispatchTime.now().uptimeNanoseconds
            if clock == .sinceMatch, foundMatch { self.started = now; return false }
            guard now > started + nanos else { return false }
            reason = .timeLimit
            return true
        }
        if tripped == true { onStop?(.timeLimit) }
        return tripped == false
    }

    func engineGaveUp() {
        let first = lock.withLock { () -> Bool in
            guard reason == nil else { return false }
            reason = .tooComplex
            return true
        }
        if first { onStop?(.tooComplex) }
    }
}

/// Where the places of a text are after "Replace All". Its edit is one from the first match to the last and does not tell
/// how far the text between the matches moved.
public struct ReplacedPlaces: Sendable {
    /// From the first match to the last: its start and end in the old text and its end in the new one.
    private var matches: [(start: Int, end: Int, newEnd: Int)] = []

    mutating func add(_ match: NSRange, newEnd: Int) { matches.append((match.location, NSMaxRange(match), newEnd)) }

    /// The offset in the new text of what is at `offset` in the old one. Inside a match it stays as far from the start of
    /// the match as it was, but not past the end of the replacement.
    public func moved(_ offset: Int) -> Int {
        var low = 0, high = matches.count // the matches before `low` start before `offset`
        while low < high {
            let middle = (low + high) / 2
            if matches[middle].start < offset { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return offset }
        let match = matches[low - 1]
        if offset >= match.end { return offset + match.newEnd - match.end }
        let shift = low > 1 ? matches[low - 2].newEnd - matches[low - 2].end : 0
        return min(offset + shift, match.newEnd)
    }
}

/// Find and replace over an NSString. Plain text, whole word and case options are compiled into one
/// regular expression; in regex mode the replacement may use groups as `$1` or `\1` (`$0` is the whole match).
public struct TextSearch {
    public let options: SearchOptions
    public let regex: NSRegularExpression
    private let template: String
    /// Limits every scan of this search; check `budget.stopReason` afterwards (a stopped scan returns what it found).
    public var budget: SearchBudget?

    public init(pattern: String, replacement: String = "", options: SearchOptions) throws {
        guard !pattern.isEmpty else { throw SearchError.emptyPattern }
        self.options = options
        let decodes = options.specialCharacters && !options.regex
        let searched = decodes ? Self.decodeSpecialCharacters(pattern) : pattern
        var p = options.regex ? pattern : NSRegularExpression.escapedPattern(for: searched)
        // A line break is no part of a word: "whole word" would only hide the breaks between words.
        if options.wholeWord, !Self.isOnlyLineBreaks(searched, regex: options.regex) { p = "(?<![\\p{L}\\p{N}_])(?:" + p + ")(?![\\p{L}\\p{N}_])" }
        var o: NSRegularExpression.Options = [.anchorsMatchLines]
        if !options.caseSensitive { o.insert(.caseInsensitive) }
        do {
            regex = try NSRegularExpression(pattern: p, options: o)
        } catch {
            throw SearchError.invalidPattern(pattern)
        }
        template = options.regex ? Self.convertBackreferences(replacement)
                                 : NSRegularExpression.escapedTemplate(for: decodes ? Self.decodeSpecialCharacters(replacement) : replacement)
    }

    /// `\n`, `\r`, `\t`, `\\` → LF, CR, a tab, a backslash; any other text, a lone backslash too, stays as it is.
    static func decodeSpecialCharacters(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var escaped = false
        for c in s.unicodeScalars {
            if escaped {
                escaped = false
                switch c {
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "\\": out.append("\\")
                default:
                    out.append("\\")
                    out.append(c)
                }
            } else if c == "\\" {
                escaped = true
            } else {
                out.append(c)
            }
        }
        if escaped { out.append("\\") }
        return String(out)
    }

    /// Whether the pattern can find nothing but line breaks: real ones, and in a regular expression also `\n`, `\r`,
    /// `\x{0A}`, `\x{0D}` and a CRLF in a group, each with `?`, `*` or `+`.
    private static func isOnlyLineBreaks(_ pattern: String, regex: Bool) -> Bool {
        guard regex else { return pattern.utf16.allSatisfy { $0 == 0x0A || $0 == 0x0D } }
        return (pattern as NSString).range(of: #"^(?:(?:\\[nr]|\\x\{0[AD]\}|\(\?:(?:\r\n|\\x\{0D\}\\x\{0A\})\)|[\n\r])[?*+]?)+$"#, options: .regularExpression).location != NSNotFound
    }

    /// `\1` → `$1`; `\\` stays a literal backslash, `\n`, `\r` and `\t` become LF, CR and a tab.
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
                else if n == "r" { out += "\r" }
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
    /// Returns false if the engine gave up before the end (see `SearchBudget.StopReason.tooComplex`).
    @discardableResult
    private func enumerate(_ s: NSString, _ range: NSRange, _ body: (NSTextCheckingResult, Int, String) -> Bool) -> Bool {
        let (str, offset, local) = Self.slice(s, range)
        return scan(str, Self.boundsOptions, local) { m in
            guard m.range.length > 0 else { return true }
            return body(m, offset, str)
        }
    }

    /// `enumerateMatches` under the budget: with `.reportProgress` the block also runs while a single match
    /// attempt backtracks, so the limit holds even when no match is ever found. With `.reportCompletion` it learns
    /// that the engine gave up; without it the scan would just end early, looking complete.
    @discardableResult
    private func scan(_ str: String, _ options: NSRegularExpression.MatchingOptions, _ range: NSRange,
                      _ body: (NSTextCheckingResult) -> Bool) -> Bool {
        if let budget, !budget.begin() { return true }
        var options = options.union(.reportCompletion)
        if budget != nil { options.insert(.reportProgress) }
        var stopped = false
        var gaveUp = false
        regex.enumerateMatches(in: str, options: options, range: range) { m, flags, stop in
            if stopped { return }
            if flags.contains(.internalError) {
                gaveUp = true
            } else if flags.contains(.completed) {
                return // the whole range was searched: too late to stop
            } else if let budget, !budget.allows(foundMatch: m != nil) {
                stopped = true
            } else if let m, !body(m) {
                stopped = true
            }
            if stopped { stop.pointee = true }
        }
        if gaveUp { budget?.engineGaveUp() }
        return !gaveUp
    }

    /// The search range is a window into the text, not its edges: `^`, `$`, `\b` and lookarounds must see the
    /// characters around it, so a range starting or ending mid-line does not count as a line start or end.
    static let boundsOptions: NSRegularExpression.MatchingOptions = [.withoutAnchoringBounds, .withTransparentBounds]

    static func slice(_ s: NSString, _ range: NSRange) -> (String, Int, NSRange) {
        if range.location == 0 && range.length == s.length { return (s as String, 0, range) }
        let maxScan = 1 << 16
        var a = range.location
        let aLimit = max(0, a - maxScan)
        func isBreak(_ c: unichar) -> Bool { c <= 0x0D && (c == 0x0A || c == 0x0D) }
        func insideCRLF(_ i: Int) -> Bool {
            i > 0 && i < s.length && s.character(at: i) == 0x0A && s.character(at: i - 1) == 0x0D
        }
        while a > aLimit, !isBreak(s.character(at: a - 1)) || insideCRLF(a) { a -= 1 }
        if insideCRLF(a) { a -= 1 }
        var b = NSMaxRange(range)
        let bLimit = min(s.length, b + maxScan)
        while b < bLimit, !isBreak(s.character(at: b)) { b += 1 }
        if insideCRLF(b) { b += 1 }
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

    /// Number of matches and, if the selection is exactly one of them, its 1-based index — in one pass.
    public func tally(in s: NSString, range: NSRange? = nil, selection: NSRange) -> (count: Int, current: Int?) {
        var n = 0
        var current: Int?
        enumerate(s, range ?? NSRange(location: 0, length: s.length)) { m, off, _ in
            n += 1
            if current == nil, m.range.location + off == selection.location, m.range.length == selection.length { current = n }
            return true
        }
        return (n, current)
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
        let (str, _, local) = Self.slice(s, range)
        var found: NSTextCheckingResult?
        scan(str, Self.boundsOptions.union(.anchored),
             NSRange(location: local.location, length: (str as NSString).length - local.location)) { m in
            found = m
            return false
        }
        guard let m = found, m.range == local else { return nil }
        return regex.replacementString(for: m, in: str, offset: 0, template: template)
    }

    /// Replaces every match in `range` with one edit spanning first to last match (one undo step).
    /// All or nothing: a scan stopped by the budget or given up by the engine gives no edit.
    /// `places` tells where each place of the text is after the edit.
    public func replaceAll(in s: NSString, range: NSRange? = nil) -> (edit: TextEdit?, count: Int, places: ReplacedPlaces) {
        let full = range ?? NSRange(location: 0, length: s.length)
        let out = NSMutableString()
        var pos = -1
        var start = 0
        var count = 0
        var places = ReplacedPlaces()
        let complete = enumerate(s, full) { m, off, str in
            let loc = m.range.location + off
            if pos < 0 { pos = loc; start = loc }
            out.append(s.substring(with: NSRange(location: pos, length: loc - pos)))
            out.append(regex.replacementString(for: m, in: str, offset: 0, template: template))
            pos = loc + m.range.length
            places.add(NSRange(location: loc, length: m.range.length), newEnd: start + out.length)
            count += 1
            return true
        }
        guard complete, count > 0, budget?.isExhausted != true else { return (nil, 0, ReplacedPlaces()) }
        return (TextEdit(NSRange(location: start, length: pos - start), out as String), count, places)
    }
}
