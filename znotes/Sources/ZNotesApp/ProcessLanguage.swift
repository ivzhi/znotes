import AppKit
import ZNotesCore

/// The language of what macOS shows inside znotes: standard menu items and buttons, the open and save panels, error texts.
enum ProcessLanguage {
    /// Sets the language for this process only; the settings of macOS and the files of the app stay as they are.
    /// Returns false when something had asked for the bundle's language earlier: then it cannot be changed any more.
    static func apply(_ language: LanguageTag) -> Bool {
        let defaults = UserDefaults.standard
        var args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        args["AppleLanguages"] = language == .english ? ["en"] : [language.code, "en"]
        defaults.setVolatileDomain(args, forName: UserDefaults.argumentDomain)
        return Bundle.main.preferredLocalizations.first == language.code
    }
}

extension InterfaceLanguage {
    /// macOS shows its texts in the language of the interface.
    private(set) nonisolated(unsafe) static var applied = false

    /// Chooses the language of this run. Until `apply` nothing may touch `Locale.current`, `localizedDescription`,
    /// `Bundle.main.url(forResource:)` or AppKit: they may fix the language of the process.
    /// scripts/check-bundle-language.sh checks the result on the app.
    static func applyAtLaunch() {
        _ = SystemLanguages.atLaunch // before `apply` replaces the list
        var failure: Error?
        var setting: String?
        do { setting = try storedSetting() } catch { failure = error }
        L10n.language = resolve(setting: setting)
        applied = ProcessLanguage.apply(L10n.language)
        if let failure { NSLog("znotes: cannot read the language from settings.json: %@", "\(failure)") }
        // An executable without a bundle (tests) has no languages to choose from.
        if !applied, Bundle.main.infoDictionary?["CFBundleLocalizations"] != nil {
            NSLog("znotes: texts of macOS stay in another language than %@", L10n.language.code)
        }
    }
}
