import AppKit
import ZNotesCore

extension SettingsSection {
    static var general: SettingsSection {
        SettingsSection(id: .general, title: L("Основные", "General", note: "section of the settings window")) { app in
            let limits = AppSettings.recentFilesLimits
            return SettingsPane(rows: [
                LanguageRow(app),
                PopUpRow(app, "theme", L("Тема", "Theme"), choices: AppSettings.Theme.allCases.map { (.string($0.rawValue), title($0)) }),
                CheckboxRow(app, "askToSaveOnQuit", L("Спрашивать о сохранении при выходе", "Ask to save changes when quitting")),
                NumberRow(app, "recentFilesLimit", L("Недавних файлов", "Recent files", note: "how many of them the menu shows"),
                          range: Double(limits.lowerBound)...Double(limits.upperBound), isWhole: true),
                CheckboxRow(app, "showToolbar", L("Показывать панель кнопок", "Show the button bar")),
            ])
        }
    }

    private static func title(_ theme: AppSettings.Theme) -> String {
        switch theme {
        case .system: L("Как в системе", "System")
        case .light: L("Светлая", "Light")
        case .dark: L("Тёмная", "Dark")
        }
    }
}

/// Each language is written in itself. A chosen language that znotes does not have stays in the list, marked.
final class LanguageRow: PopUpRow {
    init(_ app: AppController) { super.init(app, "language", L("Язык", "Language"), choices: []) }

    override func show(_ value: JSONValue, finished: Bool) {
        var choices: [Choice] = [(.string(InterfaceLanguage.system), L("Как в системе", "Same as System"))]
        choices += InterfaceLanguage.choices.map { (.string($0.code), InterfaceLanguage.name($0)) }
        var selected = 0
        if let tag = value.stringValue.flatMap({ LanguageTag($0) }) {
            if let i = choices.firstIndex(where: { $0.value == .string(tag.code) }) {
                selected = i
            } else {
                let name = InterfaceLanguage.ownName(tag)
                selected = choices.count
                choices.append((value, L("\(name) (недоступен)", "\(name) (not available)", note: "A language")))
            }
        }
        fill(choices, selected: selected)
    }

    /// Also "Reset": the question about a restart is the same.
    override func write(_ value: JSONValue) {
        if let language = value.stringValue { app.setLanguage(language) }
    }
}
