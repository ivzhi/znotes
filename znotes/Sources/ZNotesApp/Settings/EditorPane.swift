import AppKit
import ZNotesCore

extension SettingsSection {
    static var editor: SettingsSection {
        SettingsSection(id: .editor, title: L("Редактор", "Editor", note: "section of the settings window")) { app in
            let widths = AppSettings.tabWidths, margins = AppSettings.textMargins
            let characters = AppSettings.markdownWidthsInCharacters, percent = AppSettings.markdownWidthsInPercent
            return SettingsPane(rows: [
                CheckboxRow(app, "wrapLines", L("Перенос строк", "Wrap Lines")),
                CheckboxRow(app, "showLineNumbers", L("Номера строк", "Line Numbers")),
                NumberRow(app, "textMargin", L("Поля слева и справа", "Left and Right Margins"),
                          range: Double(margins.lowerBound)...Double(margins.upperBound), isWhole: true),
                CheckboxRow(app, "limitMarkdownWidth", L("Ограничивать ширину текста в Markdown", "Limit Text Width in Markdown")),
                PopUpRow(app, "markdownWidthUnit", L("Ширина текста в Markdown", "Text Width in Markdown"),
                         choices: [(.string("characters"), L("В знаках", "In characters", note: "unit of the text width in Markdown")),
                                   (.string("percent"), L("В процентах от ширины окна", "In percent of the window width", note: "unit of the text width in Markdown"))]),
                NumberRow(app, "markdownWidthCharacters", L("Знаков в строке Markdown", "Characters per Line in Markdown"),
                          range: Double(characters.lowerBound)...Double(characters.upperBound), isWhole: true),
                NumberRow(app, "markdownWidthPercent", L("Ширина текста в Markdown, %", "Text Width in Markdown, %"),
                          range: Double(percent.lowerBound)...Double(percent.upperBound), isWhole: true),
                CheckboxRow(app, "showInvisibles", L("Непечатные символы", "Show Invisibles")),
                CheckboxRow(app, "highlightCurrentLine", L("Подсветка текущей строки", "Highlight Current Line")),
                CheckboxRow(app, "highlightBrackets", L("Подсветка парных скобок", "Highlight Matching Brackets")),
                CheckboxRow(app, "syntaxHighlighting", L("Подсветка синтаксиса", "Syntax Highlighting")),
                CheckboxRow(app, "indentWithSpaces", L("Отступ пробелами по умолчанию", "Indent with Spaces by Default")),
                NumberRow(app, "tabWidth", L("Ширина табуляции", "Tab Width"), range: Double(widths.lowerBound)...Double(widths.upperBound),
                          isWhole: true),
                PopUpRow(app, "defaultEncoding", L("Кодировка", "Encoding"),
                         choices: TextEncoding.allCases.map { (.string($0.rawValue), $0.displayName) }),
                PopUpRow(app, "defaultLineEnding", L("Переводы строк", "Line Endings"),
                         choices: LineEnding.allCases.map { (.string($0.rawValue), $0.displayName) }),
                CheckboxRow(app, "continueLists", L("Продолжать списки по Enter", "Continue lists on Enter")),
                CheckboxRow(app, "validateJSON", L("Проверять JSON при наборе", "Check JSON While Typing")),
                CheckboxRow(app, "autoComplete", L("Дополнять при наборе", "Complete While Typing")),
                CheckboxRow(app, "closeHTMLTags", L("Закрывать HTML-теги", "Close HTML Tags")),
                CheckboxRow(app, "surroundSelection", L("Окружать выделение скобками и кавычками", "Surround Selection with Brackets and Quotes")),
                CheckboxRow(app, "searchSpecialCharacters", L("Спецсимволы в поиске", "Escapes in search")),
            ])
        }
    }
}
