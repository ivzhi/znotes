import AppKit
import ZNotesCore

extension HexColor {
    /// The color panel gives colors of any space.
    init?(_ color: NSColor) {
        guard let c = color.usingColorSpace(.sRGB) else { return nil }
        func byte(_ part: CGFloat) -> UInt32 { UInt32((min(max(part, 0), 1) * 255).rounded()) }
        self.init(rgb: byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent))
    }
}

/// Tells before the color panel opens for it.
final class ColorWell: NSColorWell {
    var beforeActivation: () -> Void = {}

    override func activate(_ exclusive: Bool) {
        beforeActivation()
        super.activate(exclusive)
    }
}

/// One color: the well that opens the color panel of macOS, and `#RRGGBB`.
final class ColorCell: NSObject {
    let well = ColorWell()
    let field = NSTextField()
    /// From the color panel: comes many times while the mouse moves.
    var onPick: (HexColor) -> Void = { _ in }
    /// From the field. nil: this is not a color.
    var onType: (HexColor?) -> Void = { _ in }
    /// What `show` has put into the field: any other text there was typed by the user.
    private var shown = ""
    /// The color in effect when the text in the field was refused.
    private var refusedOver: HexColor?
    var isRefused: Bool { refusedOver != nil }

    override init() {
        super.init()
        well.supportsAlpha = false
        well.target = self
        well.action = #selector(picked(_:))
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        field.target = self
        field.action = #selector(typed(_:))
        field.cell?.sendsActionOnEndEditing = true
        NSLayoutConstraint.activate([
            well.widthAnchor.constraint(equalToConstant: 26),
            well.heightAnchor.constraint(equalToConstant: 20),
            field.widthAnchor.constraint(equalToConstant: 64),
        ])
    }

    func setName(_ name: String) {
        well.setAccessibilityLabel(name)
        field.setAccessibilityLabel(name)
    }

    /// A field the user is typing in keeps its text, unless it is `finished`; so does one with a refused text until the
    /// color changes.
    func show(_ color: HexColor, finished: Bool) {
        // Setting the color of an active well sets it in the panel, too: not back to a rounded one while it is being picked.
        if HexColor(well.color) != color { well.color = Theme.color(color) }
        if refusedOver == color, !finished { return }
        refusedOver = nil
        field.textColor = .controlTextColor
        if !finished, let typed = field.currentEditor()?.string, typed != shown { return }
        shown = color.string
        if field.stringValue != shown { field.stringValue = shown }
    }

    func refuse(over color: HexColor) {
        refusedOver = color
        field.textColor = .systemRed
    }

    @objc private func picked(_ sender: Any?) {
        if let color = HexColor(well.color) { onPick(color) }
    }

    @objc private func typed(_ sender: Any?) {
        guard field.stringValue != shown else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        onType(HexColor(text) ?? HexColor("#" + text))
    }
}

/// A color of a theme, or the 16 ones of the terminal.
final class ColorRow: SettingsRow {
    let cells: [ColorCell]
    private let isList: Bool
    private var colors: [HexColor] = []
    /// Of a text with its background; nil: nothing to compare with.
    private var contrast: Double?
    /// A color on its way through the color panel, not in effect yet.
    var onDraft: (ColorRow, JSONValue) -> Void = { _, _ in }
    /// The color panel is about to open.
    var beforePicking: () -> Void = {}
    /// The drafts have to be in effect before anything else is written.
    var beforeWrite: () -> Void = {}

    init(_ app: AppController, _ id: String, _ title: String) {
        let cell = ColorCell()
        (cells, isList) = ([cell], false)
        let stack = NSStackView(views: [cell.well, cell.field])
        stack.spacing = 6
        super.init(app, id, title, view: stack, controls: [cell.field, cell.well])
        connect()
    }

    /// The 8 colors of the terminal and their bright variants.
    init(app: AppController, palette id: String, _ title: String) {
        let names = [L("Чёрный", "Black"), L("Красный", "Red"), L("Зелёный", "Green"), L("Жёлтый", "Yellow"),
                     L("Синий", "Blue"), L("Пурпурный", "Magenta"), L("Голубой", "Cyan"), L("Белый", "White")]
        cells = (0..<16).map { _ in ColorCell() }
        isList = true
        func label(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            return label
        }
        let grid = NSGridView(numberOfColumns: 5, rows: 0)
        grid.rowSpacing = 4
        grid.columnSpacing = 4
        let empty = NSGridCell.emptyContentView
        let head = grid.addRow(with: [empty, label(L("Обычные", "Normal", note: "8 of the 16 colors of the terminal")), empty,
                                      label(L("Яркие", "Bright", note: "the other 8 of the 16 colors of the terminal")), empty])
        head.mergeCells(in: NSRange(location: 1, length: 2))
        head.mergeCells(in: NSRange(location: 3, length: 2))
        for (i, name) in names.enumerated() {
            let normal = cells[i], bright = cells[i + 8]
            normal.setName(L("\(name), обычный", "\(name), normal", note: "a color of the terminal"))
            bright.setName(L("\(name), яркий", "\(name), bright", note: "a color of the terminal"))
            grid.addRow(with: [label(name), normal.well, normal.field, bright.well, bright.field]).rowAlignment = .none
            for column in 0..<5 { grid.cell(atColumnIndex: column, rowIndex: i + 1).yPlacement = .center }
        }
        grid.column(at: 3).leadingPadding = 6
        let cells = cells
        super.init(app, id, title, view: grid, controls: cells.flatMap { [$0.field, $0.well] }, namesControls: false)
        connect()
    }

    override var fullName: String {
        entry.path[1] == ColorTheme.light.rawValue ? L("\(title) (светлая тема)", "\(title) (light theme)") : L("\(title) (тёмная тема)", "\(title) (dark theme)")
    }

    private func connect() {
        for (i, cell) in cells.enumerated() {
            cell.well.beforeActivation = { [unowned self] in beforePicking() }
            cell.onPick = { [unowned self] color in
                guard colors[i] != color else { return }
                cell.show(color, finished: true) // a text typed before must not come back when the field is left
                onDraft(self, value(colors, with: color, at: i))
            }
            cell.onType = { [unowned self] color in type(color, at: i) }
        }
    }

    private func value(_ colors: [HexColor], with color: HexColor, at i: Int) -> JSONValue {
        var all = colors
        all[i] = color
        return isList ? .array(all.map { .string($0.string) }) : .string(color.string)
    }

    private func type(_ color: HexColor?, at i: Int) {
        guard let color, !app.settingsStore.isUnreadable else {
            if app.settingsStore.isUnreadable { cells[i].show(colors[i], finished: true) } else { cells[i].refuse(over: colors[i]) }
            return updateMessage()
        }
        cells[i].show(color, finished: true) // as znotes writes it: "0a1b2c" becomes "#0A1B2C"
        if color != colors[i] { write(value(colors, with: color, at: i)) }
        sync() // the other fields keep what is wrong in them
    }

    override func write(_ value: JSONValue) {
        beforeWrite()
        super.write(value)
    }

    override func show(_ value: JSONValue, finished: Bool) {
        var list = [value]
        if case .array(let all) = value { list = all }
        let new = list.compactMap { $0.stringValue.flatMap { HexColor($0) } }
        guard new.count == cells.count else { return } // settings always have them all
        colors = new
        for (cell, color) in zip(cells, colors) { cell.show(color, finished: finished) }
        updateMessage()
    }

    func showContrast(_ value: Double) {
        guard contrast != value else { return }
        contrast = value
        updateMessage()
    }

    private func updateMessage() {
        let refusal = L("Не сохранено. Введите цвет в виде #RRGGBB.", "Not saved. Enter a color as #RRGGBB.")
        for cell in cells { cell.field.setAccessibilityHelp(cell.isRefused ? refusal : nil) }
        if cells.contains(where: \.isRefused) { return setMessage(refusal) }
        guard let contrast, contrast < HexColor.readableContrast else { return setMessage(nil) }
        let warning = Self.warning(contrast)
        if !isList { cells[0].field.setAccessibilityHelp(warning) }
        setMessage(warning)
    }

    private static func warning(_ contrast: Double) -> String {
        // Rounded down: 4.49 is not 4.5 yet.
        let (has, needs) = (number((contrast * 10).rounded(.down) / 10), number(HexColor.readableContrast))
        return L("Текст плохо виден на этом фоне: контраст \(has):1, для чтения нужно от \(needs):1.",
                 "The text is hard to read on this background: the contrast is \(has):1, reading needs at least \(needs):1.")
    }

    private static func number(_ n: Double) -> String { String(format: "%.1f", locale: L10n.locale, n) }

    override func showEveryText() {
        super.showEveryText()
        setMessage(Self.warning(1))
    }
}
