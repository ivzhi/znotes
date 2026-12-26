import AppKit
import ZNotesCore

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

/// "Settings…" (⌘,): the list of sections on the left, the chosen one on the right. The controls show the settings in
/// effect and are off while settings.json cannot be read.
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    unowned let app: AppController
    let sections = SettingsSection.all
    private(set) var section: SettingsCatalog.Section = .general
    private var panes: [SettingsCatalog.Section: SettingsPane] = [:]
    let sectionList = NSTableView()
    private let scroll = NSScrollView()
    let unreadableWarning = NSTextField(wrappingLabelWithString: "")
    let resetSectionButton = NSButton()
    let resetAllButton = NSButton()
    let openFileButton = NSButton()
    /// For tests: what the last question about a reset said.
    var lastResetQuestion = ""

    init(app: AppController) {
        self.app = app
        let panel = SettingsPanel(contentRect: NSRect(x: 0, y: 0, width: 790, height: 430),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: true)
        panel.title = L("Настройки", "Settings")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        panel.autorecalculatesKeyViewLoop = true
        super.init(window: panel)
        panel.delegate = self
        build()
        show(section)
        panel.initialFirstResponder = sectionList
        panel.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let column = NSTableColumn()
        sectionList.addTableColumn(column)
        sectionList.headerView = nil
        sectionList.style = .sourceList
        sectionList.rowHeight = 26
        sectionList.allowsEmptySelection = false
        sectionList.setAccessibilityLabel(L("Разделы настроек", "Sections of the settings"))
        sectionList.dataSource = self
        sectionList.delegate = self
        let sidebar = NSScrollView()
        sidebar.documentView = sectionList
        sidebar.hasVerticalScroller = true
        sidebar.autohidesScrollers = true
        sidebar.drawsBackground = false

        scroll.contentView = FlippedClipView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        unreadableWarning.textColor = .systemRed
        unreadableWarning.stringValue = AppController.unreadableSettingsMessage
        openFileButton.title = L("Открыть settings.json", "Open settings.json")
        openFileButton.action = #selector(openFile(_:))
        resetSectionButton.title = L("Сбросить раздел", "Reset Section")
        resetSectionButton.action = #selector(resetSection(_:))
        resetAllButton.title = L("Сбросить все настройки…", "Reset All Settings…")
        resetAllButton.action = #selector(resetAll(_:))
        for button in [resetSectionButton, resetAllButton, openFileButton] {
            button.bezelStyle = .rounded
            button.target = self
        }
        let buttons = NSStackView()
        buttons.setViews([resetSectionButton, resetAllButton], in: .leading)
        buttons.setViews([openFileButton], in: .trailing)

        let border = NSBox(), line = NSBox()
        for box in [border, line] {
            box.boxType = .separator
            box.title = "" // "Title", also when it is not shown
        }
        // The scroll view takes the room the message leaves.
        let bottom = NSStackView(views: [unreadableWarning, buttons])
        bottom.orientation = .vertical
        bottom.alignment = .leading
        bottom.spacing = 8
        bottom.setHuggingPriority(.required, for: .vertical)
        let content = NSView()
        for view in [sidebar, border, scroll, line, bottom] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: content.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 170),
            border.topAnchor.constraint(equalTo: content.topAnchor),
            border.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            border.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            border.widthAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: border.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            line.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            bottom.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 12),
            bottom.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 20),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.widthAnchor.constraint(equalTo: bottom.widthAnchor),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
        ])
        window?.contentView = content
        // The content view has no size of its own to give the window.
        window?.setContentSize(NSSize(width: 790, height: 430))
    }

    // MARK: Sections

    /// The rows of a section, made when they are first needed: reading the list of fonts takes time.
    func pane(_ id: SettingsCatalog.Section) -> SettingsPane {
        if let pane = panes[id] { return pane }
        let pane = sections.first { $0.id == id }!.makePane(app)
        panes[id] = pane
        return pane
    }

    func show(_ id: SettingsCatalog.Section) {
        let pane = pane(id)
        guard scroll.documentView !== pane else { return }
        endTyping()
        if id != section { panes[section]?.leave() }
        section = id
        pane.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = pane
        NSLayoutConstraint.activate([
            pane.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            pane.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
        ])
        sync()
        if let i = sections.firstIndex(where: { $0.id == id }), sectionList.selectedRow != i {
            sectionList.selectRowIndexes([i], byExtendingSelection: false)
        }
    }

    /// A text still being typed counts, and a color still on its way from the color panel.
    func endTyping() {
        defer { applyChanges() }
        if let editor = window?.firstResponder as? NSView, editor.isDescendant(of: scroll) { window?.makeFirstResponder(sectionList) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { sections.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let label = NSTextField(labelWithString: sections[row].title)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        let cell = NSTableCellView()
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if sections.indices.contains(sectionList.selectedRow) { show(sections[sectionList.selectedRow].id) }
    }

    // MARK: Values

    /// Brings the controls to the settings in effect (also after the file was edited or a write failed). A hidden section
    /// follows when it is shown.
    func sync() {
        let locked = app.settingsStore.isUnreadable
        unreadableWarning.isHidden = !locked
        pane(section).sync()
        enable(resetSectionButton, !locked && !Self.changed(pane(section).entriesToReset, in: app.settings).isEmpty)
        enable(resetAllButton, !locked && !Self.changed(SettingsCatalog.entries, in: app.settings).isEmpty)
    }

    /// Every section that has been shown; what was refused is forgotten.
    func syncAll() {
        panes.values.forEach { $0.sync(finished: true) }
        sync()
    }

    /// A button that is off must not keep the focus.
    private func enable(_ button: NSButton, _ on: Bool) {
        if !on, window?.firstResponder === button { window?.makeFirstResponder(sectionList) }
        button.isEnabled = on
    }

    /// Before settings.json is written for the last time: at quit, on the way to another app.
    func applyChanges(reportingErrors: Bool = true) { panes.values.forEach { $0.applyChanges(reportingErrors: reportingErrors) } }

    @objc private func openFile(_ sender: Any?) { app.openSettingsFile() }

    /// A size still being typed counts when the window is closed.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.makeFirstResponder(nil)
        return true
    }

    func windowWillClose(_ notification: Notification) {
        panes[section]?.leave()
        app.settingsStore.flush()
        syncAll()
    }
}

/// Short sections stand at the top.
private final class FlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}
