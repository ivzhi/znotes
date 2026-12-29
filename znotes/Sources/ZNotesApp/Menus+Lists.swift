import AppKit
import ZNotesCore

/// List commands (Edit › List and the button bar). Handled by the window controller on the editor of the active tab,
/// wherever the focus is.
@objc protocol ZNotesListActions {
    @objc func toggleChecklist(_ sender: Any?)
    @objc func toggleBulletedList(_ sender: Any?)
    @objc func toggleNumberedList(_ sender: Any?)
    @objc func toggleListItemDone(_ sender: Any?)
}

extension MenuBuilder {
    static func listMenuItem() -> NSMenuItem {
        let title = L("Список", "List")
        let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        func add(_ title: String, _ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).keyEquivalentModifierMask = modifiers
        }
        add(L("Чеклист", "Checklist"), #selector(ZNotesListActions.toggleChecklist(_:)), "9", [.command, .shift])
        add(L("Маркированный список", "Bulleted List"), #selector(ZNotesListActions.toggleBulletedList(_:)), "8", [.command, .shift])
        add(L("Нумерованный список", "Numbered List"), #selector(ZNotesListActions.toggleNumberedList(_:)), "7", [.command, .shift])
        menu.addItem(.separator())
        add(L("Отметить пункт", "Toggle Done"), #selector(ZNotesListActions.toggleListItemDone(_:)), "\r", [.command])
        root.submenu = menu
        return root
    }
}

extension MainWindowController: ZNotesListActions {
    /// nil: a panel stands in place of the text, there is no line to see.
    private var listTextView: ZTextView? { cover == nil ? activeDocument?.editor?.textView : nil }

    func toggleChecklist(_ sender: Any?) { listTextView?.performListCommand(.toggle(.checklist)) }
    func toggleBulletedList(_ sender: Any?) { listTextView?.performListCommand(.toggle(.bulleted)) }
    func toggleNumberedList(_ sender: Any?) { listTextView?.performListCommand(.toggle(.numbered)) }
    func toggleListItemDone(_ sender: Any?) { listTextView?.performListCommand(.toggleDone) }
}
