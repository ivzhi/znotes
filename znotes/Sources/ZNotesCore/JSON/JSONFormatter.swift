import Foundation

/// Lays out JSON anew. Only the whitespace between the elements changes: keys, their order and repeats, numbers and
/// escapes stay as written, and so does the whitespace before and after the root value (a last line break of a file or
/// of a selection is kept).
///
/// A text that is not JSON throws `JSONError`; a cancelled surrounding task, `CancellationError`.
public enum JSONFormatter {
    /// Bytes of UTF-8. Indents grow with the square of the depth, so a small deeply nested text would not fit in memory.
    public static let resultLimit = 512 << 20

    /// One element or member on a line, `indent` once for every level; `{}` and `[]` stay on one line.
    public static func format(_ text: String, indent: IndentStyle, lineBreak: String,
                              resultLimit: Int = resultLimit) throws -> String {
        try rewrite(text, Layout(indent: Array(indent.unit.utf8), lineBreak: Array(lineBreak.utf8)), limit: resultLimit)
    }

    /// The root value on one line, with no spaces between its elements.
    public static func compact(_ text: String) throws -> String {
        try rewrite(text, nil, limit: .max)
    }

    struct Layout {
        let indent: [UInt8]
        let lineBreak: [UInt8]
    }

    /// Two passes: the first one checks the text and measures the result, the second one writes it.
    private static func rewrite(_ text: String, _ layout: Layout?, limit: Int) throws -> String {
        var text = text
        return try text.withUTF8 { bytes in
            var head = 0, tail = bytes.count
            while head < tail, JSONScanner.isSpace(bytes[head]) { head += 1 }
            while tail > head, JSONScanner.isSpace(bytes[tail - 1]) { tail -= 1 }
            let outer = head + (bytes.count - tail)

            var measure = Writer(input: bytes, output: Length(), layout: layout, limit: limit - outer)
            try JSONScanner.walk(bytes, into: &measure)
            let length = measure.output.count + outer

            return try String(unsafeUninitializedCapacity: length) { buffer in
                var writer = Writer(input: bytes, output: Bytes(buffer: buffer), layout: layout, limit: limit)
                writer.output.append(UnsafeBufferPointer(rebasing: bytes[..<head]))
                try JSONScanner.walk(bytes, into: &writer)
                writer.output.append(UnsafeBufferPointer(rebasing: bytes[tail...]))
                return writer.output.count
            }
        }
    }

    protocol Output {
        var count: Int { get }
        mutating func append(_ byte: UInt8)
        mutating func append(_ bytes: UnsafeBufferPointer<UInt8>)
        mutating func append(_ bytes: [UInt8], times: Int)
    }

    private struct Length: Output {
        var count = 0
        mutating func append(_: UInt8) { count += 1 }
        mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) { count += bytes.count }
        mutating func append(_ bytes: [UInt8], times: Int) { count += bytes.count * times }
    }

    private struct Bytes: Output {
        let buffer: UnsafeMutableBufferPointer<UInt8>
        var count = 0

        mutating func append(_ byte: UInt8) {
            buffer[count] = byte
            count += 1
        }

        mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) {
            _ = UnsafeMutableBufferPointer(rebasing: buffer[count...]).initialize(fromContentsOf: bytes)
            count += bytes.count
        }

        mutating func append(_ bytes: [UInt8], times: Int) {
            for _ in 0..<times { bytes.withUnsafeBufferPointer { append($0) } }
        }
    }

    struct Writer<Target: Output>: JSONSink {
        let input: UnsafeBufferPointer<UInt8>
        var output: Target
        let layout: Layout?
        let limit: Int
        private var depth = 0
        /// The scanner looks for cancellation by the bytes it reads; a small deeply nested text writes far more.
        private var checkpoint = 0
        /// A bracket or a comma was written: the next element starts a line.
        private var breakPending = false

        init(input: UnsafeBufferPointer<UInt8>, output: Target, layout: Layout?, limit: Int) {
            self.input = input
            self.output = output
            self.layout = layout
            self.limit = limit
        }

        private mutating func startLine() {
            guard let layout else { return }
            output.append(layout.lineBreak, times: 1)
            output.append(layout.indent, times: depth)
        }

        private mutating func element() {
            if breakPending {
                startLine()
                breakPending = false
            }
        }

        private mutating func checkLimit(at position: Int) throws {
            if output.count >= checkpoint {
                try Task.checkCancellation()
                checkpoint = output.count + JSONScanner.cancellationStride
            }
            if output.count > limit {
                throw JSONError(.resultTooLarge, at: JSONScanner.utf16Offset(of: position, in: input))
            }
        }

        mutating func open(_ bracket: UInt8, at position: Int) throws {
            element()
            output.append(bracket)
            depth += 1
            breakPending = true
            try checkLimit(at: position)
        }

        mutating func close(_ bracket: UInt8, empty: Bool, at position: Int) throws {
            depth -= 1
            breakPending = false
            if !empty { startLine() }
            output.append(bracket)
            try checkLimit(at: position)
        }

        mutating func comma(at position: Int) throws {
            output.append(UInt8(ascii: ","))
            breakPending = true
            try checkLimit(at: position)
        }

        mutating func colon() {
            output.append(UInt8(ascii: ":"))
            if layout != nil { output.append(UInt8(ascii: " ")) }
        }

        mutating func scalar(_ bytes: Range<Int>) {
            element()
            output.append(UnsafeBufferPointer(rebasing: input[bytes]))
        }
    }
}
