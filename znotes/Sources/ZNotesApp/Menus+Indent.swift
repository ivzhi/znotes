import AppKit
import ZNotesCore

/// Per-tab indent commands (View › Indent, and the indent button in the status bar). Handled by `AppController`
/// on the active tab. The tag of "set" items is 0 for a tab character, otherwise the number of spaces.
@objc protocol ZNotesIndentActions {
    @objc optional func setIndentStyle(_ sender: Any?)
    @objc optional func convertIndentToSpaces(_ sender: Any?)
    @objc optional func convertIndentToTabs(_ sender: Any?)
}

extension IndentStyle {
    /// Menu tag: 0 for tabs, else the number of spaces.
    var menuTag: Int { spaceCount ?? 0 }

    init(menuTag: Int) { self = menuTag == 0 ? .tabs : .spaces(menuTag) }

    /// Status bar text: "Пробелы: 4" / "Табуляция".
    var statusTitle: String {
        switch self {
        case .tabs: return L("Табуляция", "Tabs", note: "indentation with tab characters, not the tabs of the window")
        case .spaces(let n): return L("Пробелы: \(n)", "Spaces: \(n)")
        }
    }
}

enum IndentMenu {
    /// Entries shared by the View menu and the status bar button.
    static func items() -> [NSMenuItem] {
        func entry(_ title: String, _ action: String, tag: Int = 0) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: Selector(action), keyEquivalent: "")
            i.tag = tag
            return i
        }
        var out = [entry(L("Табуляция", "Tabs", note: "indentation with tab characters, not the tabs of the window"), "setIndentStyle:", tag: 0)]
        out += IndentStyle.spaceWidths.map { entry(L("Пробелы: \($0)", "Spaces: \($0)"), "setIndentStyle:", tag: $0) }
        out.append(.separator())
        out.append(entry(L("Отступы → в пробелы", "Indentation → Spaces"), "convertIndentToSpaces:"))
        out.append(entry(L("Отступы → в табуляцию", "Indentation → Tabs"), "convertIndentToTabs:"))
        return out
    }

    static func viewMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: L("Отступы вкладки", "Tab Indentation"), action: nil, keyEquivalent: "")
        let m = NSMenu(title: parent.title)
        items().forEach(m.addItem)
        parent.submenu = m
        return parent
    }
}

extension AppController {
    private var indentDocument: Document? { keyWindowController?.activeDocument }

    @objc func setIndentStyle(_ sender: Any?) {
        guard let doc = indentDocument, let tag = (sender as? NSMenuItem)?.tag, tag >= 0, tag <= 16 else { return }
        doc.indentOverride = IndentStyle(menuTag: tag)
        doc.editor?.refreshIndent()
    }

    @objc func convertIndentToSpaces(_ sender: Any?) {
        guard let doc = indentDocument, let editor = doc.editor else { return }
        let width = editor.indent.spaceCount ?? effectiveSettings.tabWidth
        let target = IndentStyle.spaces(width)
        editor.textView.convertIndentation(to: target)
        doc.indentOverride = target
        editor.refreshIndent()
    }

    @objc func convertIndentToTabs(_ sender: Any?) {
        guard let doc = indentDocument, let editor = doc.editor else { return }
        editor.textView.convertIndentation(to: .tabs)
        doc.indentOverride = .tabs
        editor.refreshIndent()
    }

    /// Menu validation of the indent commands; nil when `item` is not one of them.
    func validateIndentItem(_ item: NSMenuItem) -> Bool? {
        switch item.action {
        case #selector(ZNotesIndentActions.setIndentStyle(_:)):
            let current = indentDocument?.editor?.indent
            item.state = current == IndentStyle(menuTag: item.tag) ? .on : .off
            return indentDocument?.editor != nil
        case #selector(ZNotesIndentActions.convertIndentToSpaces(_:)), #selector(ZNotesIndentActions.convertIndentToTabs(_:)):
            return indentDocument?.editor != nil
        default:
            return nil
        }
    }
}
