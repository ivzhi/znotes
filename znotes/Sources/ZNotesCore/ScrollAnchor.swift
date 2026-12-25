import Foundation

/// The place at the top of the screen, by the text and not by its height: TextKit only estimates the height of a big
/// text, and every launch estimates it differently.
public struct ScrollAnchor: Codable, Equatable, Sendable {
    /// Line of the file, from 0.
    public var line: Int
    /// UTF-16 offset in the line where the top row starts: a wrapped or a very long line has several rows.
    public var column: Int
    /// How far the row is scrolled above the edge, in points. Negative: there is a gap above it (the first row).
    public var dy: Double

    public init(line: Int, column: Int, dy: Double) {
        self.line = line
        self.column = column
        self.dy = dy
    }

    var isValid: Bool { line >= 0 && column >= 0 && dy.isFinite && abs(dy) < 10_000 }
}

extension KeyedDecodingContainer {
    /// The synthesized decoding of `TabState` calls this one: a damaged anchor must not cost the session.
    func decodeIfPresent(_ type: ScrollAnchor.Type, forKey key: Key) throws -> ScrollAnchor? {
        guard let anchor = try? decode(type, forKey: key), anchor.isValid else { return nil }
        return anchor
    }
}
