import AppKit
import ZNotesCore

/// A section of the settings window. Its rows are made when it is shown for the first time.
struct SettingsSection {
    let id: SettingsCatalog.Section
    let title: String
    let makePane: (AppController) -> SettingsPane

    /// The ones that are ready, in the order of the list.
    static var all: [SettingsSection] { [general, fonts, colors, editor, tree, terminal, plugins] }
}

/// The rows of one section, one under another.
class SettingsPane: NSView {
    let rows: [SettingsRow]
    /// What "Reset Section" resets: everything in the section, unless the section narrows it (colors: only the chosen theme).
    lazy var entriesToReset: [SettingsCatalog.Entry] = rows.map(\.entry) {
        didSet { (window?.windowController as? SettingsWindowController)?.sync() } // the button follows
    }
    override var isFlipped: Bool { true }

    convenience init(rows: [SettingsRow]) { self.init(rows: rows, view: Self.grid(rows)) }

    /// `view` has the grids with the rows.
    init(rows: [SettingsRow], view: NSView) {
        self.rows = rows
        super.init(frame: .zero)
        put(view)
        rows.forEach { $0.setMessage(nil) } // hides the rows, which takes effect only in the finished grid
    }

    static func grid(_ rows: [SettingsRow]) -> NSGridView {
        let empty = NSGridCell.emptyContentView
        let grid = NSGridView(numberOfColumns: 3, rows: 0)
        grid.rowSpacing = 4
        grid.columnSpacing = 10
        for row in rows {
            let line = grid.addRow(with: [row.caption ?? empty, row.view, row.resetButton])
            if grid.numberOfRows > 1 { line.topPadding = 8 }
            line.rowAlignment = .firstBaseline
            for text in [row.note, row.message].compactMap({ $0 }) {
                grid.addRow(with: [empty, text, empty])
            }
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = SettingsRow.controlWidth
        // The same with and without the buttons.
        grid.column(at: 2).width = rows.map { $0.resetButton.fittingSize.width.rounded(.up) }.max() ?? 0
        return grid
    }

    /// A section without settings.
    convenience init(view: NSView) { self.init(rows: [], view: view) }

    required init?(coder: NSCoder) { fatalError() }

    private func put(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor, constant: 20),
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            view.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20),
        ])
    }

    /// The settings the controls show.
    var json: JSONValue { rows.first.map { SettingsCatalog.json($0.app.settings) } ?? .object([:]) }

    func sync(finished: Bool = false) {
        guard !rows.isEmpty else { return }
        let json = json
        rows.forEach { $0.sync(json, finished: finished) }
    }

    /// Changes that are not in effect yet take effect now. `reportingErrors` is off when nobody is there to answer.
    func applyChanges(reportingErrors: Bool = true) {}

    /// Another section is shown or the window closes.
    func leave() { applyChanges() }
}
