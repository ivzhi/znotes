import Foundation

public enum LongLineGuard: Sendable {
    case replace, ask, copyOnly

    private static let warning = 50_000
    private static let limit = 1_000_000

    /// Ranges use the editor's UTF-16 offsets. Thresholds count user-visible characters.
    public static func evaluate(text: String, range: NSRange, result: String) throws -> Self {
        try evaluate(text: text, edits: [TextEdit(range, result)])
    }

    /// Build the prospective text once so adjacent edits and graphemes across seams count together.
    public static func evaluate(text: String, edits: [TextEdit]) throws -> Self {
        let source = text as NSString
        var output = ""
        var start = 0
        for edit in edits.sorted(by: { $0.range.location < $1.range.location }) {
            try Task.checkCancellation()
            output += source.substring(with: NSRange(location: start, length: edit.range.location - start))
            output += edit.replacement
            start = NSMaxRange(edit.range)
        }
        output += source.substring(from: start)
        let longest = try maximum(in: output)
        guard longest > warning, try maximum(in: text) < longest else { return .replace }
        return longest > limit ? .copyOnly : .ask
    }

    private static func maximum(in text: String) throws -> Int {
        var longest = 0
        var length = 0
        for character in text {
            if length % 16384 == 0 { try Task.checkCancellation() }
            if character.isNewline {
                longest = max(longest, length)
                length = 0
            } else {
                length += 1
            }
        }
        return max(longest, length)
    }
}
