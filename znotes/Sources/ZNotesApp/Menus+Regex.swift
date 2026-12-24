import AppKit
import ZNotesCore

extension MenuBuilder {
    /// Search › Regular Expression Editor (⌃⌘R).
    static func regexEditorItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: L("Редактор регулярных выражений…", "Regular Expression Editor…"),
            action: #selector(MainWindowController.showRegexEditor(_:)), keyEquivalent: "r")
        item.keyEquivalentModifierMask = [.control, .command]
        return item
    }
}

extension MainWindowController {
    @objc func showRegexEditor(_ sender: Any?) { RegexWindowController.show(from: self) }
}
