import AppKit
import ZNotesCore

extension SettingsSection {
    static var fonts: SettingsSection {
        SettingsSection(id: .fonts, title: L("Шрифты", "Fonts", note: "section of the settings window")) { app in
            let all = FontCatalog.installed(monospacedOnly: false), monospaced = FontCatalog.installed(monospacedOnly: true)
            let sizes = FontSettings.sizeRange
            return SettingsPane(rows: [
                FontRow(app, "textFontName", L("Основной шрифт", "Main font"), fonts: all, whenEmpty: L("Системный", "System", context: "font")),
                FontRow(app, "fontName", L("Моноширинный шрифт", "Monospaced font"), fonts: monospaced,
                        whenEmpty: L("Системный моноширинный", "System Monospaced")),
                NumberRow(app, "fontSize", L("Размер", "Size"), range: sizes, isWhole: false),
                FontRow(app, "terminal.fontName", L("Шрифт терминала", "Terminal font"), fonts: monospaced,
                        whenEmpty: L("Моноширинный шрифт редактора", "Monospaced Font of the Editor")),
                NumberRow(app, "terminal.fontSize", L("Размер в терминале", "Size in the terminal", note: "size of the font"), range: sizes,
                          isWhole: false, valueWhenEmpty: \.fontSize, note: L("Пусто — как в редакторе.", "Empty: the same as in the editor.")),
            ])
        }
    }
}

/// A font offered by the settings window.
struct FontChoice: Equatable {
    /// Value written to settings.json; nil is the system font.
    let name: String?
    let title: String
}

enum FontCatalog {
    /// One entry per installed family (its regular face), sorted by title.
    static func installed(monospacedOnly: Bool) -> [FontChoice] {
        let manager = NSFontManager.shared
        return manager.availableFontFamilies.compactMap { family -> FontChoice? in
            guard !family.hasPrefix("."), let members = manager.availableMembers(ofFontFamily: family) else { return nil }
            // A member is [PostScript name, face, weight, traits].
            func traits(_ m: [Any]) -> NSFontTraitMask { NSFontTraitMask(rawValue: (m[3] as? UInt) ?? 0) }
            let regular = members.first { ($0[2] as? Int) == 5 && !traits($0).contains(.italicFontMask) } ?? members.first
            guard let member = regular, let name = member[0] as? String else { return nil }
            if monospacedOnly, !traits(member).contains(.fixedPitchFontMask),
               NSFont(name: name, size: 13)?.isFixedPitch != true { return nil }
            return FontChoice(name: name, title: manager.localizedName(forFamily: family, face: nil))
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

/// The installed fonts and the one in use. A font that is not installed stays chosen, with a message.
final class FontRow: PopUpRow {
    private let fonts: [FontChoice]

    init(_ app: AppController, _ id: String, _ title: String, fonts: [FontChoice], whenEmpty: String) {
        self.fonts = [FontChoice(name: nil, title: whenEmpty)] + fonts
        super.init(app, id, title, choices: [])
    }

    override func show(_ value: JSONValue, finished: Bool) {
        var choices = fonts
        var selected = 0
        var missing: String?
        if let current = value.stringValue, !current.isEmpty {
            let font = NSFont(name: current, size: 13)
            // "Menlo" and "Menlo-Regular" are the same font; the value in the file is left as the user wrote it.
            if let i = choices.firstIndex(where: { $0.name == current })
                ?? font.flatMap({ f in choices.firstIndex { $0.name == f.fontName } }) {
                selected = i
                choices[i] = FontChoice(name: current, title: choices[i].title)
            } else {
                if font == nil { missing = current }
                let title = font?.displayName ?? L("\(current) (не найден)", "\(current) (not found)")
                selected = choices.count
                choices.append(FontChoice(name: current, title: title))
            }
        }
        fill(choices.map { ($0.name.map(JSONValue.string) ?? .null, $0.title) }, selected: selected)
        setMessage(missing.map(Self.notFound))
    }

    private static func notFound(_ name: String) -> String {
        L("Шрифт «\(name)» не найден, используется системный.", "Font “\(name)” was not found; the system font is used.")
    }

    override func showEveryText() {
        super.showEveryText()
        setMessage(fonts.last.map { Self.notFound($0.title) })
    }
}
