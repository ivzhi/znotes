import AppKit
import ZNotesCore
import ZNotesPlugins

/// Language plugins in the app: the list of languages, what the plugin manager says about them, warnings.
extension PluginHost {
    var store: PluginStore { runtime.store }

    /// Reads the language plugins again: after a change, and before the settings or the plugin manager are shown.
    func refreshLanguages() {
        languageStatuses = store.languageStatuses()
        var names: [LanguageTag: String] = [:]
        for r in store.records where languageStatuses[r.id] == .active {
            guard let tag = r.languageTag, let m = try? ManifestValidator.read(folder: store.directory(of: r)) else { continue }
            let name = m.name.value(tag).trimmingCharacters(in: .whitespacesAndNewlines)
            names[tag] = name.isEmpty ? InterfaceLanguage.ownName(tag) : name
        }
        guard names != InterfaceLanguage.fromPlugins else { return }
        InterfaceLanguage.fromPlugins = names
        app.settingsWindow?.sync()
    }

    /// The language of the next launch.
    private var nextLanguage: LanguageTag { InterfaceLanguage.resolve(setting: app.settings.language) }

    /// Changes the set of plugins; offers a restart when that changes the language of the next launch.
    func changingPlugins(_ change: () throws -> Void) rethrows {
        refreshLanguages()
        let before = nextLanguage
        defer {
            refreshLanguages()
            // Later: the windows show the change first.
            if nextLanguage != before { DispatchQueue.main.async { [weak app] in app?.offerRestartForLanguage() } }
        }
        try change()
    }

    /// Enables or disables a language plugin. False: the user changed their mind.
    func setLanguageEnabled(_ r: PluginRecord, _ on: Bool, in window: NSWindow?) -> Bool {
        refreshLanguages()
        if !on, r.enabled, let warning = languageWarning(without: r) {
            let name = pluginName(r)
            let alert = NSAlert()
            alert.messageText = L("Выключить языковой плагин «\(name)»?", "Disable the language plugin “\(name)”?")
            alert.informativeText = warning
            alert.addButton(withTitle: L("Выключить", "Disable"))
            alert.addButton(withTitle: L("Отмена", "Cancel"))
            guard Alerts.present(id: "languagePluginOff", alert) == .alertFirstButtonReturn else { return false }
        }
        changingPlugins { store.setEnabled(r.id, on) }
        if case .broken(let error)? = languageStatuses[r.id] { report(error.message.text(in: runtime.language), in: window) }
        return true
    }

    /// What disabling or removing the plugin changes for the user; nil: its language is neither chosen nor in use, or
    /// another plugin gives it anyway.
    func languageWarning(without r: PluginRecord) -> String? {
        guard let tag = r.languageTag else { return nil }
        let chosen = LanguageTag(app.settings.language) == tag
        let inUse = InterfaceLanguage.choice?.plugin?.id == r.id
        guard inUse || languageStatuses[r.id] == .active && (chosen || nextLanguage == tag) else { return nil }
        let broken = languageStatuses.filter { if case .broken = $0.value { true } else { false } }.map(\.key)
        let left = InterfaceLanguage.base + store.languageProviders(except: Set(broken + [r.id])).keys
        let next = InterfaceLanguage.resolve(setting: app.settings.language, available: left)
        if next == tag {
            return L("После перезапуска znotes возьмёт тексты из другого плагина этого языка.",
                     "After a restart znotes will take the texts from another plugin for this language.")
        }
        let name = InterfaceLanguage.name(next)
        let change = L("После перезапуска язык znotes будет другим: \(name).", "After a restart znotes will be in another language: \(name).")
        guard chosen else { return change }
        return change + "\n\n" + L("Выбор языка в настройках сохранится и снова начнёт действовать, когда плагин появится.",
                                   "Your choice of the language is kept in the settings and works again when the plugin is back.")
    }

    func pluginName(_ r: PluginRecord) -> String {
        let manifest = runtime.instances[r.id]?.manifest ?? (try? ManifestValidator.read(folder: store.directory(of: r)))
        return manifest.map { runtime.text($0.name, of: r) } ?? r.id
    }

    // MARK: Plugin manager

    /// The second line in the list of plugins.
    func languageStatusText(_ r: PluginRecord) -> String {
        switch languageStatuses[r.id] {
        case .active?: return L("включён", "enabled")
        case .overridden?, .base?: return L("не действует", "not in use")
        case .broken?: return L("ошибка", "error")
        case .off?, nil: return L("выключен", "disabled")
        }
    }

    /// What the manager tells about a language plugin besides what every plugin has.
    func languageDetails(_ r: PluginRecord) -> [String] {
        let code = r.language ?? ""
        var lines = [L("Языковой плагин: только тексты, без кода", "Language plugin: only texts, no code"),
                     L("Код языка: \(code)", "Language code: \(code)")]
        switch languageStatuses[r.id] {
        case .overridden(let id)?:
            let name = store.record(id).map(pluginName) ?? id
            lines.append(L("Не действует: для этого языка используется плагин «\(name)» (\(id)). Чтобы использовать этот, выключите тот.",
                           "Not in use: the plugin “\(name)” (\(id)) is used for this language. Disable that one to use this one."))
        case .base?:
            lines.append(L("Не действует: этот язык встроен в znotes, плагин его не заменяет.",
                           "Not in use: this language is built into znotes, a plugin does not replace it."))
        case .broken(let error)?:
            let reason = error.message.text(in: runtime.language)
            lines.append(L("Ошибка: \(reason)", "Error: \(reason)"))
        case .active?:
            if r.languageTag == nextLanguage, InterfaceLanguage.choice?.plugin?.directory != r.directory {
                lines.append(L("Начнёт действовать после перезапуска znotes.", "Takes effect after znotes is restarted."))
            }
        case .off?, nil: break
        }
        return lines
    }

    /// How much of znotes the plugin translates, and what it does not. Empty: everything.
    func translationDetails(_ r: PluginRecord) -> [String] {
        guard r.language != nil, let template = PluginStore.readTemplate(), let catalog = try? store.catalog(of: r) else { return [] }
        let (total, missing) = catalog.untranslated(of: template)
        guard !missing.isEmpty else { return [] }
        let done = total - missing.count
        let percent = done * 100 / total
        return [L("Перевод неполный: переведено меток \(done) из \(total) (\(percent)%). Остальные показываются на английском:",
                  "The translation is incomplete: texts translated: \(done) of \(total) (\(percent)%). The others are shown in English:")]
            + missing.map { m in
                let key = m.key.replacingOccurrences(of: "\n", with: "\\n")
                return "  • " + (m.plugin.map { "\($0): " } ?? "") + key
            }
    }

    /// "Save Translation Template…" of the plugin manager.
    func saveTranslationTemplate(in window: NSWindow?) {
        guard let window else { return }
        let panel = NSSavePanel.make()
        panel.nameFieldStringValue = "znotes-translation"
        panel.prompt = L("Сохранить", "Save")
        panel.message = L("В этой папке будут plugin.json и strings.json", "plugin.json and strings.json will be put into this folder")
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            self?.saveTranslationTemplate(to: url, in: window)
        }
    }

    func saveTranslationTemplate(to folder: URL, in window: NSWindow?) {
        do {
            try PluginStore.saveTemplate(to: folder)
        } catch {
            report(error.message.text(in: runtime.language), in: window)
        }
    }
}
