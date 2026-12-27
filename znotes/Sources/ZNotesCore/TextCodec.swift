import Foundation

/// Text encodings supported by znotes.
public enum TextEncoding: String, Codable, CaseIterable, Sendable {
    case utf8
    case utf16LE
    case utf16BE
    case windows1251
    case koi8r
    case cp866
    case macCyrillic
    case iso88595
    case windows1252
    case iso88591

    public var stringEncoding: String.Encoding {
        switch self {
        case .utf8: return .utf8
        case .utf16LE: return .utf16LittleEndian
        case .utf16BE: return .utf16BigEndian
        case .windows1251: return .windowsCP1251
        case .koi8r:
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.KOI8_R.rawValue)))
        case .cp866: return Self.cfEncoding(.dosRussian)
        case .macCyrillic: return Self.cfEncoding(.macCyrillic)
        case .iso88595: return Self.cfEncoding(.isoLatinCyrillic)
        case .windows1252: return .windowsCP1252
        case .iso88591: return .isoLatin1
        }
    }

    private static func cfEncoding(_ encoding: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
    }

    /// 8-bit encodings: one byte per character, no byte order mark.
    public var isSingleByte: Bool {
        switch self {
        case .utf8, .utf16LE, .utf16BE: return false
        default: return true
        }
    }

    /// Encodings added after Windows-1251 and KOI8-R: decoded through `SingleByteTable`, never auto-detected.
    var usesTable: Bool {
        switch self {
        case .cp866, .macCyrillic, .iso88595, .windows1252, .iso88591: return true
        default: return false
        }
    }

    public var displayName: String {
        switch self {
        case .utf8: return "UTF-8"
        case .utf16LE: return "UTF-16 LE"
        case .utf16BE: return "UTF-16 BE"
        case .windows1251: return "Windows-1251"
        case .koi8r: return "KOI8-R"
        case .cp866: return "CP866"
        case .macCyrillic: return "Mac Cyrillic"
        case .iso88595: return "ISO-8859-5"
        case .windows1252: return "Windows-1252"
        case .iso88591: return "ISO-8859-1"
        }
    }

    /// Byte order mark for encodings that have one.
    public var bom: [UInt8]? {
        switch self {
        case .utf8: return [0xEF, 0xBB, 0xBF]
        case .utf16LE: return [0xFF, 0xFE]
        case .utf16BE: return [0xFE, 0xFF]
        default: return nil
        }
    }
}

public enum LineEnding: String, Codable, CaseIterable, Sendable {
    case lf, crlf, cr

    public var sequence: String {
        switch self {
        case .lf: return "\n"
        case .crlf: return "\r\n"
        case .cr: return "\r"
        }
    }

    public var displayName: String {
        switch self {
        case .lf: return "LF"
        case .crlf: return "CRLF"
        case .cr: return "CR"
        }
    }
}

/// File contents decoded for editing. `text` uses LF unless it was decoded with `preservingLineEndings`.
public struct DecodedText: Equatable, Sendable {
    public var text: String
    public var encoding: TextEncoding
    public var hasBOM: Bool
    public var lineEnding: LineEnding
    /// The file mixed several line ending styles; saving LF-normalized text turns them all into `lineEnding`.
    public var mixedLineEndings: Bool

    public init(text: String, encoding: TextEncoding, hasBOM: Bool, lineEnding: LineEnding, mixedLineEndings: Bool = false) {
        self.text = text
        self.encoding = encoding
        self.hasBOM = hasBOM
        self.lineEnding = lineEnding
        self.mixedLineEndings = mixedLineEndings
    }
}

public enum TextCodecError: Error, Equatable, LocalizedError {
    case cannotDecode(TextEncoding)
    case cannotEncode(TextEncoding)

    public var errorDescription: String? {
        switch self {
        case .cannotDecode(let e): return L("Не удалось прочитать файл в кодировке \(e.displayName)", "The file cannot be read as \(e.displayName)")
        case .cannotEncode(let e): return L("Текст содержит символы, которых нет в кодировке \(e.displayName)",
                                           "The text contains characters that \(e.displayName) cannot represent")
        }
    }
}

public enum TextCodec {
    // MARK: Decoding

    /// Decodes file bytes. With `forced == nil` the encoding is detected automatically.
    /// With `preservingLineEndings` every LF, CR and CRLF of the file stays in the text as it is.
    public static func decode(_ data: Data, forced: TextEncoding? = nil, defaultEncoding: TextEncoding = .utf8,
                              defaultLineEnding: LineEnding = .lf,
                              preservingLineEndings: Bool = false) throws -> DecodedText {
        let bytes = [UInt8](data)
        let encoding: TextEncoding
        var bomLength = 0
        if let forced {
            encoding = forced
            if let bom = forced.bom, bytes.starts(with: bom) { bomLength = bom.count }
        } else {
            (encoding, bomLength) = detectEncoding(bytes, defaultEncoding: defaultEncoding)
        }
        let payload = data.subdata(in: data.startIndex.advanced(by: bomLength)..<data.endIndex)
        guard let raw = decodePayload(payload, as: encoding) else {
            throw TextCodecError.cannotDecode(encoding)
        }
        let (ending, mixed) = detectLineEnding(raw) ?? (defaultLineEnding, false)
        return DecodedText(text: preservingLineEndings ? raw : normalizeLineEndings(raw), encoding: encoding, hasBOM: bomLength > 0,
                           lineEnding: ending, mixedLineEndings: mixed)
    }

    /// The encodings `decode` can read these bytes in. The 8-bit ones read any.
    public static func encodings(thatRead data: Data) -> [TextEncoding] {
        TextEncoding.allCases.filter { $0.isSingleByte || (try? decode(data, forced: $0, preservingLineEndings: true)) != nil }
    }

    // Foundation rejects undefined Windows-1251 byte 0x98. Reserve U+0098 for a lossless round trip.
    private static func decodePayload(_ data: Data, as encoding: TextEncoding) -> String? {
        if encoding.usesTable, let table = SingleByteTable.table(for: encoding) { return table.decode(data) }
        // Foundation silently drops the odd last byte, so saving the file would lose it.
        if (encoding == .utf16LE || encoding == .utf16BE) && data.count % 2 != 0 { return nil }
        guard encoding == .windows1251, data.contains(0x98) else {
            return String(data: data, encoding: encoding.stringEncoding)
        }
        var result = ""
        var start = data.startIndex
        for index in data.indices where data[index] == 0x98 {
            guard let part = String(data: data[start..<index], encoding: .windowsCP1251) else { return nil }
            result += part
            result.append("\u{0098}")
            start = index + 1
        }
        guard let tail = String(data: data[start...], encoding: .windowsCP1251) else { return nil }
        result += tail
        return result
    }

    /// Detects encoding and BOM length. Order: BOM → UTF-16 without BOM → valid UTF-8 → Cyrillic 8-bit.
    public static func detectEncoding(_ bytes: [UInt8], defaultEncoding: TextEncoding = .utf8) -> (TextEncoding, Int) {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return (.utf8, 3) }
        if bytes.starts(with: [0xFF, 0xFE]) { return (.utf16LE, 2) }
        if bytes.starts(with: [0xFE, 0xFF]) { return (.utf16BE, 2) }
        if bytes.isEmpty { return (defaultEncoding, 0) }
        if let utf16 = guessUTF16WithoutBOM(bytes) { return (utf16, 0) }
        if let text = String(bytes: bytes, encoding: .utf8) {
            // Pure ASCII is valid in every supported 8-bit encoding; prefer the configured default. Only in ASCII does
            // every byte make its own UTF-16 unit; the counting is in the standard library, fast in a debug build too.
            if text.utf16.count == bytes.count, defaultEncoding != .utf16LE, defaultEncoding != .utf16BE {
                return (defaultEncoding, 0)
            }
            return (.utf8, 0)
        }
        return (guessCyrillic8Bit(bytes), 0)
    }

    /// UTF-16 without BOM: the high byte of each code unit is almost always 0x00 (Latin) or 0x04 (Cyrillic).
    static func guessUTF16WithoutBOM(_ bytes: [UInt8]) -> TextEncoding? {
        guard bytes.count >= 4, bytes.count % 2 == 0 else { return nil }
        let sample = bytes.prefix(8192)
        var highEven = 0, highOdd = 0, zeros = 0
        for (i, b) in sample.enumerated() where b == 0x00 || b == 0x04 {
            if b == 0 { zeros += 1 }
            if i % 2 == 0 { highEven += 1 } else { highOdd += 1 }
        }
        let pairs = sample.count / 2
        // Valid UTF-8 / 8-bit text practically never contains NUL; require some to avoid false positives on 0x04.
        guard zeros > 0 || highOdd == pairs || highEven == pairs else { return nil }
        let candidate: TextEncoding
        if highOdd * 10 >= pairs * 6, highEven * 10 < pairs * 3 { candidate = .utf16LE }
        else if highEven * 10 >= pairs * 6, highOdd * 10 < pairs * 3 { candidate = .utf16BE }
        else { return nil }
        return String(data: Data(sample), encoding: candidate.stringEncoding) != nil ? candidate : nil
    }

    /// Chooses between Windows-1251 and KOI8-R by how "Russian-like" each decoding looks.
    static func guessCyrillic8Bit(_ bytes: [UInt8]) -> TextEncoding {
        let sample = Data(bytes.prefix(65536))
        let s1251 = decodePayload(sample, as: .windows1251)
        let sKoi = String(data: sample, encoding: TextEncoding.koi8r.stringEncoding)
        switch (s1251, sKoi) {
        case (nil, nil): return .windows1251
        case (nil, _): return .koi8r
        case (_, nil): return .windows1251
        case let (a?, b?): return russianScore(b) > russianScore(a) ? .koi8r : .windows1251
        }
    }

    static func russianScore(_ s: String) -> Int {
        let frequent: Set<Character> = Set("оеаинтсрвл")
        var score = 0
        var previousWasLowerCyrillic = false
        for ch in s {
            let isLower = ("а"..."я").contains(ch) || ch == "ё"
            let isUpper = ("А"..."Я").contains(ch) || ch == "Ё"
            if isLower {
                score += frequent.contains(ch) ? 2 : 1
            } else if isUpper, previousWasLowerCyrillic {
                score -= 3 // capital letters rarely follow lowercase letters inside a word
            } else if !isUpper, let scalar = ch.unicodeScalars.first, scalar.value >= 0x80,
                      !(0x0400...0x04FF).contains(scalar.value) {
                score -= 1 // box drawing and other non-letters suggest the wrong code page
            }
            previousWasLowerCyrillic = isLower
        }
        return score
    }

    /// Returns the dominant line ending and whether several kinds are present. `nil` when there are no line breaks.
    public static func detectLineEnding(_ s: String) -> (LineEnding, Bool)? {
        var lf = 0, crlf = 0, cr = 0
        var prevCR = false
        var text = s
        text.withUTF8 { bytes in
            var i = 0 // not `for`: see `LineIndex.scanBreaks`
            while i < bytes.count {
                let u = bytes[i]
                i += 1
                if u > 0x0D {
                    prevCR = false
                } else if u == 0x0A {
                    if prevCR { crlf += 1; cr -= 1 } else { lf += 1 }
                    prevCR = false
                } else if u == 0x0D {
                    cr += 1
                    prevCR = true
                } else {
                    prevCR = false
                }
            }
        }
        let kinds = [lf, crlf, cr].filter { $0 > 0 }.count
        if kinds == 0 { return nil }
        let ending: LineEnding
        if crlf >= lf && crlf >= cr { ending = .crlf } else if lf >= cr { ending = .lf } else { ending = .cr }
        return (ending, kinds > 1)
    }

    public static func normalizeLineEndings(_ s: String) -> String {
        guard s.utf8.contains(0x0D) else { return s }
        return s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    // MARK: Line endings

    /// Turns every LF, CR and CRLF of `text` into `ending`. Returns nil if `isCancelled` said so before the end;
    /// it is asked before every `conversionStep` bytes and once after the last of them.
    public static func convertLineEndings(_ text: String, to ending: LineEnding,
                                          isCancelled: () -> Bool = { false }) -> String? {
        var source = text
        return source.withUTF8 { bytes -> String? in
            let replacement = Array(ending.sequence.utf8)
            var result: [UInt8] = []
            result.reserveCapacity(bytes.count)
            var i = 0, copied = 0
            while i < bytes.count {
                if isCancelled() { return nil }
                let stop = min(bytes.count, i + conversionStep)
                while i < stop {
                    let byte = bytes[i]
                    if byte != 0x0A && byte != 0x0D {
                        i += 1
                        continue
                    }
                    result.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[copied..<i]))
                    result.append(contentsOf: replacement)
                    i += byte == 0x0D && i + 1 < bytes.count && bytes[i + 1] == 0x0A ? 2 : 1
                    copied = i
                }
            }
            result.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[copied...]))
            if isCancelled() { return nil }
            return String(decoding: result, as: UTF8.self)
        }
    }

    static let conversionStep = 64 * 1024

    /// Turns every lone LF into `ending`; CR and CRLF stay. For text of a plugin, where a LF means "a new line".
    public static func convertLoneFeeds(_ text: String, to ending: LineEnding) -> String {
        guard ending != .lf, text.utf8.contains(0x0A) else { return text }
        let replacement = Array(ending.sequence.utf8)
        var result: [UInt8] = []
        result.reserveCapacity(text.utf8.count)
        var afterCR = false
        for byte in text.utf8 {
            if byte == 0x0A, !afterCR { result.append(contentsOf: replacement) } else { result.append(byte) }
            afterCR = byte == 0x0D
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// `text.contains("\n")` does not see a CRLF, which is one `Character`, nor a CR.
    public static func hasLineBreak(_ text: String) -> Bool { text.utf8.contains { $0 == 0x0A || $0 == 0x0D } }

    /// The lines of `text` without their breaks.
    public static func lines(of text: String) -> [String] { normalizeLineEndings(text).components(separatedBy: "\n") }

    /// Where a selection made in the LF-normalized form of `text` is in `text` itself: there a CRLF takes two
    /// UTF-16 units instead of one. `selection` is `[location, length]`; anything else is returned as it is.
    public static func selection(_ selection: [Int], fromLFTo text: String) -> [Int] {
        guard selection.count == 2, selection[0] >= 0, selection[1] >= 0, text.utf8.contains(0x0D) else { return selection }
        // Positions past the end of the text stay past it by the same amount.
        let start = min(selection[0], Int.max / 4)
        let end = start + min(selection[1], Int.max / 4)
        var startShift: Int?
        var offset = 0, pairs = 0
        var afterCR = false
        for unit in text.utf16 {
            if afterCR && unit == 0x0A {
                // The LF of a pair has no place of its own in the normalized text.
                pairs += 1
                afterCR = false
                continue
            }
            if offset == start { startShift = pairs }
            if offset == end { break }
            offset += 1
            afterCR = unit == 0x0D
        }
        let newStart = start + (startShift ?? pairs)
        return [newStart, end + pairs - newStart]
    }

    // MARK: Encoding

    /// Encodes text into file bytes. LF-normalized text gets `lineEnding`; with `preservingLineEndings`
    /// the breaks of the text are written as they are and `lineEnding` is not used.
    public static func encode(_ text: String, encoding: TextEncoding, hasBOM: Bool, lineEnding: LineEnding,
                              preservingLineEndings: Bool = false) throws -> Data {
        let withEndings: String
        if preservingLineEndings {
            withEndings = text
        } else {
            let normalized = normalizeLineEndings(text)
            withEndings = lineEnding == .lf ? normalized : normalized.replacingOccurrences(of: "\n", with: lineEnding.sequence)
        }
        guard let body = encodePayload(withEndings, as: encoding) else {
            throw TextCodecError.cannotEncode(encoding)
        }
        var data = Data()
        if hasBOM, let bom = encoding.bom { data.append(contentsOf: bom) }
        data.append(body)
        return data
    }

    private static func encodePayload(_ text: String, as encoding: TextEncoding) -> Data? {
        if encoding.usesTable, let table = SingleByteTable.table(for: encoding) { return table.encode(text) }
        guard encoding == .windows1251, text.unicodeScalars.contains("\u{0098}") else {
            return text.data(using: encoding.stringEncoding, allowLossyConversion: false)
        }
        var result = Data()
        var start = text.startIndex
        for index in text.indices where text[index] == "\u{0098}" {
            guard let part = text[start..<index].data(using: .windowsCP1251) else { return nil }
            result.append(part)
            result.append(0x98)
            start = text.index(after: index)
        }
        guard let tail = text[start...].data(using: .windowsCP1251) else { return nil }
        result.append(tail)
        return result
    }

    public static func canEncode(_ text: String, as encoding: TextEncoding) -> Bool {
        switch encoding {
        case .utf8, .utf16LE, .utf16BE: return true
        default: return encodePayload(text, as: encoding) != nil
        }
    }

    /// The first character `encoding` cannot store, with its place in the text.
    public static func firstUnencodable(in text: String, as encoding: TextEncoding) -> UnencodableCharacter? {
        guard let table = SingleByteTable.table(for: encoding) else { return nil }
        var line = 1, column = 1, offset = 0
        var afterCR = false
        for character in text {
            // Foundation may store a character the table lacks scalar by scalar (decomposed «й» in Windows-1251).
            let fits = character.unicodeScalars.allSatisfy { table.byte(for: $0) != nil }
                || canEncode(String(character), as: encoding)
            for scalar in character.unicodeScalars {
                if !fits && table.byte(for: scalar) == nil {
                    return UnencodableCharacter(scalar: scalar, line: line, column: column, utf16Offset: offset)
                }
                // A LF, a CR or a CRLF ends a line.
                if scalar == "\n" || scalar == "\r" {
                    if !(afterCR && scalar == "\n") { line += 1 }
                    column = 1
                } else {
                    column += scalar.utf16.count
                }
                afterCR = scalar == "\r"
                offset += scalar.utf16.count
            }
        }
        return nil
    }
}

/// A character that does not exist in the target encoding. `line` and `column` start at 1; `column` counts UTF-16 units.
public struct UnencodableCharacter: Equatable, Sendable {
    public var scalar: Unicode.Scalar
    public var line: Int
    public var column: Int
    public var utf16Offset: Int
}
