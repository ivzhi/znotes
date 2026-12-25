import Foundation

public enum TokenKind: Sendable, Equatable { case keyword, string, comment, number, tag, attribute }

public struct Token: Equatable, Sendable {
    public var range: NSRange
    public var kind: TokenKind
}

/// Colors of one tab's text. Keeps states of the scanner along the text (`LexStateCache`), so a comment or a string
/// opened far above is known, and what an edit costs does not depend on the size of the file. Main thread only.
///
/// The owner calls `edited` after every change of the characters. With `source` set, states missing after opening a big
/// file or after an edit that changes everything below are filled in the background from a copy of the text.
public final class SyntaxHighlighter {
    public let language: SyntaxLanguage
    /// Lines with more characters get no colors. The scanner goes through them all the same.
    public static let longestLine = 10_000
    /// Farther than this from the nearest known state, the scan starts `lookBack` characters above instead.
    static let farthest = 2_000_000, lookBack = 20_000
    /// Background scan after an edit waits for a pause in typing.
    public static let pause: TimeInterval = 0.4

    private let grammars: [Grammar]
    private var cache: LexStateCache
    /// The current text, for the background scan; nil turns it off.
    public var source: (() -> NSString)? { didSet { fill(after: 0) } }
    /// The background scan has finished: colors far from the last known state may be different now.
    public var onFilled: (() -> Void)?

    public init(language: SyntaxLanguage) {
        self.language = language
        grammars = Lexer.grammars(for: language)
        cache = LexStateCache(initial: Lexer.initialState(grammars), length: 0)
    }

    deinit { running?.cancel() }

    /// Colors in all of the text are exact.
    public var isComplete: Bool { cache.isComplete }

    /// `range` of the new text replaced `range.length - delta` characters.
    public func edited(in text: NSString, range: NSRange, changeInLength delta: Int) {
        guard cache.length + delta == text.length else { return reset(text) }
        cache.edited(text, grammars, range: range, changeInLength: delta)
        running?.cancel()
        running = nil
        if !cache.isComplete { fill(after: Self.pause) }
    }

    private func reset(_ text: NSString) {
        running?.cancel()
        running = nil
        cache = LexStateCache(initial: Lexer.initialState(grammars), length: text.length)
        fill(after: 0)
    }

    public func tokens(in s: NSString, range: NSRange) -> [Token] {
        if cache.length != s.length { reset(s) }
        let r = NSIntersectionRange(range, NSRange(location: 0, length: s.length))
        let parts = Self.parts(of: r, in: s)
        guard let first = parts.first, let last = parts.last else { return [] }
        let start = first.location, end = NSMaxRange(last)
        var p = cache.nearest(to: start)
        let isGuess = start - p.position > Self.farthest
        if isGuess { p = LexStateCache.Point(position: Self.lineStart(near: start - Self.lookBack, in: s), state: Lexer.initialState(grammars)) }
        var lexer = Lexer(grammars, text: s, position: p.position, state: p.state)
        defer { lexer.free() }
        LexStateCache.scan(&lexer, to: start) { if !isGuess { cache.append($0) } }
        // A step may have passed the start with a token across it.
        if lexer.position > start {
            lexer.free()
            let near = isGuess ? p : cache.nearest(to: start)
            lexer = Lexer(grammars, text: s, position: near.position, state: near.state)
        }
        lexer.collect(to: end)
        return Self.cut(lexer.tokens, to: parts)
    }

    /// Parts of the tokens inside `parts`; both are in order.
    private static func cut(_ tokens: [Token], to parts: [NSRange]) -> [Token] {
        var out: [Token] = []
        out.reserveCapacity(tokens.count)
        var i = 0
        for t in tokens {
            while i < parts.count, NSMaxRange(parts[i]) <= t.range.location { i += 1 }
            var k = i
            while k < parts.count, parts[k].location < NSMaxRange(t.range) {
                let r = NSIntersectionRange(t.range, parts[k])
                if r.length > 0 { out.append(Token(range: r, kind: t.kind)) }
                k += 1
            }
        }
        return out
    }

    // MARK: Lines

    /// `r` without the lines longer than `longestLine`. Reads at most that much around `r`.
    static func parts(of r: NSRange, in s: NSString) -> [NSRange] {
        guard r.length > 0 else { return [] }
        var out: [NSRange] = []
        var from = r.location, at = r.location
        let end = NSMaxRange(r)
        // Characters of the first line before the range; one too many when there are more than the limit.
        var before = r.location - lineStart(from: r.location, limit: longestLine + 1, in: s)
        while at < end {
            let next = newline(from: at, to: min(s.length, at + longestLine + 1), in: s)
            let lineEnd = next ?? (s.length - at <= longestLine ? s.length : nil)
            if let lineEnd, before + lineEnd - at <= longestLine {
                at = lineEnd + 1
            } else {
                if at > from { out.append(NSRange(location: from, length: at - from)) }
                let stop = lineEnd ?? newline(from: at, to: end, in: s) ?? end
                from = min(stop, end)
                at = stop + 1
            }
            before = 0
        }
        if end > from { out.append(NSRange(location: from, length: end - from)) }
        return out
    }

    /// A line ends at a LF, a CR or a CRLF; the LF of a CRLF reads here as one more line, an empty one.
    private static let lineBreaks = CharacterSet(charactersIn: "\n\r")

    private static func newline(from a: Int, to b: Int, in s: NSString) -> Int? {
        guard b > a else { return nil }
        let r = s.rangeOfCharacter(from: lineBreaks, options: .literal, range: NSRange(location: a, length: b - a))
        return r.location == NSNotFound ? nil : r.location
    }

    private static func lineStart(from i: Int, limit: Int, in s: NSString) -> Int {
        let low = max(0, i - limit)
        guard i > low else { return low }
        let r = s.rangeOfCharacter(from: lineBreaks, options: [.literal, .backwards], range: NSRange(location: low, length: i - low))
        return r.location == NSNotFound ? low : NSMaxRange(r)
    }

    private static func lineStart(near i: Int, in s: NSString) -> Int { lineStart(from: max(0, i), limit: 2_000, in: s) }

    // MARK: Background scan

    private final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }

    private var running: Job?
    private static let queue = DispatchQueue(label: "znotes.syntax", qos: .userInitiated)

    private func fill(after delay: TimeInterval) {
        guard source != nil else { return }
        running?.cancel()
        let job = Job()
        running = job
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.start(job) }
    }

    private func start(_ job: Job) {
        guard !job.isCancelled, let text = source?() else { return }
        if cache.length != text.length { return reset(text) }
        guard !cache.isComplete else { return }
        // Copies only the part without states (and the character before it).
        let p = cache.points[cache.points.count - 1]
        let base = max(0, p.position - 1)
        let copy = text.substring(with: NSRange(location: base, length: text.length - base)) as NSString
        let grammars = grammars
        Self.queue.async { [weak self] in
            var found: [LexStateCache.Point] = []
            var lexer = Lexer(grammars, text: copy, position: p.position - base, state: p.state)
            defer { lexer.free() }
            let finished = LexStateCache.scan(&lexer, to: copy.length, goOn: { !job.isCancelled }) {
                found.append(LexStateCache.Point(position: $0.position + base, state: $0.state))
            }
            guard finished else { return }
            DispatchQueue.main.async {
                // An edit cancels the job, so the points belong to the current text.
                guard let self, !job.isCancelled else { return }
                self.running = nil
                for q in found { self.cache.append(q) }
                self.onFilled?()
            }
        }
    }
}
