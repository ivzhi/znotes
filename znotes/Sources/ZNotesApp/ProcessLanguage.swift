import AppKit
import ZNotesCore
import ZNotesPlugins

/// The language of what macOS shows inside znotes: standard menu items and buttons, the open and save panels, error texts.
enum ProcessLanguage {
    /// Sets the language for this process only; the settings of macOS and the files of the app stay as they are.
    /// Returns false when something had asked for the bundle's language earlier: then it cannot be changed any more.
    static func apply(_ language: LanguageTag) -> Bool {
        let defaults = UserDefaults.standard
        var args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        args["AppleLanguages"] = language == .english ? ["en"] : [language.code, "en"]
        // A language of a plugin. Only the languages in Info.plist are in the settings of macOS, and macOS uses only them
        // inside the app too: add this one, in memory.
        if let info = CFBundleGetInfoDictionary(CFBundleGetMainBundle()) as NSDictionary?,
           let declared = info[Self.languagesKey] as? [String], !declared.contains(language.code) {
            // The dictionary of the bundle itself, not a copy: macOS reads the languages from it. It has always been
            // mutable; if that changes, the texts of macOS stay in English.
            (info as? NSMutableDictionary)?[Self.languagesKey] = declared + [language.code]
            // The process of macOS that draws the open and save panels reads Info.plist on the disk, so the panel has to
            // live in this one. The key is not documented; `defaults write com.ivzhi.znotes NSUseRemoteSavePanel -bool YES`
            // brings the usual panel back.
            if defaults.object(forKey: Self.remotePanelKey) == nil { args[Self.remotePanelKey] = false }
        }
        defaults.setVolatileDomain(args, forName: UserDefaults.argumentDomain)
        return Bundle.main.preferredLocalizations.first == language.code
    }

    private static let languagesKey = "CFBundleLocalizations", remotePanelKey = "NSUseRemoteSavePanel"
}

extension NSSavePanel {
    /// `NSSavePanel()` is always drawn by another process; this one is where `ProcessLanguage` wants it.
    static func make() -> NSSavePanel {
        let selector = NSSelectorFromString("savePanel")
        guard NSSavePanel.responds(to: selector), let panel = NSSavePanel.perform(selector)?.takeUnretainedValue() else { return NSSavePanel() }
        // The class of a panel in this process only behaves like NSSavePanel and does not inherit from it: `as!` would crash.
        return unsafeBitCast(panel, to: NSSavePanel.self)
    }
}

extension InterfaceLanguage {
    /// macOS shows its texts in the language of the interface.
    private(set) nonisolated(unsafe) static var applied = false

    /// The language of this run and the plugin its texts came from. nil: not chosen at launch (unit tests).
    nonisolated(unsafe) static var choice: PluginStore.LanguageChoice?

    /// The plugins the language was chosen from, for the rest of the app: the disk is read once. nil: as `choice`.
    private(set) nonisolated(unsafe) static var store: PluginStore?

    /// Chooses the language of this run. Until `apply` nothing may touch `Locale.current`, `localizedDescription`,
    /// `Bundle.main.url(forResource:)` or AppKit: they may fix the language of the process.
    /// scripts/check-bundle-language.sh checks the result on the app.
    static func applyAtLaunch() {
        _ = SystemLanguages.atLaunch // before `apply` replaces the list
        var failure: Error?
        var setting: String?
        do { setting = try storedSetting() } catch { failure = error }
        let store = PluginStore()
        self.store = store
        let choice = store.chooseLanguage { resolve(setting: setting, available: $0) }
        self.choice = choice
        L10n.language = choice.language
        L10n.catalog = choice.catalog
        applied = ProcessLanguage.apply(L10n.language)
        if let failure { NSLog("znotes: cannot read the language from settings.json: %@", "\(failure)") }
        for (id, error) in choice.broken { NSLog("znotes: cannot use the language plugin %@: %@", id, error.message.text(in: .english)) }
        // An executable without a bundle (tests) has no languages to choose from.
        if !applied, Bundle.main.infoDictionary?["CFBundleLocalizations"] != nil {
            NSLog("znotes: texts of macOS stay in another language than %@", L10n.language.code)
        }
    }
}
