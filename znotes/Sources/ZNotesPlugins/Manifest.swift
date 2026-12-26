import Foundation
import ZNotesCore

/// A string shown to the user: one for every language, or `{"ru": "...", "en": "...", "pt-BR": "..."}`.
public enum LocalizedText: Codable, Equatable, Sendable {
    case single(String)
    case translations([LanguageTag: String])

    public init(ru: String, en: String) { self = .translations([.russian: ru, .english: en]) }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .single(s); return }
        var texts: [LanguageTag: String] = [:]
        // Sorted: `pt-BR` and `pt_br` in one manifest always give the same result. Keys that are not languages are ignored.
        for (key, text) in try c.decode([String: String].self).sorted(by: { $0.key < $1.key }) {
            if let tag = LanguageTag(key), texts[tag] == nil { texts[tag] = text }
        }
        self = .translations(texts)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .single(let s): try c.encode(s)
        case .translations(let t): try c.encode(Dictionary(uniqueKeysWithValues: t.map { ($0.key.code, $0.value) }))
        }
    }

    /// The text for exactly this language or for the language without its region; empty texts do not count.
    private func own(_ language: LanguageTag) -> String? {
        guard case .translations(let t) = self else { return nil }
        return language.withParents.lazy.compactMap { t[$0] }.first { !$0.isEmpty }
    }

    /// The English text, by which a language plugin finds its translation. A single string has none: it is meant for
    /// every language as it is.
    var english: String? { own(.english) }

    /// The text for the language; without one the English text, without that any other.
    public func value(_ language: LanguageTag) -> String {
        switch self {
        case .single(let s): return s
        case .translations(let t):
            return own(language) ?? english ?? own(.russian)
                ?? t.sorted { $0.key.code < $1.key.code }.first { !$0.value.isEmpty }?.value ?? ""
        }
    }
}

extension String {
    /// Characters that look empty but are not whitespace for Unicode: the Braille blank and the Hangul fillers.
    private static var blanks: [UInt32] { [0x2800, 0x115F, 0x1160, 0x3164, 0xFFA0] }

    /// Words of a plugin's author for a window of znotes: one line without invisible characters that change the order or
    /// the look of the text around it, not longer than `limit` (in Unicode scalars, `…` included).
    public func oneLine(limit: Int) -> String {
        var out = String.UnicodeScalarView()
        var count = 0, space = false
        for c in unicodeScalars {
            if c.properties.isWhitespace || Self.blanks.contains(c.value) { space = true; continue }
            switch c.properties.generalCategory {
            // The two joiners are a part of words and of emoji.
            case .format where c.value == 0x200C || c.value == 0x200D: break
            case .control, .format: continue
            default: break
            }
            for next in space && count > 0 ? [" ", c] : [c] {
                if count == limit {
                    out.removeLast()
                    out.append("…")
                    return String(out)
                }
                out.append(next)
                count += 1
            }
            space = false
        }
        return String(out)
    }
}

/// `plugin.json`. See docs/plugins/manifest.md.
public struct PluginManifest: Codable, Equatable, Sendable {
    public enum Activation: Equatable, Sendable {
        case global
        case manual
        case extensions([String])
    }

    public struct Setting: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case bool, int, double, string }
        public var key: String
        public var type: Kind
        public var `default`: JSONValue?
        public var title: LocalizedText?
    }

    /// Set for a language plugin (`"type": "language"`): it has texts instead of a library, so everything about code
    /// below (`apiVersion`, `library`, `permissions`, `activation`, `settings`) is empty.
    public var language: LanguageTag?
    public var id: String
    public var name: LocalizedText
    public var version: String
    public var apiVersion: Int
    public var library: String
    public var description: LocalizedText?
    public var authors: [String]?
    public var permissions: [String]
    public var activation: Activation
    public var settings: [Setting]

    enum CodingKeys: String, CodingKey {
        case type, language, id, name, version, apiVersion = "api_version", library, description, authors, permissions, activation, settings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(LocalizedText.self, forKey: .name)
        version = try c.decode(String.self, forKey: .version)
        if let type = try c.decodeIfPresent(String.self, forKey: .type) {
            guard type == Self.languageType else { throw PluginError.unknownType(type) }
            let code = try c.decode(String.self, forKey: .language)
            guard let tag = LanguageTag(code) else { throw PluginError.invalidLanguage(code) }
            language = tag
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? "lang.\(tag.code.lowercased())"
            description = try c.decodeIfPresent(LocalizedText.self, forKey: .description)
            authors = try c.decodeIfPresent([String].self, forKey: .authors)
            (apiVersion, library, permissions, activation, settings) = (0, "", [], .manual, [])
            return
        }
        id = try c.decode(String.self, forKey: .id)
        apiVersion = try c.decode(Int.self, forKey: .apiVersion)
        library = try c.decode(String.self, forKey: .library)
        description = try c.decodeIfPresent(LocalizedText.self, forKey: .description)
        authors = try c.decodeIfPresent([String].self, forKey: .authors)
        permissions = try c.decodeIfPresent([String].self, forKey: .permissions) ?? []
        settings = try c.decodeIfPresent([Setting].self, forKey: .settings) ?? []
        if let s = try? c.decode(String.self, forKey: .activation) {
            switch s {
            case "global": activation = .global
            case "manual": activation = .manual
            default: throw PluginError.unknownActivation(s)
            }
        } else if let o = try? c.decode([String: [String]].self, forKey: .activation), let ext = o["extensions"] {
            activation = .extensions(ext.map { $0.lowercased() })
        } else {
            activation = .manual
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(authors, forKey: .authors)
        if let language {
            try c.encode(Self.languageType, forKey: .type)
            try c.encode(language.code, forKey: .language)
            return
        }
        try c.encode(apiVersion, forKey: .apiVersion)
        try c.encode(library, forKey: .library)
        try c.encode(permissions, forKey: .permissions)
        try c.encode(settings, forKey: .settings)
        switch activation {
        case .global: try c.encode("global", forKey: .activation)
        case .manual: try c.encode("manual", forKey: .activation)
        case .extensions(let e): try c.encode(["extensions": e], forKey: .activation)
        }
    }

    static let languageType = "language"

    /// Settings with this prefix are answered by znotes itself (docs/plugins/api.md); a manifest may not declare them.
    public static let hostSettingPrefix = "host."

    /// What a permission means; nil: not known. Permissions are informational (there is no isolation) and shown at
    /// install time.
    public static func permissionText(_ permission: String) -> String? {
        switch permission {
        case "editor.read": LOwn("читать текст документов", "read document text")
        case "editor.write": LOwn("изменять текст документов", "change document text")
        case "ui": LOwn("добавлять команды, кнопки и панели", "add commands, buttons and panels")
        case "files.read": LOwn("читать файлы", "read files")
        case "files.write": LOwn("изменять файлы", "write files")
        case "network": LOwn("выходить в сеть", "access the network")
        case "process": LOwn("запускать программы", "run programs")
        default: nil
        }
    }
}

/// Why a plugin cannot be installed or loaded. Every case has a message for the user.
public enum PluginError: Error, Equatable, Sendable {
    case manifestMissing
    case manifestInvalid(String)
    case manifestKeyMissing(String)
    case unknownActivation(String)
    case unknownType(String)
    case invalidLanguage(String)
    case invalidID(String)
    case invalidVersion(String)
    case invalidLibraryName(String)
    case reservedSettingKey(String)
    case libraryMissing(String)
    case stringsMissing
    case stringsInvalid(String)
    case unknownStringsFormat(Int)
    case fileTooLarge(String)
    case symlinkInPlugin(String)
    case libraryOutsideInstall
    case builtinConflict(String)
    case incompatibleAPI(plugin: Int, host: Int)
    case abiVersionMismatch(symbol: UInt32, manifest: Int)
    case draftRevisionMismatch(plugin: UInt32, host: UInt32)
    case missingSymbol(String)
    case dlopenFailed(String)
    case dlopenFailedWithoutReason
    case entryFailed(Int32)
    case pluginTableTooSmall(UInt32)
    case initFailed(Int32)
    case copyFailed(String)
    case notInstalled(String)

    public var message: LMessage {
        switch self {
        case .manifestMissing: return LMessage("В папке нет plugin.json.", "The folder has no plugin.json.")
        case .manifestInvalid(let e): return LMessage("plugin.json не читается: \(e)", "plugin.json is invalid: \(e)")
        case .manifestKeyMissing(let k): return LMessage("plugin.json не читается: нет ключа \(k)", "plugin.json is invalid: no key \(k)")
        case .unknownActivation(let a):
            return LMessage("plugin.json не читается: неизвестное значение activation «\(a)»", "plugin.json is invalid: unknown activation “\(a)”")
        case .unknownType(let t):
            return LMessage("Тип плагина «\(t)» неизвестен. Возможно, нужна более новая версия znotes.",
                            "The plugin type “\(t)” is unknown. A newer version of znotes may be required.")
        case .invalidLanguage(let l):
            let l = l.oneLine(limit: LanguageTag.maxLength)
            return LMessage("«\(l)» — не код языка (например de или pt-BR).", "“\(l)” is not a language code (e.g. de or pt-BR).")
        case .invalidID(let id):
            return LMessage("Недопустимый id «\(id)»: нужны строчные латинские буквы и цифры через точку, например dev.znotes.uppercase.",
                            "Invalid id “\(id)”: use lowercase letters and digits separated by dots, e.g. dev.znotes.uppercase.")
        case .invalidVersion(let v): return LMessage("Версия «\(v)» — не semver (например 1.2.3).", "Version “\(v)” is not semver (e.g. 1.2.3).")
        case .invalidLibraryName(let l):
            return LMessage("library «\(l)» должно быть именем файла .dylib без пути.", "library “\(l)” must be a .dylib file name without a path.")
        case .reservedSettingKey(let k):
            return LMessage("Настройка «\(k)»: ключи с «\(PluginManifest.hostSettingPrefix)» зарезервированы для znotes.",
                            "Setting “\(k)”: keys starting with “\(PluginManifest.hostSettingPrefix)” are reserved for znotes.")
        case .libraryMissing(let l): return LMessage("Библиотеки \(l) нет в папке плагина.", "The plugin folder has no \(l).")
        case .stringsMissing: return LMessage("В папке нет strings.json.", "The folder has no strings.json.")
        case .stringsInvalid(let e): return LMessage("strings.json не читается: \(e)", "strings.json is invalid: \(e)")
        case .unknownStringsFormat(let f):
            return LMessage("Формат strings.json \(f) неизвестен. Возможно, нужна более новая версия znotes.",
                            "The strings.json format \(f) is unknown. A newer version of znotes may be required.")
        case .fileTooLarge(let f): return LMessage("Файл \(f) слишком большой.", "The file \(f) is too large.")
        case .symlinkInPlugin(let p):
            return LMessage("В папке плагина есть символическая ссылка (\(p)); такие плагины не устанавливаются.",
                            "The plugin folder contains a symbolic link (\(p)); such plugins are not installed.")
        case .libraryOutsideInstall: return LMessage("Библиотека плагина указывает за пределы его папки.", "The plugin library points outside its folder.")
        case .builtinConflict(let id): return LMessage("Встроенный плагин с id \(id) уже есть.", "A built-in plugin with id \(id) already exists.")
        case .incompatibleAPI(let p, let h):
            return LMessage("Плагин требует API v\(p), znotes поддерживает v\(h). Обновите znotes или плагин.",
                            "The plugin requires API v\(p), znotes supports v\(h). Update znotes or the plugin.")
        case .abiVersionMismatch(let s, let m):
            return LMessage("Библиотека собрана под API v\(s), а в plugin.json указана v\(m).",
                            "The library is built for API v\(s), but plugin.json says v\(m).")
        case .draftRevisionMismatch(let p, let h):
            return LMessage("Плагин собран под черновую ревизию API \(p), а нужна финальная, \(h) — пересоберите плагин с новым SDK.",
                            "The plugin is built for draft API revision \(p), the final revision \(h) is required — rebuild the plugin with the current SDK.")
        case .missingSymbol(let s): return LMessage("В библиотеке нет символа \(s).", "The library does not export \(s).")
        case .dlopenFailed(let e): return LMessage("Библиотека не загрузилась: \(e)", "The library failed to load: \(e)")
        case .dlopenFailedWithoutReason:
            return LMessage("Библиотека не загрузилась: причина неизвестна", "The library failed to load: unknown error")
        case .entryFailed(let c): return LMessage("Плагин отказался запускаться (код \(c)).", "The plugin refused to start (code \(c)).")
        case .pluginTableTooSmall(let n): return LMessage("Таблица функций плагина слишком мала, размер в байтах: \(n).",
                                                         "The plugin function table is too small, size in bytes: \(n).")
        case .initFailed(let c): return LMessage("Инициализация плагина не удалась (код \(c)).", "The plugin failed to initialize (code \(c)).")
        case .copyFailed(let e): return LMessage("Не удалось скопировать плагин: \(e)", "Cannot copy the plugin: \(e)")
        case .notInstalled(let id): return LMessage("Плагин \(id) не установлен.", "Plugin \(id) is not installed.")
        }
    }
}

public enum ManifestValidator {
    public static let hostAPIVersion = 1

    static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    public static func validate(_ m: PluginManifest) throws {
        guard m.id.count <= 128, matches(m.id, "^[a-z0-9]+(\\.[a-z0-9-]+)+$") else { throw PluginError.invalidID(m.id) }
        let semver = "^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*)?(\\+[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*)?$"
        guard m.version.count <= 64, matches(m.version, semver) else { throw PluginError.invalidVersion(m.version) }
        if m.language != nil { return }
        guard m.library.count <= 255, matches(m.library, "^[A-Za-z0-9._-]+\\.dylib$"), !m.library.hasPrefix(".") else {
            throw PluginError.invalidLibraryName(m.library)
        }
        if let s = m.settings.first(where: { $0.key.hasPrefix(PluginManifest.hostSettingPrefix) }) { throw PluginError.reservedSettingKey(s.key) }
    }

    /// Reads and validates `plugin.json` of a folder.
    public static func read(folder: URL) throws -> PluginManifest {
        let url = folder.appendingPathComponent("plugin.json")
        guard let data = try? Data(contentsOf: url) else { throw PluginError.manifestMissing }
        let m: PluginManifest
        do { m = try JSONDecoder().decode(PluginManifest.self, from: data) } catch let e as PluginError {
            throw e
        } catch DecodingError.keyNotFound(let key, _) {
            throw PluginError.manifestKeyMissing(key.stringValue)
        } catch {
            throw PluginError.manifestInvalid(Self.describe(error))
        }
        try validate(m)
        return m
    }

    static func describe(_ e: Error) -> String {
        switch e {
        case let e as DecodingError: return e.place
        default: return e.localizedDescription
        }
    }
}
