import Foundation

/// Texts of a language that is not in the code, by key: the English template, or `@context:` and the English template.
public struct L10nCatalog: Sendable {
    public enum Entry: Equatable, Sendable {
        case text(String)
        case forms([PluralCategory: String])
    }

    public var language: LanguageTag
    public var entries: [String: Entry]

    public init(language: LanguageTag, entries: [String: Entry]) {
        self.language = language
        self.entries = entries
    }
}

/// The language of the interface. Russian and English are in the code, in the calls of `L`; the texts of other languages
/// come from a catalog. A text that has no translation is shown in English.
public enum L10n {
    /// Set before the first window: the interface never mixes languages.
    nonisolated(unsafe) public static var language = systemLanguage
    nonisolated(unsafe) public static var catalog: L10nCatalog?

    /// Russian when the user's first preferred language is Russian, English otherwise.
    private static var systemLanguage: LanguageTag {
        let code = ProcessInfo.processInfo.environment["ZNOTES_LANG"] ?? Locale.preferredLanguages.first ?? ""
        return LanguageTag(code)?.language == LanguageTag.russian.code ? .russian : .english
    }

    static func key(_ en: String, context: String?) -> String { context.map { "@\($0):\(en)" } ?? en }

    public static func text(_ ru: LText, _ en: LText, context: String? = nil, in language: LanguageTag) -> String {
        if language == .russian { return ru.string }
        if language == .english { return en.string }
        return translation(key(en.template, context: context), values: en.values, in: language) ?? en.string
    }

    public static func plural(_ n: Int, ru: [PluralCategory: LText], en: [PluralCategory: LText], in language: LanguageTag) -> String {
        func form(_ forms: [PluralCategory: LText], _ language: LanguageTag) -> LText {
            // scripts/l10n.py checks that no form is missing.
            forms[PluralCategory(n, language)] ?? forms[.other] ?? forms[.many] ?? ""
        }
        if language == .russian { return form(ru, .russian).string }
        let other = form(en, .english).string
        guard language != .english, let key = en[.other] else { return other }
        return translation(key.template, values: key.values, plural: PluralCategory(n, language), in: language) ?? other
    }

    /// The text of the catalog, or nil when it cannot be shown; the reason goes to the log.
    static func translation(_ key: String, values: [String], plural: PluralCategory? = nil, in language: LanguageTag) -> String? {
        guard let catalog, catalog.language == language else { return nil }
        let template: String
        switch (catalog.entries[key], plural) {
        case (.text(let text)?, nil): template = text
        case (.forms(let forms)?, let category?):
            guard let form = forms[category] else { return miss(key, "no form “\(category.rawValue)”") }
            template = form
        case (nil, _): return miss(key, "no translation")
        default: return miss(key, plural == nil ? "forms instead of a text" : "a text instead of forms")
        }
        guard !template.isEmpty else { return miss(key, "the translation is empty") }
        guard LTemplate.placeholders(template) == Set(values.indices) else { return miss(key, "other placeholders") }
        return LTemplate.fill(template, values)
    }

    nonisolated(unsafe) private static var reported: Set<String> = []
    private static let lock = NSLock()

    private static func miss(_ key: String, _ why: String) -> String? {
        if lock.withLock({ reported.insert(key).inserted }) {
            NSLog("znotes: %@: “%@” is shown in English: %@", catalog?.language.code ?? "", key, why)
        }
        return nil
    }
}

/// A text of the interface in the current language: `L("Файл не найден: \(path)", "File not found: \(path)")`.
/// - context: tells apart texts that are equal in English and differ in other languages.
/// - note: a hint for translators; does nothing here.
public func L(_ ru: LText, _ en: LText, context: String? = nil, note: StaticString? = nil) -> String {
    L10n.text(ru, en, context: context, in: L10n.language)
}

/// A text that depends on a number. Russian needs `one`, `few` and `many`, English `one` and `other`.
public func LPlural(_ n: Int, ru: [PluralCategory: LText], en: [PluralCategory: LText], note: StaticString? = nil) -> String {
    L10n.plural(n, ru: ru, en: en, in: L10n.language)
}

/// A text of the interface to be shown later, maybe by a znotes that runs in another language: it can be stored.
public struct LMessage: Codable, Equatable, Sendable {
    /// Ready to show.
    private var ru: String
    /// Template; nil: the text is not ours and is shown as it is in every language.
    private var en: String?
    private var values: [String]?
    private var context: String?

    public init(_ ru: LText, _ en: LText, context: String? = nil, note: StaticString? = nil) {
        self.ru = ru.string
        self.en = en.template
        values = en.values.isEmpty ? nil : en.values
        self.context = context
    }

    /// A message of a plugin or of the system.
    public init(verbatim text: String) { ru = text }

    public func text(in language: LanguageTag = L10n.language) -> String {
        guard language != .russian, let en else { return ru }
        let values = values ?? []
        if language != .english, let t = L10n.translation(L10n.key(en, context: context), values: values, in: language) { return t }
        return LTemplate.fill(en, values)
    }
}
