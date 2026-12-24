import Foundation

/// States of the scanner at places about 16 000 characters apart: colors anywhere in a big file need only a short scan
/// from the nearest one. All of them are right for the current text; the ones an edit may have changed are dropped.
struct LexStateCache {
    static let step = 16_000
    /// After an edit so many of the following places are compared, no farther than `verifyDistance`, before the rest is dropped.
    private static let verifyPoints = 4, verifyDistance = 200_000

    struct Point: Equatable, Sendable {
        var position: Int
        var state: LexState
    }

    private(set) var points: [Point]
    private(set) var length: Int

    init(initial: LexState, length: Int) {
        points = [Point(position: 0, state: initial)]
        self.length = length
    }

    /// There is a state near every place of the text.
    var isComplete: Bool { length - points[points.count - 1].position <= 2 * Self.step }

    /// The last point at or before `position`.
    func nearest(to position: Int) -> Point {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].position <= position { lo = mid + 1 } else { hi = mid }
        }
        return points[max(0, lo - 1)]
    }

    /// Continues the list; points that are not after its end are already known.
    mutating func append(_ p: Point) {
        if p.position >= points[points.count - 1].position + Self.step { points.append(p) }
    }

    /// Goes on with `lexer` to `end`, reporting a point every `step` characters. False when `goOn` stopped it.
    @discardableResult
    static func scan(_ lexer: inout Lexer, to end: Int, goOn: () -> Bool = { true }, found: (Point) -> Void) -> Bool {
        while lexer.position < end {
            guard goOn() else { return false }
            let next = lexer.position + step
            lexer.run(to: min(end, next))
            if lexer.position >= next { found(Point(position: lexer.position, state: lexer.state)) }
        }
        return true
    }

    /// `range` of the new `text` replaced `range.length - delta` characters. Scans from before the edit to the next
    /// points; as soon as a state is the same as before the edit, all the later ones are, too.
    mutating func edited(_ text: NSString, _ grammars: [Grammar], range: NSRange, changeInLength delta: Int) {
        length = text.length
        let oldEnd = NSMaxRange(range) - delta
        // Steps before a point may have looked at characters after it.
        let kept = max(1, firstIndex(after: range.location - Lexer.lookahead))
        let next = max(kept, firstIndex(after: oldEnd))
        var later = Array(points[next...])
        points.removeSubrange(kept...)
        guard !later.isEmpty else { return }
        if delta != 0 { for i in later.indices { later[i].position += delta } }

        let start = points[kept - 1]
        var lexer = Lexer(grammars, text: text, position: start.position, state: start.state)
        defer { lexer.free() }
        for (i, p) in later.prefix(Self.verifyPoints).enumerated() {
            guard p.position - start.position <= Self.verifyDistance else { return }
            Self.scan(&lexer, to: p.position) { if p.position - $0.position > Self.step / 2 { append($0) } }
            if lexer.position == p.position, lexer.state == p.state {
                points += later[i...]
                return
            }
        }
    }

    /// Index of the first point after `position`.
    private func firstIndex(after position: Int) -> Int {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].position <= position { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}
