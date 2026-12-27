import AppKit
import ZNotesCore

extension SettingsSection {
    static var tree: SettingsSection {
        SettingsSection(id: .tree, title: L("Дерево папок", "Folder Tree")) { app in
            let sizes = TreeModel.pageSizes
            return SettingsPane(rows: [
                CheckboxRow(app, "showHiddenFiles", L("Показывать скрытые файлы", "Show hidden files")),
                NumberRow(app, "treePageSize", L("Файлов на странице", "Files per page", note: "settings of the folder tree"),
                          range: Double(sizes.lowerBound)...Double(sizes.upperBound), step: 10, isWhole: true),
                PopUpRow(app, "treeSort", L("Сортировать файлы", "Sort Files By"),
                         choices: TreeSort.allCases.map { (.string($0.rawValue), TreeViewOptions.title($0)) }),
                CheckboxListRow(app, "treeColumns", L("Колонки", "Columns"),
                                choices: TreeColumn.allCases.map { ($0.rawValue, TreeColumns.title($0)) }),
                DateFormatRow(app, "treeDateFormat", L("Формат даты", "Date Format", note: "settings of the folder tree: how its columns show dates")),
            ])
        }
    }
}

/// A format such as YYYY-MM-DD; empty is the one of macOS.
final class DateFormatRow: TextRow {
    init(_ app: AppController, _ id: String, _ title: String) {
        let field = NSTextField()
        super.init(app, id, title, field: field,
                   note: L("Пусто — как в системе. Год — YYYY или YY, месяц — MM или M, день — DD или D.",
                           "Empty: the same as in the system. Year: YYYY or YY, month: MM or M, day: DD or D.",
                           note: "format of dates; the letters Y, M and D stay as they are"))
        field.widthAnchor.constraint(equalToConstant: 160).isActive = true
    }

    override func show(_ value: JSONValue, finished: Bool) {
        field.placeholderString = TreeColumns.day(Date(), .system)
        super.show(value, finished: finished)
        // Written by hand into settings.json.
        if !isRefused, let text = value.stringValue, TreeDateFormat(setting: text) == nil { setMessage(Self.unknown) }
    }

    override func text(of value: JSONValue) -> String {
        value.stringValue.flatMap { $0 == TreeDateFormat.systemSetting ? nil : $0 } ?? ""
    }

    override func input(_ text: String) -> Input {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return .value(.string(TreeDateFormat.systemSetting)) }
        return TreeDateFormat(setting: text) == nil ? .wrong(Self.wrongFormat) : .value(.string(text))
    }

    private static var wrongFormat: String {
        L("Не сохранено. Нужны год, месяц и день, например YYYY-MM-DD.", "Not saved. Enter a year, a month and a day, such as YYYY-MM-DD.",
          note: "format of dates; the letters Y, M and D stay as they are")
    }

    override func showEveryText() {
        super.showEveryText()
        refuse(Self.wrongFormat)
    }

    private static var unknown: String {
        L("Формат не распознан, используется системный.", "The format is not recognized; the system one is used.", note: "format of dates")
    }
}
