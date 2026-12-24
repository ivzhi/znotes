import Foundation

/// Languages and region of macOS as they were when znotes started: afterwards the process works in the language of its
/// interface, and `Locale.current` and `AppleLanguages` tell that one.
public struct SystemLanguages: Sendable {
    /// The user's languages for znotes, the first is the most wanted.
    public let preferred: [LanguageTag]
    /// Identifier of the user's region settings, such as `ru_ES`.
    public let locale: String

    public init(preferred: [LanguageTag], locale: String) {
        self.preferred = preferred
        self.locale = locale
    }

    /// Not from `Locale`: it asks the app's bundle for its language, which then cannot be changed any more.
    public init(defaults: UserDefaults) {
        let languages = defaults.stringArray(forKey: "AppleLanguages") ?? []
        self.init(preferred: languages.compactMap(LanguageTag.init),
                  locale: defaults.string(forKey: "AppleLocale") ?? languages.first ?? "en_US")
    }

    public static let atLaunch = SystemLanguages(defaults: .standard)
}

/// Which language the interface is in: `ZNOTES_LANG` (tests), the choice in settings.json, the languages of macOS, English.
public enum InterfaceLanguage {
    /// The setting "as in macOS".
    public static let system = "system"

    /// The languages in the code: they are always there, and a language plugin does not replace them.
    public static let base: [LanguageTag] = [.russian, .english]

    /// Russian or English in any spelling and for any region: `en`, `en-GB`, `eng`.
    public static func isBase(_ tag: LanguageTag) -> Bool {
        let language = Locale.Language(identifier: tag.code).languageCode?.identifier(.alpha2) ?? tag.language
        return base.contains { $0.code == language }
    }

    public struct PluginLanguage: Equatable, Sendable {
        /// The name the plugin gives it.
        public var name: String
        /// The plugin comes with znotes.
        public var isOwn: Bool

        public init(name: String, isOwn: Bool) {
            self.name = name
            self.isOwn = isOwn
        }
    }

    /// Languages of the enabled language plugins. Kept up to date by the plugin host.
    nonisolated(unsafe) public static var fromPlugins: [LanguageTag: PluginLanguage] = [:]

    /// What the user can choose now; what a plugin adds takes effect at the next launch.
    public static var available: AvailableLanguages {
        let sorted = fromPlugins.sorted { $0.key.code < $1.key.code }
        return AvailableLanguages(own: base + sorted.filter(\.value.isOwn).map(\.key), installed: sorted.filter { !$0.value.isOwn }.map(\.key))
    }

    /// The same in the order of the list in the settings.
    public static var choices: [LanguageTag] { base + fromPlugins.keys.sorted { $0.code < $1.code } }

    /// The name to show for a language, in that language.
    public static func name(_ language: LanguageTag) -> String { fromPlugins[language]?.name ?? ownName(language) }

    /// A code that znotes does not have counts as not set. No region rules here: they are for the list of macOS.
    public static func resolve(setting: String?, environment: String? = ProcessInfo.processInfo.environment["ZNOTES_LANG"],
                               preferred: [LanguageTag] = SystemLanguages.atLaunch.preferred,
                               available: AvailableLanguages = available) -> LanguageTag {
        for code in [environment, setting] {
            if let tag = code.flatMap({ LanguageTag($0) }), available.contains(tag) { return tag }
        }
        return LanguageTag.choose(preferred: preferred, available: available)
    }

    /// The region of macOS when macOS speaks the same language, otherwise the main region of the language.
    public static func locale(for language: LanguageTag, system: String) -> Locale {
        let base = system.prefix { $0 != "@" } // may go on with settings: `ru_ES@rg=…`
        if LanguageTag(String(base))?.language == language.language { return Locale(identifier: system) }
        switch language {
        case .russian: return Locale(identifier: "ru_RU")
        case .english: return Locale(identifier: "en_US")
        default: return Locale(identifier: language.code)
        }
    }

    /// The name of a language in that language: Русский, English, Português (Brasil).
    public static func ownName(_ language: LanguageTag) -> String {
        let locale = Locale(identifier: language.code)
        guard let name = locale.localizedString(forIdentifier: language.code), let first = name.first else { return language.code }
        return String(first).uppercased(with: locale) + name.dropFirst()
    }

    /// The `language` of settings.json, read before anything else in the file. nil: no file or no such key.
    public static func storedSetting(at url: URL = AppPaths.settingsFile) throws -> String? {
        struct Stored: Decodable { var language: String? }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Stored.self, from: Data(contentsOf: url)).language
    }
}
