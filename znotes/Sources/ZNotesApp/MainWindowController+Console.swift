import AppKit
import ZNotesCore

/// Bottom console of a window. Owned by the terminal stage; see `ConsolePanel` in ZNotesCore.
extension MainWindowController {
    var consoleFolder: String {
        activeDocument?.fileURL?.deletingLastPathComponent().path ?? ConsoleState.homeDirectory
    }

    func makeConsoleContext(restored: ConsoleState?) -> ConsoleContext {
        let s = app.effectiveSettings
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return ConsoleContext(settings: s.terminal, colors: s.colors, editorFontName: s.fontName, editorFontSize: s.fontSize,
                              restored: restored,
                              defaultCwd: { [weak self] in self?.consoleFolder ?? ConsoleState.homeDirectory },
                              appVersion: version, localeIdentifier: SystemLanguages.atLaunch.locale)
    }

    /// Creates the panel on first use (nothing is created, and no process started, while the console stays collapsed).
    @discardableResult
    func ensureConsolePanel() -> ConsolePanel? {
        if let console { return console }
        guard let backend = Console.backend else { return nil }
        let panel = backend.makePanel(makeConsoleContext(restored: pendingConsoleState))
        pendingConsoleState = nil
        panel.onChange = { [weak self] in self?.app.markSessionChanged() }
        panel.onLastTabClosed = { [weak self] in self?.collapseConsole() }
        panel.onCollapseRequested = { [weak self] in self?.collapseConsole() }
        panel.onSelectionChange = { [weak self] in self?.editorToolbar.setNeedsRefresh() }
        panel.onFilesRejected = { [weak self] in self?.reportRejectedDrop() }
        let host = bottomSplit.panel
        if let v = panel.view as? NSView {
            v.frame = host.bounds
            v.autoresizingMask = [.width, .height]
            host.addSubview(v)
        }
        console = panel
        return panel
    }

    private func reportRejectedDrop() {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Пути не вставлены в терминал", "The paths were not inserted into the terminal")
        alert.informativeText = L("В одном из имён есть управляющий символ, например перевод строки. Переименуйте этот файл или папку.",
                                  "One of the names contains a control character, such as a line break. Rename that file or folder.")
        Alerts.presentSheet(id: "terminalDropRejected", alert, for: window)
    }

    /// A window restored with an expanded console starts its shells after the window is ready.
    func startRestoredConsole() {
        guard !bottomSplit.state.collapsed else { return }
        ensureConsolePanel()?.startIfNeeded()
    }

    var isConsoleCollapsed: Bool { bottomSplit.state.collapsed }

    func expandConsole() {
        guard bottomSplit.state.collapsed else { console?.focus(); return }
        bottomSplit.state.collapsed = false
        ensureConsolePanel()?.startIfNeeded()
        console?.focus()
        app.markSessionChanged()
    }

    func collapseConsole() {
        guard !bottomSplit.state.collapsed else { return }
        console?.pollCwd()
        bottomSplit.state.collapsed = true
        if let tv = activeDocument?.editor?.textView { window?.makeFirstResponder(tv) }
        app.markSessionChanged()
    }

    @objc func toggleConsole(_ sender: Any?) {
        if bottomSplit.state.collapsed { expandConsole() } else { collapseConsole() }
    }

    @objc func newConsoleTab(_ sender: Any?) {
        if bottomSplit.state.collapsed {
            bottomSplit.state.collapsed = false
            let panel = ensureConsolePanel()
            panel?.startIfNeeded()
            app.markSessionChanged()
            panel?.focus()
            return
        }
        ensureConsolePanel()?.newTab(cwd: nil)
    }

    @objc func closeConsoleTab(_ sender: Any?) { console?.closeActiveTab() }

    /// Is the keyboard focus inside a terminal view?
    var focusInConsole: Bool { window?.firstResponder is ConsoleFocusMarker }

    func consoleSessionState() -> ConsoleState? {
        console?.state ?? pendingConsoleState
    }

    func applyConsoleSettings() {
        console?.applySettings(makeConsoleContext(restored: nil))
    }

    // MARK: External terminal

    @objc func openFolderInExternalTerminal(_ sender: Any?) {
        app.openInExternalTerminal(folder: URL(fileURLWithPath: consoleFolder, isDirectory: true), in: self)
    }

    // MARK: Test dump

    func consoleDump() -> [String: Any] {
        let st = bottomSplit.state
        var d: [String: Any] = ["collapsed": st.collapsed, "size": st.size]
        let tabs = console?.tabInfos ?? (pendingConsoleState?.tabs.map {
            ConsoleTabInfo(cwd: $0.cwd, shellPid: 0, foregroundPid: 0, foregroundName: nil, title: "", alive: false, busy: false, shellStartedAt: nil)
        } ?? [])
        d["active"] = console?.activeIndex ?? pendingConsoleState?.activeIndex ?? 0
        d["tabs"] = tabs.map { t -> [String: Any] in
            var o: [String: Any] = ["cwd": t.cwd, "shellPid": Int(t.shellPid), "foregroundPid": Int(t.foregroundPid),
                                    "title": t.title, "alive": t.alive, "busy": t.busy]
            if let n = t.foregroundName { o["foregroundName"] = n }
            if let at = t.shellStartedAt { o["shellStartedAt"] = at }
            return o
        }
        d["panelHidden"] = bottomSplit.panel.isHidden
        d["panelHeight"] = Double(bottomSplit.panel.frame.height)
        d["activeText"] = console?.activeText ?? ""
        return d
    }
}
