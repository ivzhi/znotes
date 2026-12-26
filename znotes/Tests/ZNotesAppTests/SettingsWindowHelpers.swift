import AppKit
@testable import ZNotesApp
@testable import ZNotesCore

/// Controls of the settings window by the name of the setting. Each one opens its section first.
extension SettingsWindowController {
    func row(_ id: String) -> SettingsRow {
        let section = SettingsCatalog.entry(id)!.section
        show(section)
        return pane(section).rows.first { $0.entry.id == id }!
    }

    func popUp(_ id: String) -> NSPopUpButton { (row(id) as! PopUpRow).popUp }
    func field(_ id: String) -> NSTextField { (row(id) as! NumberRow).field }
    func checkbox(_ id: String) -> NSButton { row(id).controls[0] as! NSButton }

    /// As if the text was typed and Enter pressed.
    func type(_ text: String, into id: String) {
        let field = field(id)
        field.stringValue = text
        field.sendAction(field.action, to: field.target)
    }

    var languagePopUp: NSPopUpButton { popUp("language") }
    var textFontPopUp: NSPopUpButton { popUp("textFontName") }
    var monoFontPopUp: NSPopUpButton { popUp("fontName") }
    var sizeField: NSTextField { field("fontSize") }
}

extension NSPopUpButton {
    /// The value written to settings.json; nil is null.
    var chosenSetting: String? { (selectedItem?.representedObject as? JSONValue)?.stringValue }

    /// Nothing is chosen (false) when there is no such item.
    func chooseSetting(_ value: String?) -> Bool {
        guard let i = itemArray.firstIndex(where: { $0.representedObject as? JSONValue == (value.map(JSONValue.string) ?? .null) }) else { return false }
        selectItem(at: i)
        sendAction(action, to: target)
        return true
    }
}

extension AppController {
    func setSetting(_ id: String, _ value: JSONValue) { changeSettings([(SettingsCatalog.entry(id)!.path, value)]) }
}
