import Foundation

/// A language code such as `ru`, `pt-BR` or `zh-Hant-TW`, in the usual spelling: `PT_br` and `pt-BR` are equal.
public struct LanguageTag: Hashable, Sendable, CustomStringConvertible {
    public let code: String

    public static let russian = LanguageTag(verified: "ru")
    public static let english = LanguageTag(verified: "en")

    private init(verified: String) { code = verified }

    /// The longest code, in bytes: enough for every language with a script, a region and variants (RFC 5646, 4.4.1).
    public static let maxLength = 35

    /// nil: not a language code.
    public init?(_ string: String) {
        guard string.utf8.count <= Self.maxLength else { return nil }
        let parts = string.split(omittingEmptySubsequences: false) { $0 == "-" || $0 == "_" }
        func alnum(_ s: Substring) -> Bool { s.utf8.allSatisfy { (0x30...0x39).contains($0) || Self.isLetter($0) } }
        guard let first = parts.first, (2...3).contains(first.utf8.count), first.utf8.allSatisfy(Self.isLetter),
              parts.dropFirst().allSatisfy({ (1...8).contains($0.utf8.count) && alnum($0) }) else { return nil }
        code = ([first.lowercased()] + parts.dropFirst().map(Self.spell)).joined(separator: "-")
    }

    private static func isLetter(_ c: UInt8) -> Bool { (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) }

    /// Region `BR`, script `Hant`, anything else in lower case.
    private static func spell(_ part: Substring) -> String {
        switch part.utf8.count {
        case 2: return part.uppercased()
        case 4 where part.utf8.allSatisfy(isLetter): return part.capitalized
        default: return part.lowercased()
        }
    }

    public var description: String { code }

    /// The language alone: `pt` of `pt-BR`.
    public var language: String { String(code.prefix { $0 != "-" }) }

    private static func script(in code: String) -> String? {
        code.split(separator: "-").dropFirst().first { $0.utf8.count == 4 && $0.utf8.allSatisfy(isLetter) }.map(String.init)
    }

    /// The script in the code or, without one, the usual script of the language in that region: `Hant` for `zh-TW`.
    /// nil: not known.
    private var script: String? {
        Self.script(in: code) ?? Self.script(in: Locale.Language(identifier: code).maximalIdentifier)
    }

    /// Where a text for this language may come from, the best first: the code itself, then without its last parts
    /// (`zh-Hant-TW`, `zh-Hant`, `zh`). A text for another region does not fit.
    public var withParents: [LanguageTag] {
        var parts = code.split(separator: "-")
        var out: [LanguageTag] = []
        while !parts.isEmpty {
            out.append(LanguageTag(verified: parts.joined(separator: "-")))
            parts.removeLast()
        }
        return out
    }

    /// The interface language to use when the user wants this one: the same code, then the same language with another
    /// region but in the same script. Portuguese has two: `pt` is Brazilian, every other region is European; without the right one, the other.
    public func bestMatch(in available: some Collection<LanguageTag>) -> LanguageTag? {
        if available.contains(self) { return self }
        if language == "pt" {
            let brazilian = LanguageTag(verified: "pt-BR"), european = LanguageTag(verified: "pt-PT")
            let order = code == "pt" || self == brazilian ? [brazilian, european] : [european, brazilian]
            if let found = order.first(where: available.contains) { return found }
        }
        let sameLanguage = available.filter { $0.language == language }
        guard !sameLanguage.isEmpty else { return nil }
        let script = script
        let readable = sameLanguage.filter { $0.script == nil || script == nil || $0.script == script }
        return withParents.first(where: readable.contains) ?? readable.min { $0.code < $1.code }
    }

    /// The first of the user's languages that is available, or English. For each of them a language that comes with znotes
    /// goes first, even when an installed one fits the region better.
    public static func choose(preferred: [LanguageTag], available: AvailableLanguages) -> LanguageTag {
        preferred.lazy.compactMap { $0.bestMatch(in: available.own) ?? $0.bestMatch(in: available.installed) }.first ?? .english
    }
}

/// Languages the interface can be in.
public struct AvailableLanguages: Equatable, Sendable {
    /// Come with znotes: in the code or in a built-in plugin.
    public var own: [LanguageTag]
    /// From the plugins the user has installed.
    public var installed: [LanguageTag]

    public init(own: [LanguageTag], installed: [LanguageTag] = []) {
        self.own = own
        self.installed = installed
    }

    public func contains(_ tag: LanguageTag) -> Bool { own.contains(tag) || installed.contains(tag) }
}
