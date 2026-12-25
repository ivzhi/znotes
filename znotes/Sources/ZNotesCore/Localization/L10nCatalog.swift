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
    public private(set) var entries: [String: Entry]
    /// Texts of built-in plugins: by plugin id and English text.
    public private(set) var plugins: [String: [String: Entry]]
    /// Comes with znotes. Set by the plugin store; `LOwn` uses only such a catalog.
    public var isOwn = false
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
            // An empty form the language has no use for, left from the template, does not count.
            return forms.lazy.filter { categories.contains($0.key) || !$0.value.isEmpty }.compactMap { problem($0.value) }.first
        }
    }

    /// A text of the translation template: of znotes itself (`plugin` is nil) or of a built-in plugin.
    public struct Key: Equatable, Sendable {
        public var plugin: String?
        public var key: String
    }

    /// The texts of the template that are shown in English in this translation: absent, empty or with a mistake.
    /// What the file has on top of the template does not count.
    public func untranslated(of template: L10nCatalog) -> (total: Int, missing: [Key]) {
        var total = template.entries.count
        var missing = template.entries.keys.sorted().filter { key in
            guard let entry = entries[key], let wanted = template.entries[key] else { return true }
            return !fits(entry, wanted, key: key)
        }.map { Key(plugin: nil, key: $0) }
        for (id, texts) in template.plugins.sorted(by: { $0.key < $1.key }) {
            total += texts.count
            missing += texts.keys.sorted().filter { text(plugin: id, $0) == nil }.map { Key(plugin: id, key: $0) }
        }
        return (total, missing)
    }

    /// The entry can be shown where the template has `wanted`: a text for a text, forms for forms.
    private func fits(_ entry: Entry, _ wanted: Entry, key: String) -> Bool {
        if case .forms = entry, case .text = wanted { return false }
        if case .text = entry, case .forms = wanted { return false }
        return problem(entry, key: key) == nil
    }

    /// The same translation, where a text whose key has changed is also found by a former one.
    /// - former: section (`znotes` or a plugin id) → key now → keys before, the latest first.
    public func withFormerKeys(_ former: [String: [String: [String]]] = FormerKeys.table) -> L10nCatalog {
        var out = self
        // Old translations come from the texts as they are in the file: a former key may be a text of today that has
        // former keys itself, and the result must not depend on which of the two is done first.
        func texts(_ own: [String: Entry], _ keys: [String: [String]]) -> [String: Entry] {
            var out = own
            for (now, before) in keys {
                if let entry = own[now], problem(entry, key: now) == nil { continue }
                if let old = before.compactMap({ own[$0] }).first(where: { problem($0, key: now) == nil }) { out[now] = old }
            }
            return out
        }
        for (section, keys) in former {
            if section == Self.appSection {
                out.entries = texts(entries, keys)
            } else if let own = plugins[section] {
                out.plugins[section] = texts(own, keys)
            }
        }
        return out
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
