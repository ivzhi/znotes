import AppKit
import ZNotesCore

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

/// A panel does not become the main window, so menu commands keep reaching the document window behind it.
final class SettingsPanel: NSPanel {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // The layout's own answer for ⌘ and this key: the event's characters are "ц" in a Russian layout, and
        // "Ц" in "Russian – PC" with Caps Lock.
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command,
           event.characters(byApplyingModifiers: .command) == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

/// "Settings…" (⌘,): the language, the two fonts and their size, the folder tree. The rest of the settings is edited in the
/// file. The controls show the settings in effect and are off while settings.json cannot be read.
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private unowned let app: AppController
    let languagePopUp = NSPopUpButton()
    let textFontPopUp = NSPopUpButton()
    let monoFontPopUp = NSPopUpButton()
    let sizeField = NSTextField()
    let sizeStepper = NSStepper()
    let textFontWarning = NSTextField(wrappingLabelWithString: "")
    let monoFontWarning = NSTextField(wrappingLabelWithString: "")
    let hiddenFilesBox = NSButton(checkboxWithTitle: L("Показывать скрытые файлы", "Show hidden files"), target: nil, action: nil)
    let pageSizeField = NSTextField()
    let pageSizeStepper = NSStepper()
    let unreadableWarning = NSTextField(wrappingLabelWithString: "")
    let openFileButton = NSButton()
    /// What `sync` has put into a field: any other text there was typed by the user.
    private var shown: [NSTextField: String] = [:]
    /// Read once, when the window is created.
    private let textFonts = FontCatalog.installed(monospacedOnly: false)
    private let monoFonts = FontCatalog.installed(monospacedOnly: true)

    init(app: AppController) {
        self.app = app
        let panel = SettingsPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 220),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: true)
        panel.title = L("Настройки", "Settings")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        super.init(window: panel)
        panel.delegate = self
        build()
        panel.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        func label(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.alignment = .right
            return l
        }
        let languageTitle = L("Язык", "Language")
        let textTitle = L("Основной шрифт", "Main font")
        let monoTitle = L("Моноширинный шрифт", "Monospaced font")
        let sizeTitle = L("Размер", "Size")
        languagePopUp.setAccessibilityLabel(languageTitle)
        textFontPopUp.setAccessibilityLabel(textTitle)
        monoFontPopUp.setAccessibilityLabel(monoTitle)
        sizeField.setAccessibilityLabel(sizeTitle)
        sizeStepper.setAccessibilityLabel(sizeTitle)
        for popUp in [languagePopUp, textFontPopUp, monoFontPopUp] {
            popUp.target = self
            popUp.action = popUp === languagePopUp ? #selector(languageChosen(_:)) : #selector(fontChosen(_:))
            popUp.widthAnchor.constraint(equalToConstant: 250).isActive = true
        }
        sizeField.alignment = .right
        sizeField.widthAnchor.constraint(equalToConstant: 50).isActive = true
        sizeField.target = self
        sizeField.action = #selector(sizeTyped(_:))
        sizeField.cell?.sendsActionOnEndEditing = true
        sizeStepper.minValue = FontSettings.sizeRange.lowerBound
        sizeStepper.maxValue = FontSettings.sizeRange.upperBound
        sizeStepper.increment = 1
        sizeStepper.valueWraps = false
        sizeStepper.target = self
        sizeStepper.action = #selector(sizeStepped(_:))
        for warning in [textFontWarning, monoFontWarning, unreadableWarning] {
            warning.textColor = .systemRed
            warning.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            warning.preferredMaxLayoutWidth = 250
        }
        hiddenFilesBox.target = self
        hiddenFilesBox.action = #selector(hiddenFilesClicked(_:))
        let treeTitle = L("Дерево папок", "Folder Tree")
        let pageTitle = L("Файлов на странице", "Files per page", note: "settings of the folder tree")
        hiddenFilesBox.setAccessibilityHelp(treeTitle)
        pageSizeField.setAccessibilityLabel(pageTitle)
        pageSizeStepper.setAccessibilityLabel(pageTitle)
        pageSizeField.alignment = .right
        pageSizeField.widthAnchor.constraint(equalToConstant: 50).isActive = true
        pageSizeField.target = self
        pageSizeField.action = #selector(pageSizeTyped(_:))
        pageSizeField.cell?.sendsActionOnEndEditing = true
        pageSizeStepper.minValue = Double(TreeModel.pageSizes.lowerBound)
        pageSizeStepper.maxValue = Double(TreeModel.pageSizes.upperBound)
        pageSizeStepper.increment = 10
        pageSizeStepper.valueWraps = false
        pageSizeStepper.target = self
        pageSizeStepper.action = #selector(pageSizeStepped(_:))
        unreadableWarning.stringValue = AppController.unreadableSettingsMessage
        openFileButton.title = L("Открыть settings.json", "Open settings.json")
        openFileButton.bezelStyle = .rounded
        openFileButton.target = self
        openFileButton.action = #selector(openFile(_:))

        let size = NSStackView(views: [sizeField, sizeStepper])
        size.spacing = 4
        let range = NSTextField(labelWithString: "\(TreeModel.pageSizes.lowerBound)–\(TreeModel.pageSizes.upperBound)")
        range.textColor = .secondaryLabelColor
        let pageSize = NSStackView(views: [pageSizeField, pageSizeStepper, range])
        pageSize.spacing = 4
        let grid = NSGridView(views: [
            [label(languageTitle), languagePopUp],
            [label(textTitle), textFontPopUp],
            [NSGridCell.emptyContentView, textFontWarning],
            [label(monoTitle), monoFontPopUp],
            [NSGridCell.emptyContentView, monoFontWarning],
            [label(sizeTitle), size],
            [label(treeTitle), hiddenFilesBox],
            [label(pageTitle), pageSize],
            [NSGridCell.emptyContentView, unreadableWarning],
            [NSGridCell.emptyContentView, openFileButton],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        for row in [0, 1, 3, 6] { grid.row(at: row).rowAlignment = .firstBaseline }
        grid.row(at: 5).yPlacement = .center
        grid.row(at: 6).topPadding = 12
        grid.row(at: 7).yPlacement = .center
        grid.row(at: 8).topPadding = 12
        grid.row(at: 9).topPadding = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
        ])
        window?.contentView = content
    }

    /// Brings the controls to the settings in effect (also after the file was edited or a write failed). A field the user
    /// is typing in keeps the text, unless it is `finished`.
    func sync(finished: NSTextField? = nil) {
        let s = app.settings
        fillLanguages(current: s.language)
        fill(textFontPopUp, textFonts, current: s.textFontName, system: L("Системный", "System", context: "font"), warning: textFontWarning)
        fill(monoFontPopUp, monoFonts, current: s.fontName, system: L("Системный моноширинный", "System Monospaced"),
             warning: monoFontWarning)
        put(Self.format(s.fontSize), into: sizeField, finished: finished)
        sizeStepper.doubleValue = s.fontSize
        hiddenFilesBox.state = s.showHiddenFiles ? .on : .off
        put(String(s.treePageSize), into: pageSizeField, finished: finished)
        pageSizeStepper.integerValue = s.treePageSize
        let unreadable = app.settingsStore.isUnreadable
        for control in [languagePopUp, textFontPopUp, monoFontPopUp, sizeField, sizeStepper, hiddenFilesBox, pageSizeField, pageSizeStepper] as [NSControl]
        where control.isEnabled == unreadable { control.isEnabled = !unreadable }
        show(unreadableWarning, unreadable)
        window?.contentView?.layoutSubtreeIfNeeded()
        if let size = window?.contentView?.fittingSize { window?.setContentSize(size) }
    }

    /// Each language is written in itself. A chosen language that znotes does not have stays in the list, marked.
    private func fillLanguages(current: String) {
        var choices = [(value: InterfaceLanguage.system, title: L("Как в системе", "Same as System"))]
        choices += InterfaceLanguage.choices.map { ($0.code, InterfaceLanguage.name($0)) }
        var selected = 0
        if let tag = LanguageTag(current) {
            if let i = choices.firstIndex(where: { $0.value == tag.code }) {
                selected = i
            } else {
                let name = InterfaceLanguage.ownName(tag)
                selected = choices.count
                choices.append((current, L("\(name) (недоступен)", "\(name) (not available)", note: "A language")))
            }
        }
        languagePopUp.removeAllItems()
        for choice in choices {
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = choice.value
            languagePopUp.menu?.addItem(item)
        }
        languagePopUp.selectItem(at: selected)
    }

    private func fill(_ popUp: NSPopUpButton, _ fonts: [FontChoice], current: String?, system: String, warning: NSTextField) {
        var choices = [FontChoice(name: nil, title: system)] + fonts
        var selected = 0
        var missing: String?
        if let current, !current.isEmpty {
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
        popUp.removeAllItems()
        for choice in choices {
            // Not `addItem(withTitle:)`: it drops an earlier item with the same title.
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.representedObject = choice.name
            popUp.menu?.addItem(item)
        }
        popUp.selectItem(at: selected)
        warning.stringValue = missing.map {
            L("Шрифт «\($0)» не найден, используется системный.", "Font “\($0)” was not found; the system font is used.")
        } ?? ""
        show(warning, missing != nil)
    }

    private func show(_ warning: NSTextField, _ visible: Bool) {
        warning.isHidden = !visible
        // Hiding the view alone would leave an empty row.
        (warning.superview as? NSGridView)?.cell(for: warning)?.row?.isHidden = !visible
    }

    private func put(_ text: String, into field: NSTextField, finished: NSTextField?) {
        if field !== finished, let typed = field.currentEditor()?.string, typed != shown[field] { return }
        shown[field] = text
        if field.stringValue != text { field.stringValue = text }
    }

    /// The text the user has typed into the field; nil: there is nothing new to save.
    private func typed(in field: NSTextField) -> String? {
        guard field.stringValue != shown[field], !app.settingsStore.isUnreadable else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespaces)
    }

    private static func format(_ size: Double) -> String {
        Int(exactly: size).map(String.init)
            ?? String(size).replacingOccurrences(of: ".", with: L10n.locale.decimalSeparator ?? ".")
    }

    @objc private func languageChosen(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? String, value != app.settings.language else { return }
        app.setLanguage(value)
    }

    @objc private func fontChosen(_ sender: NSPopUpButton) {
        let name = sender.selectedItem?.representedObject as? String
        let monospaced = sender === monoFontPopUp
        guard name != (monospaced ? app.settings.fontName : app.settings.textFontName) else { return }
        app.setFontName(name, monospaced: monospaced)
    }

    @objc private func sizeTyped(_ sender: NSTextField) {
        if let text = typed(in: sender), let size = Double(text.replacingOccurrences(of: ",", with: ".")), size.isFinite {
            app.setBaseFontSize(size)
        }
        sync(finished: sender)
    }

    @objc private func sizeStepped(_ sender: NSStepper) {
        app.setBaseFontSize(sender.doubleValue)
        sync(finished: sizeField)
    }

    @objc private func hiddenFilesClicked(_ sender: NSButton) { app.setShowHiddenFiles(sender.state == .on) }

    @objc private func pageSizeTyped(_ sender: NSTextField) {
        if let text = typed(in: sender), let n = Double(text.replacingOccurrences(of: ",", with: ".")), n.isFinite {
            app.setTreePageSize(n)
        }
        sync(finished: sender)
    }

    @objc private func pageSizeStepped(_ sender: NSStepper) {
        app.setTreePageSize(sender.doubleValue)
        sync(finished: pageSizeField)
    }

    @objc private func openFile(_ sender: Any?) { app.openSettingsFile() }

    /// A size still being typed counts when the window is closed.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.makeFirstResponder(nil)
        return true
    }

    func windowWillClose(_ notification: Notification) { app.settingsStore.flush() }
}
