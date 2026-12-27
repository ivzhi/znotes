import Foundation

/// The words autocomplete offers: those of the text and the keywords of its language that begin with what is typed,
/// whatever the case.
public struct WordCollector: Sendable {
    /// A longer text is read only so far around the caret.
    public static let wholeText = 1_000_000, reach = 512_000
    /// Shorter words of the text are not offered.
    public static let shortestWord = 3
    /// Longer runs of word characters (encoded data) are not words.
    public static let longestWord = 256

    public let language: SyntaxLanguage?
    /// Letters and digits of the basic plane, one bit per character.
    private static let alphanumerics = [UInt8](CharacterSet.alphanumerics.bitmapRepresentation.prefix(8_192))
    /// Characters of names besides letters, digits and `_`.
    private let extra: unichar

    public init(language: SyntaxLanguage?) {
        self.language = language
        switch language?.id {
        case "javascript", "typescript": extra = 0x24 // $
        case "c": extra = 0x40 // @interface
        default: extra = 0x5F
        }
    }

    public func isWordCharacter(_ c: unichar) -> Bool {
        if c < 128 {
            return (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A || c >= 0x30 && c <= 0x39 || c == 0x5F || c == extra
        }
        // Halves of the characters beyond the basic plane stay together with their word.
        if c >= 0xD800, c < 0xE000 { return true }
        return Self.alphanumerics[Int(c >> 3)] & (1 << (c & 7)) != 0
    }

    /// The part of a word right before `caret`; empty when there is none, nil when it is too long to be a word.
    public func prefix(in text: NSString, caret: Int) -> NSRange? {
        var start = caret
        while start > 0, isWordCharacter(text.character(at: start - 1)) {
            start -= 1
            if caret - start > Self.longestWord { return nil }
        }
        return NSRange(location: start, length: caret - start)
    }

    /// Words that begin with `prefix` (a range of `text`): those of the text, the nearest to it first, without the one
    /// being typed, then the keywords. `matches` chooses among them while more is typed.
    public func candidates(in text: NSString, prefix: NSRange) -> [Candidate] {
        let typed = text.substring(with: prefix).lowercased()
        let caret = NSMaxRange(prefix)
        var low = 0, high = text.length
        if text.length > Self.wholeText {
            low = max(0, caret - Self.reach)
            high = min(text.length, caret + Self.reach)
        }
        var units = [unichar](repeating: 0, count: high - low)
        if !units.isEmpty { text.getCharacters(&units, range: NSRange(location: low, length: units.count)) }

        /// The least distance to the word being typed, and the first place with it.
        typealias Place = (distance: Int, at: Int)
        var found: [String: (place: Place, spelled: String)] = [:]
        // A word cut by an end of the part read is not one of the text.
        let cutBefore = low > 0 && isWordCharacter(text.character(at: low - 1))
        let cutAfter = high < text.length && isWordCharacter(text.character(at: high))
        let typedUnits = Array(typed.utf16)
        units.withUnsafeBufferPointer { units in
            // The same word comes thousands of times in a long text: a string is made of it once, not every time.
            var places: [Spelling: Place] = [:]
            var i = 0
            let n = units.count
            while i < n {
                guard isWordCharacter(units[i]) else { i += 1; continue }
                var k = i + 1
                while k < n, isWordCharacter(units[k]) { k += 1 }
                defer { i = k }
                let length = k - i, at = low + i
                guard length >= Self.shortestWord, length <= Self.longestWord, length >= prefix.length,
                      !(i == 0 && cutBefore), !(k == n && cutAfter),
                      // Numbers are not words.
                      !(units[i] >= 0x30 && units[i] <= 0x39),
                      at >= caret || at + length <= prefix.location else { continue }
                // Most words fail here.
                if !Self.mayBegin(units, at: i, length: length, with: typedUnits) { continue }
                let spelling = Spelling(units: UnsafeBufferPointer(rebasing: units[i..<k]))
                let distance = abs(at - prefix.location)
                if let known = places[spelling], known.distance <= distance { continue }
                places[spelling] = (distance, at)
            }
            for (spelling, place) in places {
                let word = String(decoding: spelling.units, as: UTF16.self)
                guard word.lowercased().hasPrefix(typed) else { continue }
                // Two spellings in units may be one string: composed and decomposed letters.
                // The nearest is offered: the order of `places` is not the same every time.
                if let known = found[word], (known.place.distance, known.place.at) <= (place.distance, place.at) { continue }
                found[word] = (place, word)
            }
        }
        var words = found.values.sorted { ($0.place.distance, $0.place.at) < ($1.place.distance, $1.place.at) }.map(\.spelled)
        var keywords: [String] = []
        if let language {
            if language.ignoresCase {
                // A keyword of the text is offered as a keyword, in the case of what is typed.
                words.removeAll { language.keywords.contains($0.lowercased()) }
                keywords = language.keywords.filter { $0.hasPrefix(typed) }.sorted()
            } else {
                keywords = language.keywords.filter { $0.lowercased().hasPrefix(typed) && found[$0] == nil }.sorted()
            }
        }
        return words.map { Candidate(word: $0, isKeyword: false) } + keywords.map { Candidate(word: $0, isKeyword: true) }
    }

    /// False when the word at `start` cannot begin with `typed` (lowercased), seen from the units alone. Only ASCII
    /// is compared: from the first other letter on, the string made of the word decides.
    private static func mayBegin(_ units: UnsafeBufferPointer<unichar>, at start: Int, length: Int, with typed: [unichar]) -> Bool {
        for j in 0..<min(length, typed.count) {
            let c = units[start + j]
            if c >= 128 || typed[j] >= 128 { return true }
            if (c >= 0x41 && c <= 0x5A ? c | 0x20 : c) != typed[j] { return false }
        }
        return true
    }

    /// A word as it stands in the text read, not copied.
    private struct Spelling: Hashable {
        let units: UnsafeBufferPointer<unichar>

        static func == (a: Spelling, b: Spelling) -> Bool { a.units.elementsEqual(b.units) }

        func hash(into hasher: inout Hasher) { hasher.combine(bytes: UnsafeRawBufferPointer(units)) }
    }

    /// What to offer for `typed`, which begins like the prefix the candidates were collected for. What is typed already
    /// is not offered. Keywords of a language without case (SQL) take the case of what is typed.
    public func matches(_ candidates: [Candidate], typed: String) -> [String] {
        let lower = typed.lowercased()
        let ignoresCase = language?.ignoresCase == true
        let upper = typed.contains(where: \.isUppercase) && !typed.contains(where: \.isLowercase)
        return candidates.compactMap { candidate in
            guard candidate.word.lowercased().hasPrefix(lower) else { return nil }
            guard candidate.isKeyword, ignoresCase else { return candidate.word == typed ? nil : candidate.word }
            if candidate.word == lower { return nil }
            return upper ? candidate.word.uppercased() : candidate.word
        }
    }

    public struct Candidate: Equatable, Sendable {
        public var word: String
        public var isKeyword: Bool
    }
}
