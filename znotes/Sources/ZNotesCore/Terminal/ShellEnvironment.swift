import Foundation

/// The environment of a console shell, built explicitly: a GUI app inherits launchd's environment, and ours may
/// carry `ZNOTES_*` test variables that must not leak into the user's shell.
public enum ShellEnvironment {
    /// Taken from the app's environment when present.
    public static let passthroughKeys = ["HOME", "USER", "LOGNAME", "TMPDIR", "SSH_AUTH_SOCK", "__CF_USER_TEXT_ENCODING"]

    /// Main region of a language, for when the user's region has no locale of that language (`ru_ES`, `en_RU`).
    static let mainRegion: [String: String] = [
        "en": "US", "ru": "RU", "de": "DE", "fr": "FR", "es": "ES", "it": "IT", "pt": "BR", "ja": "JP", "zh": "CN",
        "ko": "KR", "uk": "UA", "pl": "PL", "nl": "NL", "sv": "SE", "tr": "TR", "cs": "CZ", "be": "BY", "kk": "KZ",
    ]

    public static let systemLocaleExists: (String) -> Bool = { name in
        FileManager.default.fileExists(atPath: "/usr/share/locale/\(name)")
    }

    /// `ru_RU.UTF-8` for "ru_RU". The locale must exist on the system, otherwise a UTF-8 `LC_CTYPE` is lost and Cyrillic
    /// breaks. Fallbacks: the language's main region, then `en_US.UTF-8`. `localeExists` takes names like `ru_RU.UTF-8`.
    public static func lang(forLocaleIdentifier id: String, localeExists: (String) -> Bool = systemLocaleExists) -> String {
        let base = id.split(separator: "@").first.map(String.init) ?? id
        let parts = base.replacingOccurrences(of: "-", with: "_").split(separator: "_")
        let fallback = "en_US.UTF-8"
        guard let lang = parts.first.map({ $0.lowercased() }), lang.count == 2 || lang.count == 3 else { return fallback }
        var candidates: [String] = []
        if parts.count >= 2, parts[1].count == 2, parts[1].allSatisfy({ $0.isLetter }) {
            candidates.append("\(lang)_\(parts[1].uppercased()).UTF-8")
        }
        if let main = mainRegion[lang] { candidates.append("\(lang)_\(main).UTF-8") }
        return candidates.first(where: localeExists) ?? fallback
    }

    /// `KEY=value` strings, sorted, ready for `execve`.
    public static func build(parent: [String: String], shellPath: String, localeIdentifier: String,
                             appVersion: String, overrides: [String: String],
                             localeExists: (String) -> Bool = systemLocaleExists) -> [String] {
        var env: [String: String] = [:]
        for k in passthroughKeys { if let v = parent[k] { env[k] = v } }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin" // /usr/libexec/path_helper extends it in login shells
        env["SHELL"] = shellPath
        env["LANG"] = lang(forLocaleIdentifier: localeIdentifier, localeExists: localeExists)
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "znotes"
        env["TERM_PROGRAM_VERSION"] = appVersion
        for (k, v) in overrides where !k.isEmpty && !k.contains("=") { env[k] = v }
        return env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    }
}
