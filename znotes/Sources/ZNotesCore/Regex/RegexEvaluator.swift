import Foundation

public struct RegexMatch: Equatable, Sendable {
    public let range: NSRange
    /// Capture groups 1…n; nil for a group that did not take part in the match.
    public let groups: [NSRange?]

    public init(range: NSRange, groups: [NSRange?]) {
        self.range = range
        self.groups = groups
    }
}

public struct RegexResult: Equatable, Sendable {
    /// The first `RegexEvaluator.tableLimit` matches, empty ones included.
    public var matches: [RegexMatch]
    /// Every match, for the total and highlighting.
    public var total: Int
    /// Non-empty matches of the whole text (highlighting covers all of them, not only the table).
    public var ranges: [NSRange]
    public var groupCount: Int
    public var groupNames: [Int: String]
    /// The text with every match replaced; nil without a replacement.
    public var preview: String?
}

public enum RegexEvaluation: Equatable, Sendable {
    case empty
    /// The diagnostic is nil if only NSRegularExpression rejected the pattern.
    case invalid(RegexDiagnostic?)
    case finished(RegexResult)
    /// Stopped by the time limit (FR-33); the matches found before that, without a total.
    case interrupted(partial: [RegexMatch])
    /// The engine gave up (out of backtracking stack); the matches found before that, without a total.
    case tooComplex(partial: [RegexMatch])
    case cancelled
}

/// Runs a pattern over the regex editor's test text: matches with groups, the total and the replacement preview.
/// The syntax of the pattern and of the replacement (`$1`, `\1`) is the find bar's (FR-29).
public enum RegexEvaluator {
    public static let tableLimit = 10_000
    public static let timeLimit: TimeInterval = 2

    public static func evaluate(pattern: String, flags: RegexFlags, text: String, replacement: String?,
                                timeLimit: TimeInterval = timeLimit, tableLimit: Int = tableLimit,
                                isCancelled: () -> Bool = { false }) -> RegexEvaluation {
        guard !pattern.isEmpty else { return .empty }
        if let d = RegexDiagnostics.check(pattern, flags: flags) { return .invalid(d) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: flags.options) else { return .invalid(nil) }
        let ns = text as NSString
        let template = replacement.map(TextSearch.convertBackreferences)
        let preview = NSMutableString()
        var pos = 0
        var table: [RegexMatch] = []
        var ranges: [NSRange] = []
        var total = 0
        var stopped: RegexEvaluation?
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeLimit * 1_000_000_000)
        let groups = regex.numberOfCaptureGroups
        regex.enumerateMatches(in: text, options: [.reportProgress, .reportCompletion], range: NSRange(location: 0, length: ns.length)) { m, flags, stop in
            if stopped != nil { return }
            if flags.contains(.internalError) { stopped = .tooComplex(partial: table); return }
            if flags.contains(.completed) { return }
            if isCancelled() { stopped = .cancelled; stop.pointee = true; return }
            if DispatchTime.now().uptimeNanoseconds > deadline { stopped = .interrupted(partial: table); stop.pointee = true; return }
            guard let m else { return }
            total += 1
            if m.range.length > 0 { ranges.append(m.range) }
            if table.count < tableLimit {
                table.append(RegexMatch(range: m.range, groups: (0..<groups).map { i in
                    let r = m.range(at: i + 1)
                    return r.location == NSNotFound ? nil : r
                }))
            }
            if let template {
                preview.append(ns.substring(with: NSRange(location: pos, length: m.range.location - pos)))
                preview.append(regex.replacementString(for: m, in: text, offset: 0, template: template))
                pos = NSMaxRange(m.range)
            }
        }
        if let stopped { return stopped }
        if template != nil { preview.append(ns.substring(from: pos)) }
        return .finished(RegexResult(matches: table, total: total, ranges: ranges, groupCount: groups,
                                     groupNames: RegexDiagnostics.groupNames(pattern, flags: flags),
                                     preview: template == nil ? nil : preview as String))
    }
}
