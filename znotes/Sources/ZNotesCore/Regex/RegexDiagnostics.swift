import CICU
import Foundation

/// Regex editor flags. The find bar always matches `^`/`$` at line breaks; `findBarPattern` carries the difference.
public struct RegexFlags: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let ignoreCase = RegexFlags(rawValue: 1)
    /// `^` and `$` match at every line break, not only at the ends of the text.
    public static let multiline = RegexFlags(rawValue: 2)
    /// `.` also matches line breaks.
    public static let dotAll = RegexFlags(rawValue: 4)
    /// Free spacing: whitespace is ignored and `#` starts a comment.
    public static let extended = RegexFlags(rawValue: 8)

    public var options: NSRegularExpression.Options {
        var o: NSRegularExpression.Options = []
        if contains(.ignoreCase) { o.insert(.caseInsensitive) }
        if contains(.multiline) { o.insert(.anchorsMatchLines) }
        if contains(.dotAll) { o.insert(.dotMatchesLineSeparators) }
        if contains(.extended) { o.insert(.allowCommentsAndWhitespace) }
        return o
    }

    var icu: UInt32 {
        var f: UInt32 = 0
        if contains(.ignoreCase) { f |= UREGEX_CASE_INSENSITIVE.rawValue }
        if contains(.multiline) { f |= UREGEX_MULTILINE.rawValue }
        if contains(.dotAll) { f |= UREGEX_DOTALL.rawValue }
        if contains(.extended) { f |= UREGEX_COMMENTS.rawValue }
        return f
    }

    /// The same search for the find bar, which always uses `^`/`$` per line and has its own case option:
    /// the other differences become an inline prefix such as `(?sx-m)`. "Whole word" must be off.
    public func findBarPattern(_ pattern: String) -> (pattern: String, caseSensitive: Bool) {
        var on = ""
        if contains(.dotAll) { on += "s" }
        if contains(.extended) { on += "x" }
        let off = contains(.multiline) ? "" : "-m"
        let prefix = on.isEmpty && off.isEmpty ? "" : "(?" + on + off + ")"
        return (prefix + pattern, !contains(.ignoreCase))
    }
}

/// Why a pattern does not compile. The first five are the cases the regex editor must tell apart (FR-30).
public enum RegexProblem: Equatable, Sendable {
    case unclosedGroup
    case unclosedClass
    case unmatchedClosingParen
    case nothingToRepeat
    case missingGroup
    case duplicateGroupName
    case invalidGroupName
    case badEscape
    case badProperty
    case badInterval
    case maxLessThanMin
    case unboundedLookBehind
    case invalidRange
    case numberTooBig
    case invalidFlag
    case unsupported
    case syntax
}

public struct RegexDiagnostic: Equatable, Sendable {
    public let problem: RegexProblem
    /// UTF-16 offset of the character where the engine stopped; the pattern length when it ran off the end.
    public let location: Int
    /// 1-based line and character column of `location`.
    public let line: Int
    public let column: Int

    public init(problem: RegexProblem, location: Int, line: Int, column: Int) {
        self.problem = problem
        self.location = location
        self.line = line
        self.column = column
    }
}

/// Compiles patterns with the system ICU C API to learn why they are invalid. NSRegularExpression runs on the same
/// ICU, so both accept and reject the same patterns; it only reports "invalid" without a reason.
public enum RegexDiagnostics {
    /// nil when the pattern is valid.
    public static func check(_ pattern: String, flags: RegexFlags = []) -> RegexDiagnostic? {
        guard let raw = compile(pattern, flags) else { return nil }
        var problem = classify(raw, pattern)
        if raw.code == U_REGEX_MISMATCHED_PAREN {
            // One code covers both "(" left open and a stray ")". With ")" appended (after a line break, which ends
            // a `#` comment in free-spacing mode), a stray ")" is still reported at the same place; an open "("
            // is either closed or reported elsewhere.
            let again = compile(pattern + "\n)", flags)
            let stray = again.map { $0.code == U_REGEX_MISMATCHED_PAREN && $0.line == raw.line && $0.offset == raw.offset } ?? false
            problem = stray ? .unmatchedClosingParen : .unclosedGroup
        }
        let length = (pattern as NSString).length
        var location = position(of: raw, in: pattern) ?? length
        if problem == .unclosedGroup || problem == .unclosedClass { location = length }
        let (line, column) = lineAndColumn(of: location, in: pattern)
        return RegexDiagnostic(problem: problem, location: location, line: line, column: column)
    }

    /// Names of the named capture groups by group number.
    public static func groupNames(_ pattern: String, flags: RegexFlags = []) -> [Int: String] {
        guard let finder = try? NSRegularExpression(pattern: #"\(\?<([A-Za-z][A-Za-z0-9]*)>"#) else { return [:] }
        let ns = pattern as NSString
        let candidates = finder.matches(in: pattern, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) }
        guard !candidates.isEmpty else { return [:] }
        let units = Array(pattern.utf16)
        var status = U_ZERO_ERROR
        var parseError = UParseError()
        guard let re = units.withUnsafeBufferPointer({
            uregex_open($0.baseAddress, Int32(units.count), flags.icu, &parseError, &status)
        }), status.rawValue <= U_ZERO_ERROR.rawValue else { return [:] }
        defer { uregex_close(re) }
        var out: [Int: String] = [:]
        for name in candidates {
            // A candidate may sit in a class or an escape: only names the engine knows are kept.
            let n = Array(name.utf16)
            var s = U_ZERO_ERROR
            let number = n.withUnsafeBufferPointer { uregex_groupNumberFromName(re, $0.baseAddress, Int32(n.count), &s) }
            if s.rawValue <= U_ZERO_ERROR.rawValue, number > 0 { out[Int(number)] = name }
        }
        return out
    }

    struct Raw {
        let code: UErrorCode
        let line: Int
        let offset: Int
    }

    static func compile(_ pattern: String, _ flags: RegexFlags) -> Raw? {
        let units = Array(pattern.utf16)
        var status = U_ZERO_ERROR
        var parseError = UParseError()
        let re = units.withUnsafeBufferPointer {
            uregex_open($0.baseAddress, Int32(units.count), flags.icu, &parseError, &status)
        }
        if let re { uregex_close(re) }
        guard status.rawValue > U_ZERO_ERROR.rawValue else { return nil }
        return Raw(code: status, line: Int(parseError.line), offset: Int(parseError.offset))
    }

    private static func classify(_ raw: Raw, _ pattern: String) -> RegexProblem {
        switch raw.code {
        case U_REGEX_MISMATCHED_PAREN: return .unclosedGroup
        case U_REGEX_MISSING_CLOSE_BRACKET: return .unclosedClass
        case U_REGEX_INVALID_BACK_REF: return .missingGroup
        case U_REGEX_INVALID_CAPTURE_GROUP_NAME:
            // Also reported for `\k<name>` with no such group and for a name used twice.
            let before = (pattern as NSString).substring(to: min((pattern as NSString).length, position(of: raw, in: pattern).map { $0 + 1 } ?? 0))
            let ref = before.range(of: "\\k<", options: .backwards)?.lowerBound
            let def = before.range(of: "(?<", options: .backwards)?.lowerBound
            switch (ref, def) {
            case let (r?, d?): return r > d ? .missingGroup : .duplicateGroupName
            case (_?, nil): return .missingGroup
            case (nil, _?): return .duplicateGroupName
            default: return .invalidGroupName
            }
        case U_REGEX_BAD_ESCAPE_SEQUENCE: return .badEscape
        case U_REGEX_PROPERTY_SYNTAX: return .badProperty
        case U_REGEX_BAD_INTERVAL: return .badInterval
        case U_REGEX_MAX_LT_MIN: return .maxLessThanMin
        case U_REGEX_LOOK_BEHIND_LIMIT: return .unboundedLookBehind
        case U_REGEX_INVALID_RANGE: return .invalidRange
        case U_REGEX_NUMBER_TOO_BIG: return .numberTooBig
        case U_REGEX_INVALID_FLAG: return .invalidFlag
        case U_REGEX_UNIMPLEMENTED, U_REGEX_SET_CONTAINS_STRING: return .unsupported
        case U_REGEX_RULE_SYNTAX:
            // A quantifier with nothing before it (`*a`, `a**`, `(+a)`, `|?`); `(?` followed by junk is not one.
            guard let at = position(of: raw, in: pattern) else { return .syntax }
            let ns = pattern as NSString
            guard at < ns.length else { return .syntax }
            let c = ns.character(at: at)
            let quantifiers: Set<unichar> = [0x2A, 0x2B, 0x3F, 0x7B] // * + ? {
            guard quantifiers.contains(c) else { return .syntax }
            if c == 0x3F, at > 0, ns.character(at: at - 1) == 0x28 { return .syntax } // "(?"
            return .nothingToRepeat
        default: return .syntax
        }
    }

    /// ICU reports the line and the number of characters (code points) read on it; line breaks are CR, LF, CRLF,
    /// NEL and LS. Returns the UTF-16 offset of the last character read.
    static func position(of raw: Raw, in pattern: String) -> Int? {
        guard raw.line >= 1 else { return nil }
        var line = 1
        var column = 0
        var utf16 = 0
        var lastWasCR = false
        if raw.line == 1 && raw.offset == 0 { return 0 }
        for scalar in pattern.unicodeScalars {
            let v = scalar.value
            let isBreak = v == 0x0D || v == 0x85 || v == 0x2028 || (v == 0x0A && !lastWasCR)
            if v == 0x0A && lastWasCR {
                // The LF of a CRLF belongs to the break counted at the CR.
            } else if isBreak {
                if line == raw.line && column + 1 == raw.offset { return utf16 }
                line += 1
                column = 0
            } else {
                column += 1
                if line == raw.line && column == raw.offset { return utf16 }
            }
            lastWasCR = v == 0x0D
            utf16 += scalar.utf16.count
        }
        return nil
    }

    static func lineAndColumn(of location: Int, in pattern: String) -> (Int, Int) {
        let ns = pattern as NSString
        let head = ns.substring(to: min(location, ns.length))
        var line = 1
        var column = 1
        var lastWasCR = false
        for scalar in head.unicodeScalars {
            let v = scalar.value
            if v == 0x0A && lastWasCR {
            } else if v == 0x0D || v == 0x0A || v == 0x85 || v == 0x2028 {
                line += 1
                column = 1
            } else {
                column += 1
            }
            lastWasCR = v == 0x0D
        }
        return (line, column)
    }
}
