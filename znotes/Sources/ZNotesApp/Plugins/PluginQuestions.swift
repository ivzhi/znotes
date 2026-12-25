import AppKit
import ZNotesCore
import ZNotesPlugins

/// The windows that ask about plugins, and what a plugin may do. They are shown in the languages that come with znotes:
/// every text here is `LOwn` (scripts/l10n.py checks it), and names come from the plugin's own manifest.
enum PluginQuestions {
    static let nameLimit = 80, descriptionLimit = 500

    // MARK: Install

    static func install(_ c: PluginCandidate) -> NSAlert {
        let s = installSummary(c)
        return question(s.title, s.text, LOwn("Установить", "Install"), style: c.quarantined ? .critical : .warning)
    }

    /// What znotes says goes first, the words of the author last.
    static func installSummary(_ c: PluginCandidate) -> (title: String, text: String) {
        let m = c.manifest
        var lines: [String] = []
        if m.language != nil {
            lines.append(LOwn("Это перевод интерфейса: в плагине только тексты, кода нет.",
                              "This is a translation of the interface: the plugin has only texts and no code."))
        } else {
            lines.append(LOwn("Плагин работает с вашими правами, изоляции нет. Устанавливайте только плагины, которым доверяете.",
                              "The plugin runs with your permissions; there is no isolation. Install only plugins you trust."))
            if c.quarantined {
                lines.append(LOwn("⚠︎ Плагин скачан из интернета: znotes загрузит его код с вашими правами.",
                                  "⚠︎ The plugin was downloaded from the internet: znotes will load its code with your permissions."))
            }
        }
        if c.replaces != nil { lines.append(LOwn("Установленная версия будет заменена.", "The installed version will be replaced.")) }
        lines.append(LOwn("Версия: \(m.version)", "Version: \(m.version)"))
        if let language = m.language {
            lines.append(LOwn("Код языка: \(language.code)", "Language code: \(language.code)"))
        } else {
            lines.append(LOwn("API: v\(m.apiVersion)", "API: v\(m.apiVersion)"))
        }
        lines.append("id: \(m.id)")
        if !m.permissions.isEmpty {
            lines.append(LOwn("Разрешения:", "Permissions:") + "\n" + m.permissions.map { "• " + permission($0) }.joined(separator: "\n"))
        }
        if let d = m.description?.value(L10n.ownLanguage).oneLine(limit: descriptionLimit), !d.isEmpty {
            lines.append(LOwn("Описание от автора: \(d)", "Author's description: \(d)"))
        }
        // A language is called as it calls itself.
        let name = name(m, id: m.id, in: m.language ?? L10n.ownLanguage)
        let title = m.language != nil ? LOwn("Установить язык «\(name)»?", "Install the language “\(name)”?")
            : LOwn("Установить плагин «\(name)»?", "Install plugin “\(name)”?")
        return (title, lines.joined(separator: "\n\n"))
    }

    // MARK: After a crash

    static func crashed(name: String, hostTwice: Bool) -> String {
        hostTwice
            ? LOwn("Плагин «\(name)» выключен: znotes дважды подряд аварийно завершился, когда выполнял его запрос. Возможно, ошибка не в плагине.",
                   "Plugin “\(name)” was disabled: znotes crashed twice in a row while handling its request. The error may not be in the plugin.")
            : LOwn("Плагин «\(name)» выключен: в прошлый раз znotes аварийно завершился во время его работы.",
                   "Plugin “\(name)” was disabled: znotes crashed while it was running last time.")
    }

    /// The second button enables the plugin.
    static func enableAgain(message: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = LOwn("Вкладки восстановлены. Если плагин снова уронит znotes, он снова будет выключен.",
                                     "Tabs were restored. If the plugin crashes znotes again, it is disabled again.")
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: LOwn("Включить снова", "Enable Again"))
        return alert
    }

    // MARK: Disable and remove

    static func disableLanguage(name: String, warning: String) -> NSAlert {
        question(LOwn("Выключить языковой плагин «\(name)»?", "Disable the language plugin “\(name)”?"), warning, LOwn("Выключить", "Disable"))
    }

    static func remove(name: String, isLanguage: Bool, warning: String?) -> NSAlert {
        let what = isLanguage
            ? LOwn("Будут удалены файлы плагина.", "The plugin files will be removed.")
            : LOwn("Будут удалены файлы плагина, его настройки в settings.json и его состояние во вкладках.",
                   "The plugin files, its settings in settings.json and its per-tab state will be removed.")
        return question(LOwn("Удалить плагин «\(name)»?", "Remove plugin “\(name)”?"), [what, warning].compactMap { $0 }.joined(separator: "\n\n"),
                        LOwn("Удалить", "Remove"))
    }

    /// What changes without a language plugin.
    /// - next: name of the language znotes will be in; nil: the same one, from another plugin.
    /// - chosen: the language is chosen in the settings.
    static func languageWarning(next: String?, chosen: Bool) -> String {
        guard let name = next?.oneLine(limit: nameLimit) else {
            return LOwn("После перезапуска znotes возьмёт тексты из другого плагина этого языка.",
                        "After a restart znotes will take the texts from another plugin for this language.")
        }
        let change = LOwn("После перезапуска язык znotes будет другим: \(name).", "After a restart znotes will be in another language: \(name).")
        guard chosen else { return change }
        return change + "\n\n" + LOwn("Выбор языка в настройках сохранится и снова начнёт действовать, когда плагин появится.",
                                      "Your choice of the language is kept in the settings and works again when the plugin is back.")
    }

    // MARK: Parts

    /// The line of the plugin manager.
    static func permissions(_ m: PluginManifest) -> String {
        let list = m.permissions.isEmpty ? "—" : m.permissions.map(permission).joined(separator: ", ")
        return LOwn("Разрешения: \(list)", "Permissions: \(list)")
    }

    /// Not `PluginRuntime.text`: for a built-in plugin it takes the translation of the current language plugin.
    static func name(_ m: PluginManifest?, id: String, in language: LanguageTag = L10n.ownLanguage) -> String {
        let name = m?.name.value(language).oneLine(limit: nameLimit) ?? ""
        return name.isEmpty ? id : name
    }

    /// An unknown permission is shown as it is written in the manifest, marked and in quotes: these words are not znotes'.
    private static func permission(_ p: String) -> String {
        if let known = PluginManifest.permissionText(p) { return known }
        let name = p.oneLine(limit: nameLimit)
        return LOwn("неизвестное разрешение «\(name)»", "unknown permission “\(name)”")
    }

    /// The first button does it, the second one is “Cancel”.
    private static func question(_ title: String, _ text: String, _ action: String, style: NSAlert.Style = .warning) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = style
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: LOwn("Отмена", "Cancel"))
        return alert
    }
}
