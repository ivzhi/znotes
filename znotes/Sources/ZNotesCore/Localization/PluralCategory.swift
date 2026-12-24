import CICU

/// Plural category of Unicode CLDR: which form of a text goes with a number.
public enum PluralCategory: String, Codable, Sendable, CaseIterable {
    case zero, one, two, few, many, other

    /// The category of a whole number in a language, by the rules of the system ICU.
    public init(_ n: Int, _ language: LanguageTag) {
        self = .other
        var status = U_ZERO_ERROR
        guard let rules = uplrules_open(language.code, &status) else { return }
        defer { uplrules_close(rules) }
        var keyword = [UChar](repeating: 0, count: 16)
        let length = uplrules_select(rules, Double(n), &keyword, Int32(keyword.count), &status)
        guard status.rawValue <= U_ZERO_ERROR.rawValue, length > 0, length <= keyword.count else { return }
        self = PluralCategory(rawValue: String(decoding: keyword.prefix(Int(length)), as: UTF16.self)) ?? .other
    }
}
