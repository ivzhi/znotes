import Foundation

/// Colors of pieces of code inside a text of another kind, as blocks of code in Markdown. Keeps the text and the tokens of
/// the last pieces: a piece is scanned again, all of it, only when its text is another one. Main thread only.
public final class CodeColors {
    /// A longer piece has one color, as on the page of the Markdown split (`LONGEST_CODE` in page.js).
    public static let longest = 100_000
    /// Texts kept for the next question, in characters.
    private static let mostKept = 1_000_000

    private final class Piece {
        let language: SyntaxLanguage, text: NSString
        /// Inside the piece, not a part of the code.
        let marks: [NSRange]
        /// Without `marks`.
        let tokens: [Token]

        init(_ language: SyntaxLanguage, _ text: NSString, _ marks: [NSRange]) {
            self.language = language
            self.text = text
            self.marks = marks
            let code: NSString
            if marks.isEmpty { code = text } else {
                // As many spaces: every place stays the same.
                let blank = NSMutableString(string: text)
                for m in marks { blank.replaceCharacters(in: m, with: String(repeating: " ", count: m.length)) }
                code = blank
            }
            let all = SyntaxHighlighter(language: language).tokens(in: code, range: NSRange(location: 0, length: code.length))
            tokens = marks.isEmpty ? all : Token.cut(all, outside: marks)
        }
    }

    private struct Place: Hashable {
        var code: NSRange
        var language: String
    }

    /// Off: nothing has colors.
    public var isOn = true
    /// The pieces of the text as it is now.
    private var known: [Place: Piece?] = [:]
    /// The last used one is at the end.
    private var kept: [Piece] = []
    /// Pieces scanned so far. For tests.
    public private(set) var scans = 0

    public init() {}

    /// The text, or what is code in it, may be another one.
    public func textChanged() { known.removeAll(keepingCapacity: true) }

    /// Tokens of the code at `code` of the text that are in `range`, relative to its start. `marks`: parts of the text that are
    /// not code, in order; asked for only when the text may have changed.
    public func tokens(of code: NSRange, language: String, in range: NSRange, text: NSString, marks: () -> [NSRange]) -> [Token] {
        let part = NSIntersectionRange(code, range)
        guard isOn, part.length > 0, NSMaxRange(code) <= text.length else { return [] }
        let place = Place(code: code, language: language)
        let piece: Piece?
        if let found = known[place] { piece = found } else {
            piece = self.piece(at: code, language, text, marks)
            known[place] = .some(piece)
        }
        guard let piece else { return [] }
        let from = part.location - code.location, to = from + part.length, shift = code.location - range.location
        // The first one that ends after the start.
        var low = 0, high = piece.tokens.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(piece.tokens[middle].range) > from { high = middle } else { low = middle + 1 }
        }
        var out: [Token] = []
        for t in piece.tokens[low...] {
            guard t.range.location < to else { break }
            var r = NSIntersectionRange(t.range, NSRange(location: from, length: to - from))
            r.location += shift
            out.append(Token(range: r, kind: t.kind))
        }
        return out
    }

    private func piece(at code: NSRange, _ name: String, _ text: NSString, _ marks: () -> [NSRange]) -> Piece? {
        guard code.length <= Self.longest, let language = SyntaxLanguage.named(name) else { return nil }
        let source = text.substring(with: code) as NSString
        let marks = marks().compactMap { m -> NSRange? in
            let r = NSIntersectionRange(m, code)
            return r.length > 0 ? NSRange(location: r.location - code.location, length: r.length) : nil
        }
        let piece: Piece
        if let i = kept.lastIndex(where: { $0.text.length == source.length && $0.language.id == language.id && $0.marks == marks && $0.text.isEqual(to: source as String) }) {
            piece = kept.remove(at: i)
        } else {
            scans += 1
            piece = Piece(language, source, marks)
        }
        kept.append(piece)
        var total = kept.reduce(0) { $0 + $1.text.length }
        while total > Self.mostKept, kept.count > 1 { total -= kept.removeFirst().text.length }
        return piece
    }
}

extension Token {
    /// Parts of the tokens outside of `holes`; both are in order.
    public static func cut(_ tokens: [Token], outside holes: [NSRange]) -> [Token] {
        guard !holes.isEmpty else { return tokens }
        var out: [Token] = []
        out.reserveCapacity(tokens.count)
        var i = 0
        for t in tokens {
            while i < holes.count, NSMaxRange(holes[i]) <= t.range.location { i += 1 }
            var from = t.range.location, k = i
            let end = NSMaxRange(t.range)
            while k < holes.count, holes[k].location < end {
                if holes[k].location > from { out.append(Token(range: NSRange(location: from, length: holes[k].location - from), kind: t.kind)) }
                from = max(from, NSMaxRange(holes[k]))
                k += 1
            }
            if end > from { out.append(Token(range: NSRange(location: from, length: end - from), kind: t.kind)) }
        }
        return out
    }
}
