import Foundation

/// A text written in the code with values in it: `"File not found: \(path)"`. Keeps the text and the values apart, so the
/// text can be looked up as the template `File not found: {0}` and a value is never read as a part of a template.
/// Only a literal makes one, so every text is visible to scripts/l10n.py.
public struct LText: ExpressibleByStringInterpolation, Equatable, Sendable {
    /// Text around the values: always one more than `values`.
    let literals: [String]
    let values: [String]

    public init(stringLiteral value: String) {
        literals = [value]
        values = []
    }

    public init(stringInterpolation i: StringInterpolation) {
        literals = i.literals
        values = i.values
    }

    public struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var literals = [""]
        fileprivate var values: [String] = []

        public init(literalCapacity: Int, interpolationCount: Int) {}

        public mutating func appendLiteral(_ literal: String) { literals[literals.count - 1] += literal }

        public mutating func appendInterpolation(_ value: some CustomStringConvertible) {
            values.append(value.description)
            literals.append("")
        }
    }

    /// The text as it is shown.
    var string: String {
        guard !values.isEmpty else { return literals[0] }
        return literals[0] + zip(values, literals.dropFirst()).map { $0 + $1 }.joined()
    }

    /// The text with `{0}`, `{1}`… in place of the values: how translators see it.
    var template: String {
        literals[0] + literals.dropFirst().enumerated().map { "{\($0.offset)}" + $0.element }.joined()
    }
}

/// Texts with `{0}`, `{1}`…
enum LTemplate {
    /// Puts the values in, in one pass: braces inside a value stay as they are. A number without a value stays too.
    static func fill(_ template: String, _ values: [String]) -> String {
        var out = ""
        parse(template, literal: { out += $0 }, placeholder: { n, text in out += values.indices.contains(n) ? values[n] : String(text) })
        return out
    }

    static func placeholders(_ template: String) -> Set<Int> {
        var out: Set<Int> = []
        parse(template, literal: { _ in }, placeholder: { n, _ in out.insert(n) })
        return out
    }

    private static func parse(_ template: String, literal: (Substring) -> Void, placeholder: (Int, Substring) -> Void) {
        var rest = template[...]
        while let open = rest.firstIndex(of: "{") {
            let digits = rest[rest.index(after: open)...].prefix { $0.isASCII && $0.isNumber }
            guard digits.endIndex < rest.endIndex, rest[digits.endIndex] == "}", let n = Int(digits) else {
                literal(rest[...open])
                rest = rest[rest.index(after: open)...]
                continue
            }
            literal(rest[..<open])
            let end = rest.index(after: digits.endIndex)
            placeholder(n, rest[open..<end])
            rest = rest[end...]
        }
        literal(rest)
    }
}
