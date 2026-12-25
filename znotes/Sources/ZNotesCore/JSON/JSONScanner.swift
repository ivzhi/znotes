import Foundation

/// The first thing that makes a text not JSON, or stops a command on it. Has no text for the user: the app words it.
public struct JSONError: Error, Equatable, Sendable {
    public enum Kind: CaseIterable, Sendable {
        /// Nothing but whitespace.
        case empty
        /// The text ends inside an array or an object, or where a value has to follow.
        case unexpectedEnd
        /// Something that does not start a value stands where one has to be: `NaN`, `tru`, `]`.
        case expectedValue
        /// An object key is not a string.
        case expectedKey
        case expectedColon
        case expectedCommaOrBracket
        case expectedCommaOrBrace
        case trailingComma
        /// Something follows the root value.
        case trailingContent
        /// `//` or `/*`.
        case comment
        case singleQuote
        /// The string has no closing quote before the end of its line or of the text.
        case unterminatedString
        case invalidEscape
        /// A tab or another character below U+0020 written as is inside a string.
        case controlCharacter
        case invalidNumber
        /// Formatted, the text would be longer than the limit: it is huge or nested very deeply. The formatter stops
        /// there, so what follows that place is not checked.
        case resultTooLarge
    }

    public let kind: Kind
    /// UTF-16 offset in the checked text, its length for `unexpectedEnd`. For `trailingComma` it is the comma, for
    /// `unterminatedString` the opening quote, for `invalidNumber` the start of the number.
    public let offset: Int

    public init(_ kind: Kind, at offset: Int) {
        self.kind = kind
        self.offset = offset
    }
}

/// What `JSONScanner.walk` meets, in the order of the text. Whitespace is not reported.
protocol JSONSink {
    /// `[` or `{`.
    mutating func open(_ bracket: UInt8, at position: Int) throws
    /// `]` or `}`; `empty` when nothing stands between the two.
    mutating func close(_ bracket: UInt8, empty: Bool, at position: Int) throws
    mutating func comma(at position: Int) throws
    mutating func colon()
    /// A string, a key among them, a number, `true`, `false` or `null`, as written.
    mutating func scalar(_ bytes: Range<Int>)
}

/// Strict RFC 8259 check without recursion, so any depth of nesting is fine. Repeated keys are not an error.
/// Both calls here throw `CancellationError` when the surrounding task is cancelled.
public enum JSONScanner {
    /// Returns if `text` is one JSON value with optional whitespace around it, otherwise throws `JSONError`.
    public static func check(_ text: String) throws {
        var sink = Ignore()
        var text = text
        try text.withUTF8 { try walk($0, into: &sink) }
    }

    private struct Ignore: JSONSink {
        func open(_: UInt8, at _: Int) {}
        func close(_: UInt8, empty _: Bool, at _: Int) {}
        func comma(at _: Int) {}
        func colon() {}
        func scalar(_: Range<Int>) {}
    }

    private enum Expected {
        case value
        /// Right after `[`: a value or `]`.
        case firstElement
        /// Right after `{`: a key or `}`.
        case firstKey
        case key, colon
        /// After a value: a comma, the closing bracket, or the end of the text.
        case next
    }

    static let cancellationStride = 1 << 16

    static func walk<Sink: JSONSink>(_ bytes: UnsafeBufferPointer<UInt8>, into sink: inout Sink) throws {
        var i = 0
        var inObject: [Bool] = [] // one entry for every bracket still open
        var expected = Expected.value
        var lastComma = 0
        var checkpoint = 0

        func fail(_ kind: JSONError.Kind, _ position: Int) -> JSONError {
            JSONError(kind, at: utf16Offset(of: position, in: bytes))
        }
        /// The error for a byte that cannot stand where it is.
        func unexpected(_ byte: UInt8, _ otherwise: JSONError.Kind) -> JSONError {
            if byte == UInt8(ascii: "'") { return fail(.singleQuote, i) }
            if byte == UInt8(ascii: "/"), i + 1 < bytes.count,
               bytes[i + 1] == UInt8(ascii: "/") || bytes[i + 1] == UInt8(ascii: "*") { return fail(.comment, i) }
            return fail(otherwise, i)
        }

        while true {
            if i >= checkpoint {
                try Task.checkCancellation()
                checkpoint = i + cancellationStride
            }
            while i < bytes.count, isSpace(bytes[i]) {
                i += 1
                if i >= checkpoint {
                    try Task.checkCancellation()
                    checkpoint = i + cancellationStride
                }
            }
            guard i < bytes.count else {
                if expected == .next, inObject.isEmpty { return }
                if expected == .value, inObject.isEmpty { throw fail(.empty, i) }
                throw fail(.unexpectedEnd, i)
            }
            let byte = bytes[i]

            switch expected {
            case .value, .firstElement:
                if byte == UInt8(ascii: "]") {
                    if expected == .firstElement {
                        inObject.removeLast()
                        try sink.close(byte, empty: true, at: i)
                        i += 1
                        expected = .next
                        continue
                    }
                    if inObject.last == false { throw fail(.trailingComma, lastComma) }
                }
                if byte == UInt8(ascii: "[") || byte == UInt8(ascii: "{") {
                    let object = byte == UInt8(ascii: "{")
                    inObject.append(object)
                    try sink.open(byte, at: i)
                    i += 1
                    expected = object ? .firstKey : .firstElement
                    continue
                }
                let start = i
                switch byte {
                case UInt8(ascii: "\""):
                    i = try string(bytes, from: i, fail)
                case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                    guard let end = number(bytes, from: i) else { throw fail(.invalidNumber, start) }
                    i = end
                case UInt8(ascii: "+"), UInt8(ascii: "."):
                    throw fail(.invalidNumber, start)
                case UInt8(ascii: "t"), UInt8(ascii: "f"), UInt8(ascii: "n"):
                    guard let end = literal(bytes, from: i) else { throw fail(.expectedValue, start) }
                    i = end
                default:
                    throw unexpected(byte, .expectedValue)
                }
                sink.scalar(start..<i)
                expected = .next

            case .firstKey, .key:
                if byte == UInt8(ascii: "}") {
                    if expected == .key { throw fail(.trailingComma, lastComma) }
                    inObject.removeLast()
                    try sink.close(byte, empty: true, at: i)
                    i += 1
                    expected = .next
                    continue
                }
                guard byte == UInt8(ascii: "\"") else { throw unexpected(byte, .expectedKey) }
                let start = i
                i = try string(bytes, from: i, fail)
                sink.scalar(start..<i)
                expected = .colon

            case .colon:
                guard byte == UInt8(ascii: ":") else { throw unexpected(byte, .expectedColon) }
                sink.colon()
                i += 1
                expected = .value

            case .next:
                guard let object = inObject.last else { throw unexpected(byte, .trailingContent) }
                if byte == UInt8(ascii: ",") {
                    lastComma = i
                    try sink.comma(at: i)
                    i += 1
                    expected = object ? .key : .value
                } else if byte == (object ? UInt8(ascii: "}") : UInt8(ascii: "]")) {
                    inObject.removeLast()
                    try sink.close(byte, empty: false, at: i)
                    i += 1
                } else {
                    throw unexpected(byte, object ? .expectedCommaOrBrace : .expectedCommaOrBracket)
                }
            }
        }
    }

    static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }

    /// The end of the string that starts at `start`.
    private static func string(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int,
                               _ fail: (JSONError.Kind, Int) -> JSONError) throws -> Int {
        var i = start + 1
        var checkpoint = i + cancellationStride
        while i < bytes.count {
            if i >= checkpoint {
                try Task.checkCancellation()
                checkpoint = i + cancellationStride
            }
            let byte = bytes[i]
            if byte == UInt8(ascii: "\"") { return i + 1 }
            if byte == 0x0A || byte == 0x0D { break }
            if byte < 0x20 { throw fail(.controlCharacter, i) }
            if byte != UInt8(ascii: "\\") {
                i += 1
                continue
            }
            guard i + 1 < bytes.count, bytes[i + 1] != 0x0A, bytes[i + 1] != 0x0D else { break }
            switch bytes[i + 1] {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"),
                 UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
                i += 2
            case UInt8(ascii: "u"):
                guard i + 5 < bytes.count, bytes[(i + 2)...(i + 5)].allSatisfy(isHexDigit) else {
                    throw fail(.invalidEscape, i)
                }
                i += 6
            default:
                throw fail(.invalidEscape, i)
            }
        }
        throw fail(.unterminatedString, start)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte &- UInt8(ascii: "0") < 10 }

    private static func isHexDigit(_ byte: UInt8) -> Bool { isDigit(byte) || (byte | 0x20) &- UInt8(ascii: "a") < 6 }

    private static func isLetter(_ byte: UInt8) -> Bool { (byte | 0x20) &- UInt8(ascii: "a") < 26 }

    /// The end of the number that starts at `start`; nil if it is not written as JSON writes numbers.
    private static func number(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var i = start
        func at(_ c: Unicode.Scalar) -> Bool { i < bytes.count && bytes[i] == UInt8(ascii: c) }
        func digits() -> Bool {
            let first = i
            while i < bytes.count, isDigit(bytes[i]) { i += 1 }
            return i > first
        }
        if at("-") { i += 1 }
        if at("0") { i += 1 } else if !digits() { return nil }
        if at(".") {
            i += 1
            if !digits() { return nil }
        }
        if at("e") || at("E") {
            i += 1
            if at("+") || at("-") { i += 1 }
            if !digits() { return nil }
        }
        // `01`, `1.2.3`, `2px`: one broken number, not a number with something after it.
        if i < bytes.count {
            let byte = bytes[i]
            if isDigit(byte) || isLetter(byte) || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "+")
                || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") { return nil }
        }
        return i
    }

    /// The end of `true`, `false` or `null` at `start`; nil for any other word.
    private static func literal(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var end = start
        while end < bytes.count, isLetter(bytes[end]) || isDigit(bytes[end]) || bytes[end] == UInt8(ascii: "_") {
            end += 1
        }
        let word = bytes[start..<end]
        return word.elementsEqual("true".utf8) || word.elementsEqual("false".utf8) || word.elementsEqual("null".utf8)
            ? end : nil
    }

    /// The UTF-16 offset of the character that starts at byte `position` of a UTF-8 text.
    static func utf16Offset(of position: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var offset = 0
        for byte in bytes[..<position] where byte & 0xC0 != 0x80 {
            offset += byte >= 0xF0 ? 2 : 1
        }
        return offset
    }
}
