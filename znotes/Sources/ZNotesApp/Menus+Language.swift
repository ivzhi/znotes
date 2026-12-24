import AppKit
import ZNotesCore

/// Language of the tab (View › Tab Language, and the button in the status bar). Handled by `AppController` on the active tab.
@objc protocol ZNotesLanguageActions {
    /// `representedObject` of the item: `LanguageChoice.token`; nil for "By Extension".
    @objc optional func setLanguage(_ sender: Any?)
}

enum LanguageMenu {
    static let plainTitle = L("Обычный текст", "Plain Text")

    /// Entries shared by the View menu and the status bar button.
    static func items() -> [NSMenuItem] {
        func entry(_ title: String, _ choice: LanguageChoice?) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: #selector(ZNotesLanguageActions.setLanguage(_:)), keyEquivalent: "")
            i.representedObject = choice?.token
            return i
        }
        return [entry(L("По расширению", "By Extension"), nil), entry(plainTitle, .plainText), .separator()]
            + SyntaxLanguage.all.map { entry($0.name, .language($0.id)) }
    }

    static func viewMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: L("Язык вкладки", "Tab Language"), action: nil, keyEquivalent: "")
        let m = NSMenu(title: parent.title)
        items().forEach(m.addItem)
        parent.submenu = m
        return parent
    }
}

extension AppController {
    @objc func setLanguage(_ sender: Any?) {
        guard let doc = keyWindowController?.activeDocument, let item = sender as? NSMenuItem else { return }
        doc.languageOverride = (item.representedObject as? String).flatMap(LanguageChoice.init(token:))
    }

    /// Menu validation of the language items; nil when `item` is not one of them.
    func validateLanguageItem(_ item: NSMenuItem) -> Bool? {
        guard item.action == #selector(ZNotesLanguageActions.setLanguage(_:)) else { return nil }
        let doc = keyWindowController?.activeDocument
        item.state = doc != nil && doc?.languageOverride?.token == item.representedObject as? String ? .on : .off
        return doc != nil
    }
}
