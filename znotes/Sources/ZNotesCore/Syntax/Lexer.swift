import Foundation

/// What the scanner is inside of.
struct LexFrame: Equatable, Sendable {
    enum Mode: UInt8, Sendable { case code, string, rawString, lineComment, blockComment, markup, tag }
    var mode = Mode.code
    /// Index in `Lexer.grammars`: the language itself, then JS and CSS inside HTML.
    var grammar: UInt8 = 0
    /// `string`: index of the rule. `tag`: grammar of the text after the tag (0: markup).
    var rule: UInt8 = 0
    /// `code` in `${…}`: open braces. `blockComment`: nesting. `rawString`: number of `#`.
    var count: Int32 = 0
    /// `code`: the last token was a value, so `/` divides. `tag`: after `=`.
    var flag = false
}

/// Complete state of the scanner between two characters: the color of the text after it depends on nothing else before it.
struct LexState: Equatable, Sendable {
    /// Enclosing constructs, outermost first.
    var outer: [LexFrame] = []
    var top = LexFrame()
}

/// A language prepared for scanning.
final class Grammar: Sendable {
    struct Quote: Sendable {
        let text: [unichar]
        let rule: StringRule
    }

    static let blank: UInt8 = 0, other: UInt8 = 1, word: UInt8 = 2, digit: UInt8 = 3, special: UInt8 = 4

    let quotes: [Quote]
    let lineComment, commentOpen, commentClose: [unichar]
    let nested, ignoresCase: Bool
    let special: SyntaxLanguage.Special?
    /// Kind of every ASCII character.
    let classes: [UInt8]
    let longestKeyword: Int
    /// Keywords by hash.
    private let table: [[[unichar]]]

    init(_ l: SyntaxLanguage) {
        quotes = l.strings.map { Quote(text: Array($0.quote.utf16), rule: $0) }
        lineComment = Array((l.lineComment ?? "").utf16)
        commentOpen = Array((l.blockComment?.open ?? "").utf16)
        commentClose = Array((l.blockComment?.close ?? "").utf16)
        nested = l.nestedComments
        ignoresCase = l.ignoresCase
        special = l.special
        var c = [UInt8](repeating: Self.other, count: 128)
        for i in 0..<128 {
            switch UInt8(i) {
            case 0x20, 0x09, 0x0A, 0x0D: c[i] = Self.blank
            case UInt8(ascii: "0")...UInt8(ascii: "9"): c[i] = Self.digit
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "_"), UInt8(ascii: "@"): c[i] = Self.word
            default: break
            }
        }
        var starts = quotes.map { $0.text[0] } + lineComment.prefix(1) + commentOpen.prefix(1)
        if special == .javaScript {
            c[0x24] = Self.word // $
            starts += "{}/+-".utf16
        }
        if special == .rust { starts += "'".utf16 }
        for s in starts { c[Int(s)] = Self.special }
        classes = c
        var t = [[[unichar]]](repeating: [], count: 512)
        for k in l.keywords {
            let chars = Array(k.utf16)
            t[Self.hash(chars, count: chars.count) & 511].append(chars)
        }
        table = t
        longestKeyword = l.keywords.map(\.utf16.count).max() ?? 0
    }

    @inline(__always)
    private static func hash(_ c: some Collection<unichar>, count: Int) -> Int {
        var h: UInt32 = 5381
        for x in c { h = (h &* 33) ^ UInt32(x) }
        return Int(h)
    }

    /// `chars` is lowercase when the language ignores case.
    func isKeyword(_ chars: UnsafeBufferPointer<unichar>) -> Bool {
        for k in table[Self.hash(chars, count: chars.count) & 511] where k.count == chars.count {
            if k.elementsEqual(chars) { return true }
        }
        return false
    }
}

/// Scans text from a known state. Every step depends only on the state and on the characters from the position on (and
/// the one before it), never on where a scan is asked to stop, so scans that start at different places agree.
struct Lexer {
    /// No step looks at more characters after the place where it ends.
    static let lookahead = 1_100
    /// A word or a number is taken in parts of this length: a step is short even if a whole file is one "word".
    private static let longestWord = 4_096
    private static let longestRegex = 1_000
    /// Deeper `${…}` is colored as a string.
    private static let deepest = 32

    let grammars: [Grammar]
    let text: NSString
    let length: Int
    private(set) var position: Int
    private(set) var state: LexState
    /// Tokens are collected from here on.
    private var from = Int.max
    private(set) var tokens: [Token] = []

    private let buffer: UnsafeMutablePointer<unichar>
    private var base = 0, loaded = 0
    private static let block = 16_384

    static func grammars(for l: SyntaxLanguage) -> [Grammar] {
        l.special == .html ? [Grammar(l), Grammar(.withID("javascript")!), Grammar(SyntaxLanguage.css)] : [Grammar(l)]
    }

    static func initialState(_ grammars: [Grammar]) -> LexState {
        LexState(top: LexFrame(mode: grammars[0].special == .html ? .markup : .code))
    }

    /// Call `free()` in the end.
    init(_ grammars: [Grammar], text: NSString, position: Int, state: LexState) {
        self.grammars = grammars
        self.text = text
        self.position = position
        self.state = state
        length = text.length
        buffer = .allocate(capacity: Self.block)
    }

    func free() { buffer.deallocate() }

    /// Goes on until the position is at or a little after `end`.
    mutating func run(to end: Int) {
        let end = min(end, length)
        while position < end { step(end) }
    }

    /// The same, collecting the tokens of `position..<end` (the last one may stick out).
    mutating func collect(to end: Int) {
        from = position
        run(to: end)
    }

    // MARK: Characters

    /// 0 outside of the text.
    @inline(__always)
    private mutating func at(_ i: Int) -> unichar {
        let k = i - base
        if k >= 0, k < loaded { return buffer[k] }
        return load(i)
    }

    @inline(never)
    private mutating func load(_ i: Int) -> unichar {
        guard i >= 0, i < length else { return 0 }
        base = max(0, i - 64) // steps look a little back
        loaded = min(Self.block, length - base)
        text.getCharacters(buffer, range: NSRange(location: base, length: loaded))
        return buffer[i - base]
    }

    private mutating func matches(_ s: [unichar], _ i: Int) -> Bool {
        for k in 0..<s.count where at(i + k) != s[k] { return false }
        return !s.isEmpty
    }

    @inline(__always)
    private func kind(_ c: unichar, _ g: Grammar) -> UInt8 { c < 128 ? g.classes[Int(c)] : Grammar.word }

    @inline(__always)
    private func isWord(_ c: unichar, _ g: Grammar) -> Bool {
        let k = kind(c, g)
        return k == Grammar.word || k == Grammar.digit
    }

    /// A line ends at a LF, a CR or a CRLF.
    @inline(__always)
    private static func isBreak(_ c: unichar) -> Bool { c == 0x0A || c == 0x0D }

    private static func isLetter(_ c: unichar) -> Bool { (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A && c < 128 }

    /// `</script` or `</style`, whatever is open inside.
    private mutating func endsEmbedded(_ i: Int, _ grammar: UInt8) -> Bool {
        guard at(i + 1) == 0x2F else { return false }
        var k = i + 2
        for c in (grammar == 1 ? "script" : "style").utf16 {
            if at(k) | 0x20 != c { return false }
            k += 1
        }
        return true
    }

    // MARK: Tokens

    /// `joined`: the rest of the construct the previous token has begun.
    private mutating func emit(_ a: Int, _ b: Int, _ kind: TokenKind, joined: Bool = false) {
        guard b > from, b > a else { return }
        let a = max(a, from)
        if joined, let last = tokens.last, last.kind == kind, NSMaxRange(last.range) == a {
            tokens[tokens.count - 1].range.length = b - last.range.location
        } else {
            tokens.append(Token(range: NSRange(location: a, length: b - a), kind: kind))
        }
    }

    // MARK: Steps

    private mutating func push(_ f: LexFrame) {
        state.outer.append(state.top)
        state.top = f
    }

    private mutating func pop() { state.top = state.outer.popLast() ?? Self.initialState(grammars).top }

    private mutating func step(_ end: Int) {
        switch state.top.mode {
        case .code: code(end)
        case .string: string(end)
        case .rawString: rawString(end)
        case .lineComment: lineComment(end)
        case .blockComment: blockComment(end)
        case .markup: markup(end)
        case .tag: tag()
        }
    }

    private mutating func open(_ mode: LexFrame.Mode, rule: Int = 0, count: Int = 0, length n: Int, _ kind: TokenKind) {
        push(LexFrame(mode: mode, grammar: state.top.grammar, rule: UInt8(rule), count: Int32(count)))
        emit(position, position + n, kind)
        position += n
    }

    private mutating func code(_ end: Int) {
        let g = grammars[Int(state.top.grammar)]
        var c = at(position)
        while kind(c, g) == Grammar.blank {
            position += 1
            guard position < end else { return }
            c = at(position)
        }
        if c == 0x3C, state.top.grammar != 0, endsEmbedded(position, state.top.grammar) {
            state = Self.initialState(grammars)
            return
        }
        switch kind(c, g) {
        case Grammar.word: word(g, c)
        case Grammar.digit: number(g)
        case Grammar.special: special(g, c)
        default:
            position += 1
            state.top.flag = c == 0x29 || c == 0x5D // ) ]
        }
    }

    private mutating func word(_ g: Grammar, _ first: unichar) {
        let start = position
        if g.special == .rust, first == 0x72 || first == 0x62 || first == 0x63, rustPrefix(g) { return }
        var k = start + 1
        while k < start + Self.longestWord, isWord(at(k), g) { k += 1 }
        let n = k - start
        position = k
        state.top.flag = true
        // Plain scans need keywords only to tell a regex from a division.
        guard k > from || g.special == .javaScript, n <= g.longestKeyword, !isWord(at(start - 1), g) else { return }
        let found = withUnsafeTemporaryAllocation(of: unichar.self, capacity: n) { word in
            for i in 0..<n {
                let c = at(start + i)
                word[i] = g.ignoresCase && c >= 0x41 && c <= 0x5A ? c | 0x20 : c
            }
            return g.isKeyword(UnsafeBufferPointer(word))
        }
        guard found else { return }
        emit(start, k, .keyword)
        if g.special == .javaScript { state.top.flag = isValue(start, n) }
    }

    /// Keywords of JS after which `/` divides.
    private mutating func isValue(_ start: Int, _ n: Int) -> Bool {
        for w in Self.values where w.count == n && matches(w, start) { return true }
        return false
    }
    private static let values = ["this", "super", "null", "undefined", "true", "false"].map { Array($0.utf16) }

    private mutating func number(_ g: Grammar) {
        let start = position
        let isPart = isWord(at(start - 1), g)
        var k = start + 1
        while k < start + Self.longestWord {
            let c = at(k)
            guard isWord(c, g) || (c == 0x2E && !isPart) else { break }
            k += 1
        }
        if !isPart { emit(start, k, .number) }
        position = k
        state.top.flag = true
    }

    private mutating func special(_ g: Grammar, _ c: unichar) {
        if matches(g.commentOpen, position) { return open(.blockComment, count: 1, length: g.commentOpen.count, .comment) }
        if matches(g.lineComment, position) { return open(.lineComment, length: g.lineComment.count, .comment) }
        for (i, q) in g.quotes.enumerated() where matches(q.text, position) {
            state.top.flag = true
            return open(.string, rule: i, length: q.text.count, .string)
        }
        if g.special == .rust, c == 0x27 { return rustQuote(g) }
        if g.special == .javaScript {
            switch c {
            // Braces are counted only in `${…}`: elsewhere one typed brace would change the state of all the text below.
            case 0x7B where !state.outer.isEmpty: // {
                state.top.count += 1
            case 0x7D: // }
                if !state.outer.isEmpty {
                    if state.top.count == 0 {
                        position += 1
                        return pop()
                    }
                    state.top.count -= 1
                }
                position += 1
                state.top.flag = true
                return
            case 0x2B, 0x2D: // x++ is still a value
                if at(position + 1) == c {
                    position += 2
                    return
                }
            case 0x2F:
                // Not in the closing tags of JSX.
                if !state.top.flag, at(position - 1) != 0x3C, let stop = regexEnd(g) {
                    emit(position, stop, .string)
                    position = stop
                    state.top.flag = true
                    return
                }
            default: break
            }
        }
        position += 1
        state.top.flag = false
    }

    /// End of the regex literal that starts here with its flags; nil when it does not close on this line.
    private mutating func regexEnd(_ g: Grammar) -> Int? {
        var k = position + 1, inClass = false
        let last = position + Self.longestRegex
        while k < last {
            let c = at(k)
            if Self.isBreak(c) || k >= length { return nil }
            if c == 0x3C, state.top.grammar != 0, endsEmbedded(k, state.top.grammar) { return nil }
            if c == 0x5C { k += Self.isBreak(at(k + 1)) ? 1 : 2; continue }
            if c == 0x5B { inClass = true } else if c == 0x5D { inClass = false }
            k += 1
            if c == 0x2F, !inClass {
                while k < last, isWord(at(k), g) { k += 1 }
                return k
            }
        }
        return nil
    }

    /// `r"…"`, `r#"…"#` and the same with `b` or `c` before.
    private mutating func rustPrefix(_ g: Grammar) -> Bool {
        guard !isWord(at(position - 1), g) else { return false }
        var k = position
        if at(k) != 0x72 { k += 1 }
        guard at(k) == 0x72 else { return false }
        k += 1
        let hashes = k
        while at(k) == 0x23, k - hashes < 255 { k += 1 }
        guard at(k) == 0x22 else { return false }
        open(.rawString, count: k - hashes, length: k + 1 - position, .string)
        return true
    }

    /// A character (`'a'`, `'\n'`, `'"'`) or a lifetime.
    private mutating func rustQuote(_ g: Grammar) {
        let c = at(position + 1)
        var stop = 0
        if c == 0x5C { // the longest is '\u{10FFFF}'
            let extra = escapeLength(position + 1) - 2
            var k = position + 3 + extra
            while k < position + 14 + extra, at(k) != 0x27, !Self.isBreak(at(k)) { k += 1 }
            if at(k) == 0x27 { stop = k + 1 }
        } else if c != 0x27, !Self.isBreak(c) {
            let k = position + (c & 0xFC00 == 0xD800 ? 3 : 2)
            if at(k) == 0x27 { stop = k + 1 }
        }
        if stop > 0 {
            emit(position, stop, .string)
            position = stop
        } else {
            position += 1
            var k = position
            while k < position + Self.longestWord, isWord(at(k), g) { k += 1 }
            position = k
        }
    }

    /// Length of the `\` at `i` with what it takes: the next character, or both characters of a CRLF.
    private mutating func escapeLength(_ i: Int) -> Int { at(i + 1) == 0x0D && at(i + 2) == 0x0A ? 3 : 2 }

    private mutating func string(_ end: Int) {
        let f = state.top, g = grammars[Int(f.grammar)]
        let quote = g.quotes[Int(f.rule)].text, rule = g.quotes[Int(f.rule)].rule
        let start = position
        var k = start
        while k < end {
            let c = at(k)
            if c == quote[0], matches(quote, k) {
                k += quote.count
                emit(start, k, .string, joined: true)
                position = k
                pop()
                if state.top.mode == .tag { state.top.flag = false }
                return
            }
            if c == 0x5C, rule.escapes { k = min(length, k + escapeLength(k)); continue }
            if Self.isBreak(c), !rule.multiline {
                emit(start, k, .string, joined: true)
                position = k
                return pop()
            }
            if c == 0x24, rule.interpolates, state.outer.count < Self.deepest, at(k + 1) == 0x7B {
                emit(start, k, .string, joined: true)
                position = k + 2
                return push(LexFrame(mode: .code, grammar: f.grammar))
            }
            if c == 0x3C, f.grammar != 0, endsEmbedded(k, f.grammar) {
                emit(start, k, .string, joined: true)
                position = k
                state = Self.initialState(grammars)
                return
            }
            k += 1
        }
        emit(start, k, .string, joined: true)
        position = k
    }

    private mutating func rawString(_ end: Int) {
        let start = position, hashes = Int(state.top.count)
        var k = start
        while k < end {
            k += 1
            guard at(k - 1) == 0x22 else { continue }
            var n = 0
            while n < hashes, at(k + n) == 0x23 { n += 1 }
            if n == hashes {
                k += n
                pop()
                break
            }
        }
        emit(start, k, .string, joined: true)
        position = k
    }

    private mutating func lineComment(_ end: Int) {
        let start = position, grammar = state.top.grammar
        var k = start
        while k < end {
            let c = at(k)
            if Self.isBreak(c) { pop(); break }
            if c == 0x3C, grammar != 0, endsEmbedded(k, grammar) {
                state = Self.initialState(grammars)
                break
            }
            k += 1
        }
        emit(start, k, .comment, joined: true)
        position = k
    }

    private mutating func blockComment(_ end: Int) {
        let start = position, grammar = state.top.grammar, g = grammars[Int(grammar)]
        var k = start
        while k < end {
            let c = at(k)
            if c == g.commentClose[0], matches(g.commentClose, k) {
                k += g.commentClose.count
                state.top.count -= 1
                if state.top.count > 0 { continue }
                pop()
                break
            }
            if g.nested, c == g.commentOpen[0], matches(g.commentOpen, k) {
                k += g.commentOpen.count
                state.top.count += 1
                continue
            }
            if c == 0x3C, grammar != 0, endsEmbedded(k, grammar) {
                state = Self.initialState(grammars)
                break
            }
            k += 1
        }
        emit(start, k, .comment, joined: true)
        position = k
    }

    // MARK: HTML

    private mutating func markup(_ end: Int) {
        while position < end {
            guard at(position) == 0x3C else { position += 1; continue }
            if matches(grammars[0].commentOpen, position) {
                return open(.blockComment, count: 1, length: grammars[0].commentOpen.count, .comment)
            }
            var k = position + 1
            let mark = at(k)
            if mark == 0x2F || mark == 0x21 || mark == 0x3F { k += 1 } // </ <! <?
            guard Self.isLetter(at(k)) else { position += 1; continue }
            let name = k
            while k < name + Self.longestWord, isNamePart(at(k)) { k += 1 }
            var next: UInt8 = 0
            if name == position + 1 {
                if k - name == 6, equalsIgnoringCase("script", name) { next = 1 }
                if k - name == 5, equalsIgnoringCase("style", name) { next = 2 }
            }
            emit(position, k, .tag)
            position = k
            state.top = LexFrame(mode: .tag, rule: next)
            return
        }
    }

    private mutating func equalsIgnoringCase(_ s: String, _ i: Int) -> Bool {
        var k = i
        for c in s.utf16 {
            if at(k) | 0x20 != c { return false }
            k += 1
        }
        return true
    }

    /// Everything up to a blank or a character that means something in a tag.
    private func isNamePart(_ c: unichar) -> Bool {
        c > 0x20 && c != 0x3E && c != 0x2F && c != 0x3D && c != 0x22 && c != 0x27 && c != 0x3C
    }

    private mutating func tag() {
        let c = at(position)
        switch c {
        case 0x3E: // >
            emit(position, position + 1, .tag)
            position += 1
            state.top = state.top.rule == 0 ? Self.initialState(grammars).top : LexFrame(grammar: state.top.rule)
        case 0x3C: // the tag was not closed
            state.top = Self.initialState(grammars).top
        case 0x3D:
            position += 1
            state.top.flag = true
        case 0x22, 0x27:
            open(.string, rule: c == 0x22 ? 0 : 1, length: 1, .string)
        case 0x2F where !state.top.flag:
            emit(position, position + 1, .tag)
            position += 1
        case 0...0x20:
            position += 1
        default:
            let start = position, isValue = state.top.flag
            var k = start + 1
            while k < start + Self.longestWord, isValue ? at(k) > 0x20 && at(k) != 0x3E : isNamePart(at(k)) { k += 1 }
            emit(start, k, isValue ? .string : .attribute)
            position = k
            state.top.flag = false
        }
    }
}
