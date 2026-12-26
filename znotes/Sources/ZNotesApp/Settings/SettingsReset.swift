import AppKit
import ZNotesCore

/// "Reset Section" and "Reset All Settings…": the question says what will change, then the defaults are written at once.
/// There is no undo. Settings of plugins and unknown keys are not in the catalog and stay.
extension SettingsWindowController {
    static func changed(_ entries: [SettingsCatalog.Entry], in settings: AppSettings) -> [SettingsCatalog.Entry] {
        let json = SettingsCatalog.json(settings)
        return entries.filter { $0.isChanged(in: json) }
    }

    @objc func resetSection(_ sender: Any?) {
        endTyping() // a text still being typed counts: it is in the list, too
        let entries = pane(section).entriesToReset, changed = Self.changed(entries, in: app.settings)
        guard !changed.isEmpty, !app.settingsStore.isUnreadable, let title = sections.first(where: { $0.id == section })?.title else { return }
        let list = changed.map { "• " + name(of: $0) }.joined(separator: "\n") + lostRecentFiles(changed)
        let alert = NSAlert()
        alert.messageText = L("Сбросить раздел «\(title)»?", "Reset the section “\(title)”?")
        alert.informativeText = L("Значения по умолчанию получат:\n\(list)\n\nОтменить сброс нельзя.",
                                  "These will get their default values:\n\(list)\n\nThis cannot be undone.")
        reset(entries, changed: changed, asking: alert, id: "resetSection")
    }

    @objc func resetAll(_ sender: Any?) {
        endTyping()
        let changed = Self.changed(SettingsCatalog.entries, in: app.settings)
        guard !changed.isEmpty, !app.settingsStore.isUnreadable else { return }
        // A line for a section: there may be more than forty settings. One that has no section in the window yet has no title.
        let list = SettingsCatalog.Section.allCases.compactMap { id -> String? in
            let names = changed.filter { $0.section == id }.map(name(of:)).joined(separator: ", ")
            if names.isEmpty { return nil }
            return "• " + (sections.first { $0.id == id }.map { $0.title + ": " } ?? "") + names
        }.joined(separator: "\n") + lostRecentFiles(changed)
        let alert = NSAlert()
        alert.messageText = L("Сбросить все настройки?", "Reset all settings?")
        alert.informativeText = L("Значения по умолчанию получат:\n\(list)\n\nПлагины и их настройки не изменятся. Отменить сброс нельзя.",
                                  "These will get their default values:\n\(list)\n\nPlugins and their settings will not change. This cannot be undone.")
        reset(SettingsCatalog.entries, changed: changed, asking: alert, id: "resetAllSettings")
    }

    /// A shorter list of recent files loses its end for good: the name of the setting alone does not say so.
    private func lostRecentFiles(_ changed: [SettingsCatalog.Entry]) -> String {
        let lost = app.recent.paths.count - AppSettings().recentFilesLimit
        guard lost > 0, changed.contains(where: { $0.id == "recentFilesLimit" }) else { return "" }
        return "\n\n" + L("Из списка недавних файлов пропадут самые старые: \(lost).", "The oldest recent files will be removed from the list: \(lost).")
    }

    /// As the setting is called in the window; by its key when the window does not show it.
    private func name(of entry: SettingsCatalog.Entry) -> String {
        guard sections.contains(where: { $0.id == entry.section }) else { return entry.id }
        return pane(entry.section).rows.first { $0.entry == entry }?.fullName ?? entry.id
    }

    private func reset(_ entries: [SettingsCatalog.Entry], changed: [SettingsCatalog.Entry], asking alert: NSAlert, id: String) {
        alert.alertStyle = .warning
        lastResetQuestion = alert.informativeText
        alert.addButton(withTitle: L("Сбросить", "Reset")).hasDestructiveAction = true
        alert.addButton(withTitle: L("Отмена", "Cancel")).keyEquivalent = "\u{1b}"
        guard Alerts.present(id: id, alert) == .alertFirstButtonReturn else { return }
        // All of them, not only the changed ones: a wrong value in the file, which already acts as the default, goes too.
        let done = app.changeSettings(entries.map { ($0.path, $0.defaultValue) })
        syncAll()
        if done, changed.contains(where: { $0.id == "language" }) { app.offerRestartForLanguage() }
    }
}
