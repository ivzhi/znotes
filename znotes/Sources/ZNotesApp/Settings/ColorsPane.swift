import AppKit
import ZNotesCore

extension SettingsSection {
    static var colors: SettingsSection {
        SettingsSection(id: .colors, title: L("Цвета", "Colors", note: "section of the settings window")) { ColorsPane($0) }
    }
}

/// The colors of one theme at a time: a ready scheme, or each color on its own. The samples show both themes.
///
/// While a color moves in the color panel the samples follow it at once and the tabs at most every 100 ms.
final class ColorsPane: SettingsPane {
    private unowned let app: AppController
    /// The theme whose colors are changed here.
    private(set) var theme: ColorTheme
    let themeSwitch = NSSegmentedControl()
    let schemePopUp = NSPopUpButton()
    let samples: [ColorTheme: ColorSample]
    private let grids: [ColorTheme: NSGridView]
    private let rowsOfTheme: [ColorTheme: [ColorRow]]

    /// Changes that are shown here but are not in effect yet, by the name of the setting.
    private var drafts: [String: SettingsStore.Edit] = [:]
    private var timer: Timer?
    /// When the tabs may get the next color. Counted from the end of the last change: a slow one must not hold up the mouse.
    private var nextChange = 0.0
    private static let interval = 0.1

    init(_ app: AppController) {
        self.app = app
        theme = NSApp.effectiveAppearance.colorTheme
        var rows: [ColorTheme: [ColorRow]] = [:], grids: [ColorTheme: NSGridView] = [:], samples: [ColorTheme: ColorSample] = [:]
        for theme in ColorTheme.allCases {
            let id = "colors.\(theme.rawValue)."
            rows[theme] = [
                ColorRow(app, id + "editorBackground", L("Фон редактора", "Editor background")),
                ColorRow(app, id + "editorText", L("Текст редактора", "Editor text")),
                ColorRow(app, id + "terminalBackground", L("Фон терминала", "Terminal background")),
                ColorRow(app, id + "terminalText", L("Текст терминала", "Terminal text")),
                ColorRow(app: app, palette: id + "terminalAnsi", L("Палитра терминала", "Terminal palette")),
            ]
            grids[theme] = Self.grid(rows[theme]!)
            samples[theme] = ColorSample(title: theme == .light ? L("Светлая тема", "Light theme") : L("Тёмная тема", "Dark theme"))
        }
        (rowsOfTheme, self.grids, self.samples) = (rows, grids, samples)

        let schemeLabel = NSTextField(labelWithString: L("Схема", "Scheme", note: "a ready set of colors"))
        schemePopUp.setAccessibilityLabel(schemeLabel.stringValue)
        let choice = NSStackView(views: [themeSwitch, schemeLabel, schemePopUp])
        choice.spacing = 10
        choice.setCustomSpacing(24, after: themeSwitch)
        let both = NSStackView(views: ColorTheme.allCases.map { samples[$0]! })
        both.spacing = 16
        both.distribution = .fillEqually
        let all = NSStackView(views: [choice, both] + ColorTheme.allCases.map { grids[$0]! })
        all.orientation = .vertical
        all.alignment = .leading
        all.spacing = 16
        super.init(rows: ColorTheme.allCases.flatMap { rows[$0]! }, view: all)

        themeSwitch.segmentCount = ColorTheme.allCases.count
        themeSwitch.trackingMode = .selectOne
        themeSwitch.setAccessibilityLabel(L("Тема, цвета которой меняются", "Theme whose colors are changed"))
        themeSwitch.target = self
        themeSwitch.action = #selector(themeChosen(_:))
        schemePopUp.target = self
        schemePopUp.action = #selector(schemeChosen(_:))
        for row in rows.values.joined() {
            row.onDraft = { [unowned self] in draft($0.entry, $1) }
            row.beforePicking = { [unowned self] in endTyping() }
            row.beforeWrite = { [unowned self] in applyChanges() }
        }
        show(theme)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Theme

    /// The rows of the theme that is chosen here.
    var shownRows: [ColorRow] { rowsOfTheme[theme]! }

    func show(_ new: ColorTheme) {
        if new != theme {
            endTyping()
            // The color panel must not go on with a color nobody sees.
            leave()
        }
        theme = new
        for (theme, grid) in grids { grid.isHidden = theme != new }
        entriesToReset = shownRows.map(\.entry)
        sync()
    }

    /// A text still being typed counts, and before what is done next: pop-ups and wells do not take the focus from its field.
    private func endTyping() {
        if let editor = window?.firstResponder as? NSText, editor.isDescendant(of: self) { window?.makeFirstResponder(themeSwitch) }
    }

    @objc private func themeChosen(_ sender: Any?) { show(ColorTheme.allCases[themeSwitch.selectedSegment]) }

    /// Marks the theme in use.
    private func nameThemes() {
        let inUse = (window == nil ? NSApp.effectiveAppearance : effectiveAppearance).colorTheme
        for (i, theme) in ColorTheme.allCases.enumerated() {
            let title = switch (theme, theme == inUse) {
            case (.light, false): L("Светлая", "Light")
            case (.light, true): L("Светлая (сейчас)", "Light (in use)", note: "theme")
            case (.dark, false): L("Тёмная", "Dark")
            case (.dark, true): L("Тёмная (сейчас)", "Dark (in use)", note: "theme")
            }
            if themeSwitch.label(forSegment: i) != title { themeSwitch.setLabel(title, forSegment: i) }
        }
        themeSwitch.selectedSegment = ColorTheme.allCases.firstIndex(of: theme)!
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        nameThemes()
    }

    // MARK: Values

    override var json: JSONValue {
        drafts.values.reduce(super.json) { SettingsFile.set($0, $1.path[...], $1.value) }
    }

    override func sync(finished: Bool = false) {
        if app.settingsStore.isUnreadable {
            drafts = [:]
            stopPicking()
        }
        super.sync(finished: finished)
        let colors = ColorSettings(json: json["colors"])
        for theme in ColorTheme.allCases {
            let c = colors[theme], rows = rowsOfTheme[theme]!
            samples[theme]!.show(c)
            rows[1].showContrast(c.editorText.contrast(with: c.editorBackground))
            rows[3].showContrast(c.terminalText.contrast(with: c.terminalBackground))
        }
        nameThemes()
        showScheme(of: colors[theme])
    }

    private func draft(_ entry: SettingsCatalog.Entry, _ value: JSONValue) {
        drafts[entry.id] = (entry.path, value)
        sync()
        guard timer == nil else { return }
        let delay = nextChange - ProcessInfo.processInfo.systemUptime
        if delay <= 0 { return applyChanges() }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.applyChanges() }
        RunLoop.main.add(timer, forMode: .common) // also while the mouse is held down in the panel
        self.timer = timer
    }

    override func applyChanges(reportingErrors: Bool = true) {
        timer?.invalidate()
        timer = nil
        guard !drafts.isEmpty else { return }
        let edits = Array(drafts.values)
        drafts = [:]
        if !reportingErrors { try? app.settingsStore.change(edits) } else if !app.changeSettings(edits) { stopPicking() }
        nextChange = ProcessInfo.processInfo.systemUptime + Self.interval
    }

    /// The color panel changes nothing after this.
    override func leave() {
        applyChanges()
        stopPicking()
    }

    private func stopPicking() {
        for cell in rowsOfTheme.values.joined().flatMap(\.cells) where cell.well.isActive { cell.well.deactivate() }
        if NSColorPanel.sharedColorPanelExists, NSColorPanel.shared.isVisible { NSColorPanel.shared.close() }
    }

    // MARK: Schemes

    private static func title(_ name: ColorScheme.Name) -> String {
        switch name {
        case .standard: L("По умолчанию", "Default", note: "a ready set of colors")
        case .solarized: "Solarized"
        case .nord: "Nord"
        }
    }

    /// The scheme these colors are, or "Own Colors", which can be only shown.
    private func showScheme(of colors: ThemeColors) {
        let schemes = ColorScheme.all(for: theme), current = schemes.firstIndex { $0.colors == colors }
        let titles = schemes.map { Self.title($0.name) } + (current == nil ? [L("Свои цвета", "Custom Colors")] : [])
        if schemePopUp.itemTitles != titles {
            schemePopUp.removeAllItems()
            schemePopUp.addItems(withTitles: titles)
        }
        schemePopUp.selectItem(at: current ?? schemes.count)
        schemePopUp.isEnabled = !app.settingsStore.isUnreadable
    }

    @objc private func schemeChosen(_ sender: Any?) {
        let schemes = ColorScheme.all(for: theme), i = schemePopUp.indexOfSelectedItem
        endTyping()
        applyChanges()
        defer { sync() }
        let colors = app.settings.colors[theme]
        guard schemes.indices.contains(i), schemes[i].colors != colors else { return }
        if ColorScheme.of(colors, in: theme) == nil, !confirmReplacing(with: Self.title(schemes[i].name)) { return }
        app.changeSettings(schemes[i].edits(for: theme))
    }

    private func confirmReplacing(with scheme: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = L("Заменить свои цвета схемой «\(scheme)»?", "Replace your colors with the scheme “\(scheme)”?")
        alert.informativeText = switch theme {
        case .light: L("Ваши цвета светлой темы не сохранятся. Тёмная тема не изменится.",
                       "Your colors of the light theme will be lost. The dark theme will not change.")
        case .dark: L("Ваши цвета тёмной темы не сохранятся. Светлая тема не изменится.",
                      "Your colors of the dark theme will be lost. The light theme will not change.")
        }
        alert.addButton(withTitle: L("Заменить", "Replace"))
        alert.addButton(withTitle: L("Отмена", "Cancel")).keyEquivalent = "\u{1b}"
        return Alerts.present(id: "replaceColors", alert) == .alertFirstButtonReturn
    }
}

private extension NSAppearance {
    var colorTheme: ColorTheme { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light }
}

/// A line of text on the background of the editor and one of the terminal with its 16 colors, whatever the theme in use is.
final class ColorSample: NSStackView {
    let editor = NSBox(), terminal = NSBox()
    let editorText = NSTextField(labelWithString: L("Текст в редакторе", "Text in the editor"))
    let terminalText = NSTextField(labelWithString: L("Текст в терминале", "Text in the terminal"))
    let palette = [NSTextField(labelWithString: ""), NSTextField(labelWithString: "")]

    init(title: String) {
        super.init(frame: .zero)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        editorText.font = font
        terminalText.font = font
        for line in palette { line.setAccessibilityElement(false) } // the colors have names in the rows below
        orientation = .vertical
        alignment = .leading
        spacing = 0
        let caption = NSTextField(labelWithString: title)
        addArrangedSubview(caption)
        setCustomSpacing(4, after: caption)
        for (box, lines) in [(editor, [editorText]), (terminal, [terminalText] + palette)] {
            box.boxType = .custom
            box.titlePosition = .noTitle
            box.title = ""
            box.borderColor = .separatorColor
            box.contentViewMargins = .zero
            let stack = NSStackView(views: lines)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 2
            stack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
            stack.translatesAutoresizingMaskIntoConstraints = false
            let content = box.contentView!
            content.addSubview(stack)
            addArrangedSubview(box)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: content.topAnchor),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor),
                box.widthAnchor.constraint(equalToConstant: 252),
            ])
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var shown: ThemeColors?

    func show(_ colors: ThemeColors) {
        guard colors != shown else { return }
        shown = colors
        editor.fillColor = Theme.color(colors.editorBackground)
        editorText.textColor = Theme.color(colors.editorText)
        terminal.fillColor = Theme.color(colors.terminalBackground)
        terminalText.textColor = Theme.color(colors.terminalText)
        for (i, line) in palette.enumerated() {
            // Bold text is written in the bright colors.
            let font = NSFont.monospacedSystemFont(ofSize: 12, weight: i == 0 ? .regular : .bold)
            let text = NSMutableAttributedString()
            for color in colors.terminalAnsi[(i * 8)..<(i * 8 + 8)] {
                text.append(NSAttributedString(string: "Aa ", attributes: [.font: font, .foregroundColor: Theme.color(color)]))
            }
            line.attributedStringValue = text
        }
    }
}
