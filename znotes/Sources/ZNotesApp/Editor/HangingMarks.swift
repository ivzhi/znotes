import AppKit

/// The marks of list items stand to the left of the text (`ZnLayout.hang`): where the first row starts, and how the marks are
/// spaced so that the text is at its edge whether they are hidden, shown or replaced by a widget.
struct HangingMarks {
    /// Of one block. Several start in one line in `- - a`.
    struct Hang {
        /// The characters before it, from the start of the line, stand to the left of `edge`.
        var end: Int
        var edge: CGFloat
    }

    /// What is seen instead of these characters is so wide.
    struct Cover {
        var range: NSRange
        var width: CGFloat
    }

    private struct Mark {
        var range: NSRange
        var width: CGFloat
        /// How narrow it may be made to have the others fit.
        var least: CGFloat
        var isSpace: Bool
    }

    /// Of the first row.
    private(set) var start: CGFloat = 0
    /// Of the text. It is to the right of the edge of the last hang by what is around the blocks inside.
    private(set) var edge: CGFloat
    /// The text is so much further to the right: the marks have no room, such as a long number.
    let shift: CGFloat
    /// What to add to the distances after characters.
    private(set) var kerns: [(range: NSRange, kern: CGFloat)] = []

    /// A space next to a mark is not made narrower than that, in sizes of the font of the tab.
    private static let leastSpace: CGFloat = 0.25

    /// `atRest`: covers without the caret. The edge depends only on them, so the text stays when the caret comes: then the
    /// marks are pressed together if there is no other way. `inner`: from the edge of the last hang to the text, such as the
    /// bar of a quote that starts an item. The marks stay to the left of it.
    init(_ s: NSAttributedString, hangs: [Hang], inner: CGFloat, atRest: [Cover], now: [Cover], em: CGFloat) {
        let rest = Self.marks(s, hangs, atRest, em).map { $0.reduce(0) { $0 + $1.least } }
        let shift = max(0, -Self.starts(rest, hangs)[0])
        self.shift = shift
        let hangs = hangs.map { Hang(end: $0.end, edge: $0.edge + shift) }
        edge = hangs[hangs.count - 1].edge + inner

        var marks = Self.marks(s, hangs, now, em)
        func start(_ width: (Mark) -> CGFloat) -> CGFloat { Self.starts(marks.map { $0.reduce(0) { $0 + width($1) } }, hangs)[0] }
        let natural = start { $0.width }
        if natural < 0 {
            let least = start { $0.least }
            // First the spaces, and then the marks themselves.
            let ofSpaces = least < 0 ? 1 : natural / (natural - least)
            let empty = least < 0 ? start { $0.isSpace ? $0.least : 0 } : 0
            let ofMarks = least < 0 && empty > least ? min(1, least / (least - empty)) : 0
            for i in marks.indices {
                for k in marks[i].indices {
                    let m = marks[i][k], less = m.isSpace ? (m.width - m.least) * ofSpaces : m.width * ofMarks
                    guard less > 0 else { continue }
                    marks[i][k].width -= less
                    let count = (s.string as NSString).substring(with: m.range).count
                    kerns.append((m.range, -less / CGFloat(max(1, count))))
                }
            }
        }
        let widths = marks.map { $0.reduce(0) { $0 + $1.width } }, starts = Self.starts(widths, hangs)
        self.start = max(0, starts[0])
        /// What to move away from what follows it. None: nothing of the marks is seen, as `:` of a definition.
        var place: Int?
        for (i, hang) in hangs.enumerated() where hang.end > 0 {
            let next = i + 1 < hangs.count ? starts[i + 1] : edge
            let gap = next - max(0, starts[i]) - widths[i]
            let first = i > 0 ? hangs[i - 1].end : 0
            func isMovable(_ at: Int) -> Bool { at >= first && !now.contains { NSLocationInRange(at, $0.range) } }
            if widths[i] > 0 {
                // What is covered cannot be moved.
                let last = (first..<max(first, hang.end)).last(where: isMovable) ?? hang.end - 1
                // The caret before a character stands in the middle of what is added before it, and the one at the start of the
                // text has to be next to the text: the last space is moved instead.
                place = isMovable(last - 1) ? last - 1 : last
            }
            guard gap > 0.01 else { continue }
            if let place { kerns.append((NSRange(location: place, length: 1), gap)) } else { self.start += gap }
        }
    }

    /// Where the marks of every hang start: next to its edge, or to the marks after it.
    private static func starts(_ widths: [CGFloat], _ hangs: [Hang]) -> [CGFloat] {
        var out = [CGFloat](repeating: 0, count: hangs.count), next = CGFloat.infinity
        for i in hangs.indices.reversed() {
            next = min(hangs[i].edge, next) - widths[i]
            out[i] = next
        }
        return out
    }

    /// Of every hang. What is covered by nothing has no mark.
    private static func marks(_ s: NSAttributedString, _ hangs: [Hang], _ covers: [Cover], _ em: CGFloat) -> [[Mark]] {
        let string = s.string as NSString
        let total = hangs.map(\.end).max() ?? 0
        var i = 0, isIndent = true
        return hangs.map { hang in
            var out: [Mark] = []
            func isSpace(_ i: Int) -> Bool { string.character(at: i) == 0x20 }
            /// The characters around change the width: a font brings `.` and a space closer to each other.
            var line: (start: Int, line: CTLine)?
            func width(_ r: NSRange) -> CGFloat {
                if line == nil { line = (r.location, Self.line(s, NSRange(location: r.location, length: total - r.location))) }
                guard let line else { return 0 }
                return CTLineGetOffsetForStringIndex(line.line, NSMaxRange(r) - line.start, nil) - CTLineGetOffsetForStringIndex(line.line, r.location - line.start, nil)
            }
            func cover(at i: Int) -> Cover? {
                let all = covers.filter { NSLocationInRange(i, $0.range) }
                return all.first { $0.width > 0 } ?? all.first
            }
            while i < hang.end {
                if let c = cover(at: i) {
                    let end = min(hang.end, NSMaxRange(c.range))
                    // A widget cannot be made narrower.
                    if c.width > 0, i == c.range.location {
                        out.append(Mark(range: NSRange(location: i, length: 0), width: c.width, least: c.width, isSpace: true))
                        isIndent = false
                    }
                    i = end
                    line = nil
                    continue
                }
                var end = i + 1
                if isSpace(i) {
                    let r = NSRange(location: i, length: 1), width = width(r)
                    out.append(Mark(range: r, width: width, least: isIndent ? 0 : min(width, leastSpace * em), isSpace: true))
                } else {
                    while end < hang.end, !isSpace(end), cover(at: end) == nil { end += 1 }
                    let r = NSRange(location: i, length: end - i), width = width(r)
                    out.append(Mark(range: r, width: width, least: width, isSpace: false))
                    isIndent = false
                }
                i = end
            }
            return out
        }
    }

    private static func line(_ s: NSAttributedString, _ r: NSRange) -> CTLine {
        let part = NSMutableAttributedString(attributedString: s.attributedSubstring(from: r))
        // The indents of the paragraph are not those of the mark.
        part.removeAttribute(.paragraphStyle, range: NSRange(location: 0, length: r.length))
        return CTLineCreateWithAttributedString(part)
    }
}
