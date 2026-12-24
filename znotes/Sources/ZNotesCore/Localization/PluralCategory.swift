import CICU

/// Plural category of Unicode CLDR: which form of a text goes with a number.
public enum PluralCategory: String, Codable, Sendable, CaseIterable {
    case zero, one, two, few, many, other

    /// The category of a whole number in a language, by the rules of the system ICU.
    public init(_ n: Int, _ language: LanguageTag) {
        self = .other
        guard let rules = Rules(language) else { return }
        self = rules.category(n)
    }

    /// The categories that whole numbers have in the language: Russian does not use `other` for them.
    static func ofWholeNumbers(_ language: LanguageTag) -> Set<PluralCategory> {
        guard let rules = Rules(language) else { return [.other] }
        // Enough to meet every category; the large ones are for languages like Spanish: `many` starts at a million.
        return Set((Array(0...200) + [1000, 10_000, 100_000, 1_000_000]).map(rules.category))
    }

    private final class Rules {
        private let rules: OpaquePointer

        init?(_ language: LanguageTag) {
            var status = U_ZERO_ERROR
            guard let rules = uplrules_open(language.code, &status) else { return nil }
            self.rules = rules
        }

        deinit { uplrules_close(rules) }

        func category(_ n: Int) -> PluralCategory {
            var status = U_ZERO_ERROR
            var keyword = [UChar](repeating: 0, count: 16)
            let length = uplrules_select(rules, Double(n), &keyword, Int32(keyword.count), &status)
            guard status.rawValue <= U_ZERO_ERROR.rawValue, length > 0, length <= keyword.count else { return .other }
            return PluralCategory(rawValue: String(decoding: keyword.prefix(Int(length)), as: UTF16.self)) ?? .other
        }
    }
}
