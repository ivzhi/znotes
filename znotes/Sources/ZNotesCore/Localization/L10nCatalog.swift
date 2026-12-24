import Foundation

/// Texts of a language that is not in the code, by key: the English template, or `@context:` and the English template.
/// Comes from `strings.json` of a language plugin (docs/plugins/manifest.md).
public struct L10nCatalog: Sendable {
    public enum Entry: Equatable, Sendable {
        case text(String)
        case forms([PluralCategory: String])
        /// Neither a text nor forms.
        case unreadable
    }

    public enum FileError: Error, Equatable {
        case invalid(String)
        case unknownFormat(Int)
    }

    /// The `format` of strings.json this znotes reads.
    public static let format = 1
    /// The section with the texts of znotes itself; the others are named after the plugins they are for.
    static let appSection = "znotes"

    public let language: LanguageTag
    public let entries: [String: Entry]
    /// Texts of built-in plugins: by plugin id and English text.
    public let plugins: [String: [String: Entry]]
    /// The forms a number needs in this language.
    private let categories: Set<PluralCategory>

    public init(language: LanguageTag, entries: [String: Entry], plugins: [String: [String: Entry]] = [:]) {
        self.language = language
        self.entries = entries
        self.plugins = plugins
        categories = entries.values.contains { if case .forms = $0 { true } else { false } } ? PluralCategory.ofWholeNumbers(language) : []
    }

    /// One bad entry does not spoil the file: its text is shown in English.
    public init(language: LanguageTag, strings data: Data) throws {
        struct Header: Decodable { var format: Int }
        struct File: Decodable { var strings: [String: Section] }
        struct Section: Decodable {
            var entries: [String: Entry] = [:]
            init(from decoder: Decoder) throws { entries = try decoder.singleValueContainer().decode([String: Raw].self).mapValues(\.entry) }
        }
        struct Raw: Decodable {
            struct Fields: Decodable { var text: String?; var forms: [String: String]? }
            var entry = Entry.unreadable
            init(from decoder: Decoder) throws {
                guard let fields = try? decoder.singleValueContainer().decode(Fields.self) else { return }
                if let forms = fields.forms {
                    entry = .forms(Dictionary(uniqueKeysWithValues: forms.compactMap { k, v in PluralCategory(rawValue: k).map { ($0, v) } }))
                } else if let text = fields.text {
                    entry = .text(text)
                }
            }
        }
        do {
            let decoder = JSONDecoder()
            // First: a newer format may look different in everything else.
            let format = try decoder.decode(Header.self, from: data).format
            guard format == Self.format else { throw FileError.unknownFormat(format) }
            var sections = try decoder.decode(File.self, from: data).strings.mapValues(\.entries)
            let app = sections.removeValue(forKey: Self.appSection) ?? [:]
            self.init(language: language, entries: app, plugins: sections)
        } catch let e as DecodingError {
            throw FileError.invalid(e.place)
        }
    }

    /// Why the entry cannot be shown; nil: it can. The key tells the values: `{0}`, `{1}`…
    func problem(_ entry: Entry, key: String) -> String? {
        let values = LTemplate.placeholders(key)
        func problem(_ text: String) -> String? {
            text.isEmpty ? "the translation is empty" : LTemplate.placeholders(text) != values ? "other placeholders" : nil
        }
        switch entry {
        case .unreadable: return "neither text nor forms"
        case .text(let text): return problem(text)
        case .forms(let forms):
            if let missing = PluralCategory.allCases.first(where: { categories.contains($0) && forms[$0] == nil }) {
                return "no form “\(missing.rawValue)”"
            }
            return forms.values.lazy.compactMap(problem).first
        }
    }

    /// How many texts of the file are shown in English: not translated yet or with a mistake.
    public var untranslatedCount: Int {
        entries.count { problem($0.value, key: $0.key) != nil }
            + plugins.reduce(0) { n, plugin in n + plugin.value.keys.count { text(plugin: plugin.key, $0) == nil } }
    }

    /// The translation of a text of a built-in plugin.
    public func text(plugin id: String, _ en: String) -> String? {
        guard let entry = plugins[id]?[en], case .text(let text) = entry, problem(entry, key: en) == nil else { return nil }
        return text
    }
}

extension DecodingError {
    /// What is wrong and where, in the words of the decoder. Does not ask macOS for a text in the user's language.
    public var place: String {
        let context: Context
        switch self {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c), .keyNotFound(_, let c): context = c
        @unknown default: return "\(self)"
        }
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
    }
}
