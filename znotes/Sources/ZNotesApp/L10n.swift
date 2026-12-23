import Foundation

/// Two interface languages: Russian when the user's first preferred language is Russian, English otherwise.
enum L10n {
    static let isRussian: Bool = {
        if let forced = ProcessInfo.processInfo.environment["ZNOTES_LANG"] { return forced.hasPrefix("ru") }
        return (Locale.preferredLanguages.first ?? "en").hasPrefix("ru")
    }()
}

@inline(__always)
func L(_ ru: String, _ en: String) -> String { L10n.isRussian ? ru : en }
