import AppKit
import ZNotesCore
import ZNotesPlugins

/// "Plugins › Manage Plugins…": list, state, permissions, enable/disable, install/reinstall/remove, settings.
final class PluginManagerWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    nonisolated(unsafe) static var shared: PluginManagerWindowController?
    unowned let host: PluginHost
    private let table = NSTableView()
    private let details = NSTextView()
    private let enabledBox = NSButton(checkboxWithTitle: L("Включён", "Enabled"), target: nil, action: nil)
    private let reinstallButton = NSButton(title: L("Переустановить из папки", "Reinstall from Folder"), target: nil, action: nil)
    private let removeButton = NSButton(title: L("Удалить…", "Remove…"), target: nil, action: nil)
    private let settingsStack = NSStackView()
    private let saveSettingsButton = NSButton(title: L("Сохранить настройки", "Save Settings"), target: nil, action: nil)
    private var records: [PluginRecord] = []
    private var settingControls: [(PluginManifest.Setting, NSView)] = []

    init(host: PluginHost) {
        self.host = host
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460), styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: true)
        w.title = L("Плагины", "Plugins")
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 600, height: 360)
        super.init(window: w)
        build()
        w.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        guard let content = window?.contentView else { return }
        let col = NSTableColumn(identifier: .init("name"))
        col.title = L("Плагин", "Plugin")
        table.addTableColumn(col)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 36
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        details.isEditable = false
        details.drawsBackground = false
        details.font = .systemFont(ofSize: 12)
        let detailScroll = NSScrollView()
        detailScroll.documentView = details
        detailScroll.hasVerticalScroller = true
        details.autoresizingMask = [.width]

        enabledBox.target = self
        enabledBox.action = #selector(toggleEnabled(_:))
        reinstallButton.target = self
        reinstallButton.action = #selector(reinstall(_:))
        removeButton.target = self
        removeButton.action = #selector(remove(_:))
        saveSettingsButton.target = self
        saveSettingsButton.action = #selector(saveSettings(_:))
        let install = NSButton(title: L("Установить из папки…", "Install from Folder…"), target: self, action: #selector(installFromFolder(_:)))
        let template = NSButton(title: L("Сохранить образец перевода…", "Save Translation Template…"), target: self,
                                action: #selector(saveTemplate(_:)))
        template.isEnabled = PluginStore.templateDirectory != nil
        settingsStack.orientation = .vertical
        settingsStack.alignment = .leading

        let buttons = NSStackView(views: [enabledBox, reinstallButton, removeButton])
        let right = NSStackView(views: [detailScroll, buttons, settingsStack, saveSettingsButton])
        right.orientation = .vertical
        right.alignment = .leading
        let left = NSStackView(views: [scroll, install, template])
        left.orientation = .vertical
        let split = NSStackView(views: [left, right])
        split.distribution = .fill
        split.alignment = .top
        split.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            split.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            left.widthAnchor.constraint(equalToConstant: 240),
            left.heightAnchor.constraint(equalTo: split.heightAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            detailScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            detailScroll.widthAnchor.constraint(equalTo: right.widthAnchor),
        ])
    }

    func reload() {
        let selected = selectedRecord?.id
        records = host.runtime.store.records
        table.reloadData()
        if let selected, let i = records.firstIndex(where: { $0.id == selected }) {
            table.selectRowIndexes([i], byExtendingSelection: false)
        } else if !records.isEmpty, table.selectedRow < 0 {
            table.selectRowIndexes([0], byExtendingSelection: false)
        }
        showDetails()
    }

    private var selectedRecord: PluginRecord? { records.indices.contains(table.selectedRow) ? records[table.selectedRow] : nil }

    private func manifest(_ r: PluginRecord) -> PluginManifest? {
        host.runtime.instances[r.id]?.manifest ?? (try? ManifestValidator.read(folder: host.runtime.store.directory(of: r)))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { records.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = records[row]
        let name = manifest(r).map { host.runtime.text($0.name, of: r) } ?? r.id
        let status = r.language != nil ? host.languageStatusText(r)
            : r.enabled ? (host.runtime.instances[r.id]?.alive == true ? L("включён", "enabled") : L("ошибка", "error"))
                               : (r.disabledReason != nil ? L("выключен из-за ошибки", "disabled after an error") : L("выключен", "disabled"))
        let label = NSTextField(labelWithString: "\(name)\n\(status)")
        label.maximumNumberOfLines = 2
        label.font = .systemFont(ofSize: 12)
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showDetails() }

    private func showDetails() {
        settingsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        settingControls = []
        guard let r = selectedRecord else {
            details.string = L("Плагины не установлены. «Установить из папки…» добавит плагин.", "No plugins installed. “Install from Folder…” adds one.")
            [enabledBox, reinstallButton, removeButton, saveSettingsButton].forEach { $0.isEnabled = false }
            return
        }
        let m = manifest(r)
        var lines: [String] = []
        lines.append(m.map { host.runtime.text($0.name, of: r) } ?? r.id)
        lines.append("id: \(r.id)")
        if r.language != nil {
            if let v = m?.version { lines.append(L("Версия: \(v)", "Version: \(v)")) }
            if let d = m?.description { lines.append(host.runtime.text(d, of: r)) }
            if let a = m?.authors, !a.isEmpty { lines.append(authors(a)) }
            lines += host.languageDetails(r)
        } else if let m {
            lines.append(L("Версия: \(m.version), API v\(m.apiVersion)", "Version: \(m.version), API v\(m.apiVersion)"))
            if let d = m.description { lines.append(host.runtime.text(d, of: r)) }
            if let a = m.authors, !a.isEmpty { lines.append(authors(a)) }
            let perms = m.permissions.map { PluginManifest.knownPermissions[$0]?.text(in: host.runtime.language) ?? $0 }
            let list = perms.isEmpty ? "—" : perms.joined(separator: ", ")
            lines.append(L("Разрешения: \(list)", "Permissions: \(list)"))
        }
        if r.builtin == true { lines.append(L("Встроенный плагин", "Built-in plugin")) }
        if let s = r.source { lines.append(L("Источник: \(s)", "Source: \(s)")) }
        if let reason = r.disabledReason(in: host.runtime.language) ?? host.runtime.loadErrors[r.id] {
            lines.append(L("Причина выключения: \(reason)", "Disabled because: \(reason)"))
        }
        let cmds = host.runtime.commands.commands(of: r.id)
        if !cmds.isEmpty {
            lines.append(L("Команды:", "Commands:"))
            for c in cmds { lines.append("  • \(host.runtime.text(c.title, of: r))" + (c.shortcut.map { "  \($0)" } ?? "")) }
        }
        for (c, owner) in host.runtime.commands.conflicts(of: r.id) {
            let who = owner == CommandRegistry.hostOwner ? "znotes" : owner
            let title = host.runtime.text(c.title, of: r)
            lines.append(L("⚠︎ Сочетание \(c.requestedShortcut!) для «\(title)» занято (\(who))",
                           "⚠︎ Shortcut \(c.requestedShortcut!) of “\(title)” is taken (\(who))"))
        }
        lines += host.translationDetails(r)
        details.string = lines.joined(separator: "\n")
        enabledBox.isEnabled = true
        enabledBox.state = r.enabled ? .on : .off
        reinstallButton.isEnabled = r.source != nil && r.builtin != true
        removeButton.isEnabled = r.builtin != true
        for s in m?.settings ?? [] {
            let title = s.title.map { host.runtime.text($0, of: r) } ?? s.key
            let current = host.app.settings.plugins?[r.id]?[s.key] ?? s.default
            let control: NSView
            switch s.type {
            case .bool:
                let b = NSButton(checkboxWithTitle: title, target: nil, action: nil)
                b.state = current?.boolValue == true ? .on : .off
                control = b
            case .int, .double, .string:
                let f = NSTextField(string: current.map { v -> String in
                    if let d = v.doubleValue { return s.type == .int ? String(Int(d)) : String(d) }
                    return v.stringValue ?? ""
                } ?? "")
                f.placeholderString = title
                let row = NSStackView(views: [NSTextField(labelWithString: title), f])
                f.widthAnchor.constraint(equalToConstant: 200).isActive = true
                settingsStack.addArrangedSubview(row)
                settingControls.append((s, f))
                continue
            }
            settingsStack.addArrangedSubview(control)
            settingControls.append((s, control))
        }
        saveSettingsButton.isHidden = settingControls.isEmpty
        saveSettingsButton.isEnabled = !settingControls.isEmpty
    }

    private func authors(_ names: [String]) -> String {
        let list = names.joined(separator: ", ")
        return L("Авторы: \(list)", "Authors: \(list)")
    }

    @objc private func toggleEnabled(_ sender: NSButton) {
        guard let r = selectedRecord else { return }
        host.setEnabled(r.id, sender.state == .on, in: window)
        reload()
    }

    @objc func installFromFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = L("Установить", "Install")
        panel.message = L("Выберите папку плагина (с plugin.json)", "Choose a plugin folder (with plugin.json)")
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, let url = panel.url, let self else { return }
            self.host.install(from: url, in: self.window) { _ in self.reload() }
        }
    }

    @objc private func saveTemplate(_ sender: Any?) { host.saveTranslationTemplate(in: window) }

    @objc private func reinstall(_ sender: Any?) {
        guard let r = selectedRecord, let src = r.source else { return }
        host.install(from: URL(fileURLWithPath: src), in: window) { [weak self] _ in self?.reload() }
    }

    @objc private func remove(_ sender: Any?) {
        guard let r = selectedRecord, let window else { return }
        let a = NSAlert()
        a.messageText = L("Удалить плагин «\(manifest(r).map { host.runtime.text($0.name, of: r) } ?? r.id)»?",
                          "Remove plugin “\(manifest(r).map { host.runtime.text($0.name, of: r) } ?? r.id)”?")
        if r.language != nil { host.refreshLanguages() }
        a.informativeText = r.language != nil
            ? L("Будут удалены файлы плагина.", "The plugin files will be removed.") + (host.languageWarning(without: r).map { "\n\n" + $0 } ?? "")
            : L("Будут удалены файлы плагина, его настройки в settings.json и его состояние во вкладках.",
                              "The plugin files, its settings in settings.json and its per-tab state will be removed.")
        a.addButton(withTitle: L("Удалить", "Remove"))
        a.addButton(withTitle: L("Отмена", "Cancel"))
        a.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self else { return }
            self.host.uninstall(r.id)
            self.reload()
        }
    }

    @objc private func saveSettings(_ sender: Any?) {
        guard let r = selectedRecord else { return }
        var values = host.app.settings.plugins?[r.id]?.objectValue ?? [:]
        for (s, v) in settingControls {
            switch s.type {
            case .bool: values[s.key] = .bool((v as? NSButton)?.state == .on)
            case .int: if let n = Int((v as? NSTextField)?.stringValue ?? "") { values[s.key] = .number(Double(n)) }
            case .double: if let n = Double((v as? NSTextField)?.stringValue ?? "") { values[s.key] = .number(n) }
            case .string: values[s.key] = .string((v as? NSTextField)?.stringValue ?? "")
            }
        }
        _ = host.saveSettings(r.id, values, in: window)
    }
}
