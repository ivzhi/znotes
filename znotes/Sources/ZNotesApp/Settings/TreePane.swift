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
            ])
        }
    }
}
