import Foundation

/// One replacement in a text: `range` refers to the text before any edit of the same batch.
public struct TextEdit: Equatable, Sendable {
    public var range: NSRange
    public var replacement: String

    public init(_ range: NSRange, _ replacement: String) {
        self.range = range
        self.replacement = replacement
    }

    public var delta: Int { (replacement as NSString).length - range.length }
}

public extension Array where Element == TextEdit {
    /// Applies non-overlapping edits (any order) to `s`, last first so earlier ranges stay valid.
    func apply(to s: NSMutableString) {
        for e in sorted(by: { $0.range.location > $1.range.location }) {
            s.replaceCharacters(in: e.range, with: e.replacement)
        }
    }

    /// Maps a location in the original text to the edited text. Locations inside a replaced range go to its end.
    func map(_ location: Int) -> Int {
        var shift = 0
        for e in self where e.range.location < location || (e.range.length == 0 && e.range.location == location) {
            if NSMaxRange(e.range) <= location {
                shift += e.delta
            } else {
                return e.range.location + shift + (e.replacement as NSString).length
            }
        }
        return location + shift
    }
}

extension String {
    static func spaces(_ n: Int) -> String { n > 0 ? String(repeating: " ", count: n) : "" }
}
