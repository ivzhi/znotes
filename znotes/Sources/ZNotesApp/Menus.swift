import AppKit
import ZNotesCore

/// Action selectors handled along the responder chain (window controller, then app delegate).
@objc protocol ZNotesActions {
    @objc optional func newDocument(_ sender: Any?)
    @objc optional func newWindow(_ sender: Any?)
    @objc optional func openDocument(_ sender: Any?)
    @objc optional func openRecent(_ sender: Any?)
    @objc optional func clearRecent(_ sender: Any?)
    @objc optional func saveDocument(_ sender: Any?)
    @objc optional func saveDocumentAs(_ sender: Any?)
    @objc optional func saveAllDocuments(_ sender: Any?)
    @objc optional func revertDocumentToSaved(_ sender: Any?)
    @objc optional func closeTab(_ sender: Any?)
    @objc optional func closeWindow(_ sender: Any?)
    @objc optional func reopenClosedTab(_ sender: Any?)
    @objc optional func showInFinder(_ sender: Any?)
    @objc optional func copyPath(_ sender: Any?)
    @objc optional func selectNextTab(_ sender: Any?)
    @objc optional func selectPreviousTab(_ sender: Any?)
    @objc optional func selectTabByNumber(_ sender: Any?)
    @objc optional func zoomIn(_ sender: Any?)
    @objc optional func zoomOut(_ sender: Any?)
    @objc optional func resetZoom(_ sender: Any?)
    @objc optional func goToLine(_ sender: Any?)
    @objc optional func setLineEnding(_ sender: Any?)
    @objc optional func convertLineEndings(_ sender: Any?)
    @objc optional func reinterpretEncoding(_ sender: Any?)
    @objc optional func convertEncoding(_ sender: Any?)
    @objc optional func toggleBOM(_ sender: Any?)
    @objc optional func showAbout(_ sender: Any?)
    @objc optional func showSettings(_ sender: Any?)
    @objc optional func toggleMonospacedFont(_ sender: Any?)
    @objc optional func showKeyboardShortcuts(_ sender: Any?)
    @objc optional func pasteAsPlainText(_ sender: Any?)
    // Editor (ZTextView)
    @objc optional func duplicateLine(_ sender: Any?)
    @objc optional func deleteLine(_ sender: Any?)
    @objc optional func moveLineUp(_ sender: Any?)
    @objc optional func moveLineDown(_ sender: Any?)
    @objc optional func indentLines(_ sender: Any?)
    @objc optional func outdentLines(_ sender: Any?)
    @objc optional func makeUpperCase(_ sender: Any?)
    @objc optional func makeLowerCase(_ sender: Any?)
    @objc optional func makeTitleCase(_ sender: Any?)
    @objc optional func invertCase(_ sender: Any?)
    // Find bar (window controller)
    @objc optional func showFindBar(_ sender: Any?)
    @objc optional func showReplaceBar(_ sender: Any?)
    @objc optional func findNextMatch(_ sender: Any?)
    @objc optional func findPreviousMatch(_ sender: Any?)
    @objc optional func replaceAllMatches(_ sender: Any?)
    @objc optional func useSelectionForFind(_ sender: Any?)
    // View settings (app controller)
    @objc optional func toggleInvisibles(_ sender: Any?)
    @objc optional func toggleWrapLines(_ sender: Any?)
    @objc optional func toggleMarkdownWidthLimit(_ sender: Any?)
    @objc optional func toggleToolbar(_ sender: Any?)
    @objc optional func toggleLineNumbers(_ sender: Any?)
    @objc optional func toggleCurrentLineHighlight(_ sender: Any?)
    @objc optional func toggleBracketHighlight(_ sender: Any?)
    @objc optional func toggleSyntaxHighlighting(_ sender: Any?)
    @objc optional func toggleIndentWithSpaces(_ sender: Any?)
    @objc optional func toggleJSONValidation(_ sender: Any?)
    @objc optional func toggleAutoCompletion(_ sender: Any?)
    @objc optional func toggleHTMLTagClosing(_ sender: Any?)
    @objc optional func toggleSurroundSelection(_ sender: Any?)
    @objc optional func setTabWidth(_ sender: Any?)
    @objc optional func setTheme(_ sender: Any?)
    @objc optional func toggleTree(_ sender: Any?)
    // Console (window controller / app controller)
    @objc optional func toggleConsole(_ sender: Any?)
    @objc optional func newConsoleTab(_ sender: Any?)
    @objc optional func closeConsoleTab(_ sender: Any?)
    @objc optional func openFolderInExternalTerminal(_ sender: Any?)
    @objc optional func selectTerminalShell(_ sender: Any?)
    @objc optional func selectExternalTerminal(_ sender: Any?)
}

enum Keys {
    static let up = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
    static let down = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
}

private func sel(_ name: String) -> Selector { Selector(name) }

private func item(_ title: String, _ action: String?, _ key: String = "",
                  _ mods: NSEvent.ModifierFlags = [.command], tag: Int = 0) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: action.map(sel), keyEquivalent: key)
    i.keyEquivalentModifierMask = key.isEmpty ? [] : mods
    i.tag = tag
    return i
}

private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
    let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    let m = NSMenu(title: title)
    items.forEach(m.addItem)
    parent.submenu = m
    return parent
}

enum MenuIDs {
    static let terminalShell = NSUserInterfaceItemIdentifier("terminalShell")
    static let externalTerminal = NSUserInterfaceItemIdentifier("externalTerminal")
    static let withoutWindows = NSUserInterfaceItemIdentifier("withoutWindows")
}

enum MenuTag {
    static let recentMenu = 9001
}

/// Builds the in-window menu (File / Edit / Search / View / Plugins / Help) and the minimal system menu bar.
enum MenuBuilder {
    static func inWindowMenus(recentMenuDelegate: NSMenuDelegate?) -> [NSMenu] {
        [fileMenu(recentMenuDelegate), editMenu(), searchMenu(), viewMenu(menuDelegate: recentMenuDelegate), pluginsMenu(), helpMenu()]
    }

    static func fileMenu(_ recentDelegate: NSMenuDelegate?) -> NSMenu {
        let m = NSMenu(title: L("Файл", "File"))
        m.addItem(item(L("Новый документ", "New Document"), "newDocument:", "n"))
        m.addItem(item(L("Новое окно", "New Window"), "newWindow:", "n", [.command, .shift]))
        m.addItem(item(L("Открыть…", "Open…"), "openDocument:", "o"))
        let recent = submenu(L("Недавние", "Open Recent"), [])
        recent.submenu?.delegate = recentDelegate
        recent.submenu?.identifier = NSUserInterfaceItemIdentifier("recent")
        recent.tag = MenuTag.recentMenu
        m.addItem(recent)
        m.addItem(item(L("Вернуть закрытую вкладку", "Reopen Closed Tab"), "reopenClosedTab:", "t", [.command, .shift]))
        m.addItem(.separator())
        m.addItem(item(L("Сохранить", "Save"), "saveDocument:", "s"))
        m.addItem(item(L("Сохранить как…", "Save As…"), "saveDocumentAs:", "s", [.command, .shift]))
        m.addItem(item(L("Сохранить все", "Save All"), "saveAllDocuments:", "s", [.command, .option]))
        m.addItem(item(L("Перечитать с диска", "Reload from Disk"), "revertDocumentToSaved:", "r", [.command, .option]))
        m.addItem(.separator())
        m.addItem(encodingMenu(title: L("Перечитать в кодировке", "Reopen with Encoding"), action: "reinterpretEncoding:"))
        m.addItem(encodingMenu(title: L("Сохранять в кодировке", "Save with Encoding"), action: "convertEncoding:"))
        m.addItem(item(L("Метка BOM", "Byte Order Mark"), "toggleBOM:"))
        m.addItem(submenu(L("Переводы строк", "Line Endings"), LineEnding.allCases.enumerated().map { i, e in
            item("\(e.displayName)", "setLineEnding:", tag: i)
        } + [.separator()] + LineEnding.allCases.enumerated().map { i, e in
            item(convertLineEndingsTitle(e), "convertLineEndings:", tag: i)
        }))
        m.addItem(.separator())
        m.addItem(item(L("Показать в Finder", "Reveal in Finder"), "showInFinder:", "r", [.command, .shift]))
        m.addItem(item(L("Открыть папку во внешнем терминале", "Open Folder in External Terminal"), "openFolderInExternalTerminal:", "t", [.command, .option]))
        m.addItem(item(L("Скопировать путь", "Copy Path"), "copyPath:", "c", [.command, .option]))
        m.addItem(.separator())
        m.addItem(item(L("Закрыть вкладку", "Close Tab"), "closeTab:", "w"))
        m.addItem(item(L("Закрыть окно", "Close Window"), "closeWindow:", "w", [.command, .shift]))
        m.addItem(item(L("Выход", "Quit", context: "menu"), "terminate:", "q"))
        return m
    }

    /// In the menu and in the status bar, under the choice of the kind for new lines.
    static func convertLineEndingsTitle(_ e: LineEnding) -> String {
        L("Привести весь файл к \(e.displayName)", "Convert Whole File to \(e.displayName)")
    }

    static func encodingMenu(title: String, action: String) -> NSMenuItem {
        submenu(title, TextEncoding.allCases.enumerated().map { i, e in item(e.displayName, action, tag: i) })
    }

    /// `lists`: with the List submenu. The system menu bar goes without it, so its shortcuts cannot change the
    /// document while a terminal has the focus.
    static func editMenu(lists: Bool = true) -> NSMenu {
        let m = NSMenu(title: L("Правка", "Edit"))
        m.addItem(item(L("Отменить", "Undo"), "undo:", "z"))
        m.addItem(item(L("Повторить", "Redo"), "redo:", "z", [.command, .shift]))
        m.addItem(.separator())
        m.addItem(item(L("Вырезать", "Cut"), "cut:", "x"))
        m.addItem(item(L("Копировать", "Copy"), "copy:", "c"))
        m.addItem(item(L("Вставить", "Paste"), "paste:", "v"))
        m.addItem(item(L("Вставить как текст", "Paste as Plain Text"), "pasteAsPlainText:", "v", [.command, .option, .shift]))
        m.addItem(item(L("Выделить всё", "Select All"), "selectAll:", "a"))
        m.addItem(.separator())
        m.addItem(item(L("Дублировать строку", "Duplicate Line"), "duplicateLine:", "d"))
        m.addItem(item(L("Удалить строку", "Delete Line"), "deleteLine:", "k", [.command, .shift]))
        m.addItem(item(L("Переместить строку вверх", "Move Line Up"), "moveLineUp:", Keys.up, [.command, .control]))
        m.addItem(item(L("Переместить строку вниз", "Move Line Down"), "moveLineDown:", Keys.down, [.command, .control]))
        m.addItem(item(L("Увеличить отступ", "Indent"), "indentLines:", "]"))
        m.addItem(item(L("Уменьшить отступ", "Outdent"), "outdentLines:", "["))
        m.addItem(submenu(L("Регистр", "Change Case"), [
            item(L("ВЕРХНИЙ", "UPPERCASE"), "makeUpperCase:", "u", [.command, .shift]),
            item(L("нижний", "lowercase"), "makeLowerCase:", "u", [.command, .option]),
            item(L("Каждое Слово С Заглавной", "Title Case"), "makeTitleCase:", "u", [.command, .control]),
            item(L("иНВЕРСИЯ рЕГИСТРА", "iNVERT cASE"), "invertCase:", "u", [.command, .control, .shift]),
        ]))
        if lists { m.addItem(listMenuItem()) }
        m.addItem(transformsMenu())
        m.addItem(jsonMenu())
        m.addItem(fixEncodingMenuItem())
        completionItems().forEach(m.addItem)
        return m
    }

    static func searchMenu() -> NSMenu {
        let m = NSMenu(title: L("Поиск", "Search"))
        m.addItem(item(L("Найти…", "Find…"), "showFindBar:", "f"))
        m.addItem(item(L("Заменить…", "Replace…"), "showReplaceBar:", "f", [.command, .option]))
        m.addItem(item(L("Найти далее", "Find Next"), "findNextMatch:", "g"))
        m.addItem(item(L("Найти ранее", "Find Previous"), "findPreviousMatch:", "g", [.command, .shift]))
        m.addItem(item(L("Заменить все", "Replace All"), "replaceAllMatches:", "g", [.command, .option]))
        m.addItem(item(L("Искать выделенное", "Use Selection for Find"), "useSelectionForFind:", "e"))
        m.addItem(regexEditorItem())
        m.addItem(dateCalculatorItem())
        m.addItem(.separator())
        m.addItem(item(L("Перейти к строке…", "Go to Line…"), "goToLine:", "l"))
        return m
    }

    static func viewMenu(menuDelegate: NSMenuDelegate? = nil) -> NSMenu {
        let m = NSMenu(title: L("Вид", "View", note: "a menu of the menu bar"))
        m.addItem(item(L("Следующая вкладка", "Next Tab"), "selectNextTab:", "\t", [.control]))
        m.addItem(item(L("Предыдущая вкладка", "Previous Tab"), "selectPreviousTab:", "\t", [.control, .shift]))
        m.addItem(submenu(L("Перейти к вкладке", "Go to Tab"), (1...9).map { n in
            item(n == 9 ? L("Последняя", "Last", note: "the last tab, in the menu of tabs") : L("Вкладка \(n)", "Tab \(n)"), "selectTabByNumber:", "\(n)", tag: n)
        }))
        m.addItem(.separator())
        m.addItem(item(L("Дерево папок", "Folder Tree"), "toggleTree:", "e", [.command, .shift]))
        m.addItem(terminalMenuItem(menuDelegate))
        m.addItem(.separator())
        m.addItem(item(L("Крупнее", "Zoom In"), "zoomIn:", "="))
        m.addItem(item(L("Мельче", "Zoom Out"), "zoomOut:", "-"))
        m.addItem(item(L("Обычный размер", "Actual Size"), "resetZoom:", "0"))
        m.addItem(.separator())
        m.addItem(item(L("Панель кнопок", "Button Bar"), "toggleToolbar:"))
        m.addItem(item(L("Моноширинный шрифт", "Monospaced Font"), "toggleMonospacedFont:"))
        m.addItem(item(L("Непечатные символы", "Show Invisibles"), "toggleInvisibles:", "i", [.command, .option]))
        m.addItem(item(L("Перенос строк", "Wrap Lines"), "toggleWrapLines:", "w", [.command, .option]))
        m.addItem(item(L("Ограничивать ширину текста в Markdown", "Limit Text Width in Markdown"), "toggleMarkdownWidthLimit:"))
        m.addItem(item(L("Номера строк", "Line Numbers"), "toggleLineNumbers:", "n", [.command, .option]))
        m.addItem(item(L("Подсветка текущей строки", "Highlight Current Line"), "toggleCurrentLineHighlight:"))
        m.addItem(item(L("Подсветка парных скобок", "Highlight Matching Brackets"), "toggleBracketHighlight:"))
        m.addItem(item(L("Подсветка синтаксиса", "Syntax Highlighting"), "toggleSyntaxHighlighting:"))
        m.addItem(.separator())
        m.addItem(LanguageMenu.viewMenuItem())
        m.addItem(IndentMenu.viewMenuItem())
        m.addItem(item(L("Отступ пробелами по умолчанию", "Indent with Spaces by Default"), "toggleIndentWithSpaces:"))
        m.addItem(submenu(L("Ширина табуляции", "Tab Width"), [2, 4, 8].map { n in item("\(n)", "setTabWidth:", tag: n) }))
        m.addItem(submenu(L("Тема", "Theme"), [
            item(L("Как в системе", "System"), "setTheme:", tag: 0),
            item(L("Светлая", "Light"), "setTheme:", tag: 1),
            item(L("Тёмная", "Dark"), "setTheme:", tag: 2),
        ]))
        m.addItem(.separator())
        m.addItem(item(L("Во весь экран", "Enter Full Screen"), "toggleFullScreen:", "f", [.command, .control]))
        return m
    }

    /// View › Terminal. The Shell and External Terminal submenus are filled when opened (see AppController).
    static func terminalMenuItem(_ delegate: NSMenuDelegate?) -> NSMenuItem {
        let shell = submenu(L("Shell для новых вкладок", "Shell for New Tabs"), [])
        shell.submenu?.identifier = MenuIDs.terminalShell
        shell.submenu?.delegate = delegate
        let ext = submenu(L("Внешний терминал", "External Terminal"), [])
        ext.submenu?.identifier = MenuIDs.externalTerminal
        ext.submenu?.delegate = delegate
        return submenu(L("Терминал", "Terminal"), [
            item(L("Показать или скрыть терминал", "Toggle Terminal"), "toggleConsole:", "`", [.control]),
            item(L("Новая вкладка терминала", "New Terminal Tab"), "newConsoleTab:", "`", [.control, .shift]),
            .separator(),
            shell,
            ext,
        ])
    }

    static let pluginsMenuID = NSUserInterfaceItemIdentifier("znotes.plugins")

    /// Rebuilt by PluginHost once plugins are loaded.
    static func pluginsMenu() -> NSMenu {
        let m = NSMenu(title: L("Плагины", "Plugins"))
        m.identifier = pluginsMenuID
        let none = NSMenuItem(title: L("Плагины не установлены", "No plugins installed"), action: nil, keyEquivalent: "")
        none.isEnabled = false
        m.addItem(none)
        m.autoenablesItems = false
        return m
    }

    static func helpMenu() -> NSMenu {
        let m = NSMenu(title: L("Справка", "Help"))
        m.addItem(item(L("Сочетания клавиш", "Keyboard Shortcuts"), "showKeyboardShortcuts:", "/"))
        m.addItem(item(L("О программе znotes", "About znotes"), "showAbout:"))
        return m
    }

    /// Minimal system menu bar: app menu, Edit (for system shortcuts and Services) and Window.
    /// `withoutWindows` gets ⌘N and ⌘⇧T while no window is open: the File menu is inside the windows.
    static func systemMainMenu(withoutWindows target: AnyObject? = nil) -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let app = NSMenu(title: "znotes")
        app.addItem(item(L("О программе znotes", "About znotes"), "showAbout:"))
        app.addItem(.separator())
        app.addItem(item(L("Настройки…", "Settings…"), "showSettings:", ","))
        app.addItem(.separator())
        let services = NSMenuItem(title: L("Службы", "Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu()
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        app.addItem(services)
        app.addItem(.separator())
        app.addItem(item(L("Скрыть znotes", "Hide znotes"), "hide:", "h"))
        app.addItem(item(L("Скрыть остальные", "Hide Others"), "hideOtherApplications:", "h", [.command, .option]))
        app.addItem(item(L("Показать все", "Show All"), "unhideAllApplications:"))
        app.addItem(.separator())
        app.addItem(item(L("Выйти из znotes", "Quit znotes"), "terminate:", "q"))
        if let target {
            for i in [item(L("Новый документ", "New Document"), "newDocument:", "n"),
                      item(L("Вернуть закрытую вкладку", "Reopen Closed Tab"), "reopenClosedTab:", "t", [.command, .shift])] {
                i.target = target
                i.identifier = MenuIDs.withoutWindows
                i.isHidden = true
                i.allowsKeyEquivalentWhenHidden = true
                app.addItem(i)
            }
        }
        appItem.submenu = app
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = editMenu(lists: false)
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: L("Окно", "Window"))
        window.addItem(item(L("Свернуть", "Minimize"), "performMiniaturize:", "m"))
        window.addItem(item(L("Изменить масштаб", "Zoom", note: "window menu: the standard macOS command that resizes the window"), "performZoom:"))
        window.addItem(.separator())
        window.addItem(item(L("Все окна — на передний план", "Bring All to Front"), "arrangeInFront:"))
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window
        return main
    }

    /// Plain-text list of every in-window command and its shortcut (Help → Keyboard Shortcuts).
    static func shortcutsText(_ menus: [NSMenu]) -> String {
        var lines: [String] = [L("Сочетания клавиш znotes", "znotes keyboard shortcuts"), ""]
        lines.append(L("Открыть меню с клавиатуры: F10 (меню «Файл»), ⌃⌥ + первая буква меню латиницей (F, E, S, V, P, H).",
                       "Open menus from the keyboard: F10 (File), ⌃⌥ + menu letter (F, E, S, V, P, H)."))
        lines.append(L("Блочное выделение: ⌥ + перетаскивание мышью или ⌥⇧ + стрелки. Набор, ⌫, ⌘C/⌘X/⌘V работают блоком.",
                       "Block selection: ⌥ + mouse drag or ⌥⇧ + arrow keys. Typing, ⌫, ⌘C/⌘X/⌘V work on the block."))
        lines.append(L("Несколько курсоров: ⌘ + щелчок. Esc снимает блок и лишние курсоры.",
                       "Multiple carets: ⌘ + click. Esc removes the block and extra carets."))
        lines.append("")
        func walk(_ menu: NSMenu, prefix: String) {
            for i in menu.items where !i.isSeparatorItem {
                if let sub = i.submenu {
                    walk(sub, prefix: prefix + i.title + " › ")
                } else if !i.keyEquivalent.isEmpty {
                    lines.append("  " + shortcutString(i).padding(toLength: 10, withPad: " ", startingAt: 0) + prefix + i.title)
                }
            }
        }
        for m in menus {
            lines.append(m.title)
            walk(m, prefix: "")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func shortcutString(_ i: NSMenuItem) -> String {
        var s = ""
        let m = i.keyEquivalentModifierMask
        if m.contains(.control) { s += "⌃" }
        if m.contains(.option) { s += "⌥" }
        if m.contains(.shift) { s += "⇧" }
        if m.contains(.command) { s += "⌘" }
        switch i.keyEquivalent {
        case "\t": s += "Tab"
        case "\u{8}": s += "⌫"
        case "\r": s += "↩"
        case Keys.up: s += "↑"
        case Keys.down: s += "↓"
        default: s += i.keyEquivalent.uppercased()
        }
        return s
    }
}
