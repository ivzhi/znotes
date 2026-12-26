import Foundation

/// Repairs text that was decoded with the wrong encoding («РџСЂРёРІРµС‚» → «Привет»):
/// text → bytes as it was read → text as it really was.
public enum MojibakeRepair {
    public struct Result: Equatable, Sendable {
        public var text: String
        /// Characters that could not be restored: outside the "read as" table, `U+FFFD`, invalid UTF-8 or UTF-16.
        public var unrecoverable: Int
    }

    public struct Pair: Equatable, Sendable {
        public var readAs: TextEncoding
        public var actual: TextEncoding

        public init(readAs: TextEncoding, actual: TextEncoding) {
            self.readAs = readAs
            self.actual = actual
        }
    }

    /// Throws `CancellationError` when the surrounding task is cancelled.
    public static func repair(_ text: String, readAs: TextEncoding, actual: TextEncoding) throws -> Result {
        let table = SingleByteTable.table(for: readAs)
        var output = ""
        var unrecoverable = 0
        var bytes = [UInt8]()
        func flush() {
            guard !bytes.isEmpty else { return }
            let part = decode(bytes, as: actual)
            output += part.text
            unrecoverable += part.unrecoverable
            bytes.removeAll(keepingCapacity: true)
        }
        var count = 0
        for scalar in text.unicodeScalars {
            count += 1
            if count % 16384 == 0 { try Task.checkCancellation() }
            if let table {
                guard let byte = table.byte(for: scalar) else {
                    flush()
                    output.unicodeScalars.append("\u{FFFD}")
                    unrecoverable += 1
                    continue
                }
                bytes.append(byte)
            } else if scalar == "\u{FFFD}" {
                // Already lost when the text was read: its bytes cannot be restored.
                flush()
                output.unicodeScalars.append("\u{FFFD}")
                unrecoverable += 1
            } else {
                bytes.append(contentsOf: bytesOf(scalar, as: readAs))
            }
        }
        flush()
        return Result(text: output, unrecoverable: unrecoverable)
    }

    private static func bytesOf(_ scalar: Unicode.Scalar, as encoding: TextEncoding) -> [UInt8] {
        switch encoding {
        case .utf16LE: return scalar.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        case .utf16BE: return scalar.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        default: return Array(String(scalar).utf8)
        }
    }

    private static func decode(_ bytes: [UInt8], as encoding: TextEncoding) -> Result {
        if let table = SingleByteTable.table(for: encoding) { return Result(text: table.decode(bytes), unrecoverable: 0) }
        var text: String
        switch encoding {
        case .utf16LE, .utf16BE:
            var units = [UInt16]()
            var index = 0
            while index + 1 < bytes.count {
                let pair = (bytes[index], bytes[index + 1])
                units.append(encoding == .utf16LE ? UInt16(pair.1) << 8 | UInt16(pair.0) : UInt16(pair.0) << 8 | UInt16(pair.1))
                index += 2
            }
            text = String(decoding: units, as: UTF16.self)
            if index < bytes.count { text += "\u{FFFD}" }
        default:
            text = String(decoding: bytes, as: UTF8.self)
        }
        let lost = text.unicodeScalars.reduce(0) { $0 + ($1 == "\u{FFFD}" ? 1 : 0) }
        return Result(text: text, unrecoverable: lost)
    }

    private static let readCandidates: [TextEncoding] = [.windows1251, .cp866, .koi8r, .windows1252, .iso88591, .macCyrillic]
    private static let actualCandidates: [TextEncoding] = [.utf8, .windows1251, .cp866, .koi8r, .macCyrillic, .iso88595]

    /// The most likely pair for the text, `nil` when the text looks fine as it is.
    public static func suggest(for text: String) -> Pair? {
        let sample = String(text.prefix(20_000))
        if looksLikeUppercaseRussian(sample) { return nil }
        let baseline = TextCodec.russianScore(sample)
        var best: (pair: Pair, score: Int)?
        for read in readCandidates {
            for actual in actualCandidates where actual != read {
                guard let result = try? repair(sample, readAs: read, actual: actual), !mixesScripts(result.text) else {
                    continue
                }
                let score = score(of: result, as: actual)
                if score > (best?.score ?? baseline + 3) { best = (Pair(readAs: read, actual: actual), score) }
            }
        }
        return best?.pair
    }

    private static func score(of result: Result, as actual: TextEncoding) -> Int {
        var capitals = 0, controls = 0
        for scalar in result.text.unicodeScalars {
            switch scalar.value {
            case 0x0410...0x042F, 0x0401: capitals += 1
            case 0x80...0x9F: controls += 1
            default: break
            }
        }
        // Bytes that happen to be valid UTF-8 and give Russian letters are not a coincidence, so there capitals count too.
        // In the 8-bit encodings any bytes give letters. Control characters are what a wrong table makes of UTF-8.
        return TextCodec.russianScore(result.text) + (actual == .utf8 ? 3 * capitals : 0) - 10 * (result.unrecoverable + controls)
    }

    /// Capitals score nothing in `russianScore`, so any lowercase reading would beat a normal «ПРИВЕТ МИР».
    /// Text without lowercase letters whose words have vowels is left alone.
    private static func looksLikeUppercaseRussian(_ text: String) -> Bool {
        if text.contains(where: \.isLowercase) { return false }
        let vowels = Set("АЕЁИОУЫЭЮЯ")
        var words = 0, withVowel = 0, letters = 0, vowelCount = 0
        for word in text.split(whereSeparator: { !$0.isLetter }) where word.count > 2 {
            words += 1
            letters += word.count
            let found = word.filter(vowels.contains).count
            vowelCount += found
            if found > 0 { withVowel += 1 }
        }
        return words > 0 && withVowel * 10 >= words * 9 && vowelCount * 10 >= letters * 3
    }

    /// «Grьяe» is not a repair: more than one word in ten with both Latin and Cyrillic letters.
    private static func mixesScripts(_ text: String) -> Bool {
        var cyrillicWords = 0, mixed = 0
        for word in text.split(whereSeparator: { !$0.isLetter }) {
            var latin = false, cyrillic = false
            for scalar in word.unicodeScalars {
                if (0x0400...0x04FF).contains(scalar.value) {
                    cyrillic = true
                } else if scalar.properties.isAlphabetic && scalar.value < 0x0250 {
                    latin = true
                }
            }
            if cyrillic { cyrillicWords += 1 }
            if cyrillic && latin { mixed += 1 }
        }
        return mixed * 10 > cyrillicWords
    }
}
