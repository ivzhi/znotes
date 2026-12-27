import AppKit
import ZNotesCore

/// Settings: every change, from the settings window, the menus or the plugin manager, goes through `settingsStore`.
extension AppController {
    func connectSettingsStore() {
        settingsStore.onChange = { [weak self] in self?.settingsChanged(from: $0, to: $1) }
        settingsStore.onReadabilityChange = { [weak self] in self?.settingsReadabilityChanged() }
        settingsStore.onWrite = { [weak self] in self?.reloadCleanSettingsTabs() }
        settingsStore.onDelayedWriteError = { [weak self] in self?.reportSettingsWriteError($0) }
    }

    /// Reads settings.json and follows it from here on.
    func startSettings() {
        settingsStore.start()
        settingsWatcher?.cancel()
        settingsWatcher = FileWatcher(url: AppPaths.settingsFile) { [weak self] in self?.reloadSettings() }
    }

    /// Every change is in settings.json after this, also a color still being picked.
    func flushSettings(reportingErrors: Bool = true) {
        settingsWindow?.applyChanges(reportingErrors: reportingErrors)
        settingsStore.flush(reportingErrors: reportingErrors)
    }

    func reloadSettings() { settingsStore.reload() }

    /// The one place where new settings take effect, wherever they came from.
    private func settingsChanged(from old: AppSettings, to new: AppSettings) {
        if let rt = plugins?.runtime {
            for id in rt.instances.keys where old.plugins?[id] != new.plugins?[id] { rt.settingsChanged(pluginID: id) }
        }
        if old.recentFilesLimit != new.recentFilesLimit {
            let paths = recent.paths
            recent.limit = new.recentFilesLimit
            if recent.paths != paths { recent.save() }
        }
        // A size chosen in the settings replaces the temporary one of the zoom buttons.
        if old.fontSize != new.fontSize { fontSizeOverride = nil }
        applyFontToAllEditors()
        windowControllers.forEach { $0.settingsDidChange() }
        windowControllers.forEach { $0.applyConsoleSettings() }
        settingsWindow?.sync()
    }

    func changeFontSize(by delta: Double) {
        fontSizeOverride = delta == 0 ? nil : FontSettings.clampedSize(effectiveSettings.fontSize + delta)
        applyFontToAllEditors()
        windowControllers.forEach { $0.settingsDidChange() }
    }

    private func applyFontToAllEditors() {
        Theme.apply(settings.theme)
        for doc in allDocuments { doc.editor?.apply(settings: effectiveSettings) }
        let size = effectiveSettings.fontSize
        if size != lastFontSize {
            lastFontSize = size
            plugins?.runtime.hostSettingChanged("host.editor_font_size")
        }
        if settings.textMargin != lastTextMargin {
            lastTextMargin = settings.textMargin
            plugins?.runtime.hostSettingChanged("host.text_margin")
        }
        let old = lastMarkdownWidth, new = settings.markdownWidth
        lastMarkdownWidth = new
        if old?.unit != new?.unit { plugins?.runtime.hostSettingChanged("host.text_column_unit") }
        if old?.value != new?.value { plugins?.runtime.hostSettingChanged("host.text_column") }
    }

    /// Changes settings: only these keys in settings.json, and at once in every window. False: nothing has changed and the
    /// user has been told why.
    @discardableResult
    func changeSettings(_ edits: [SettingsStore.Edit]) -> Bool {
        do {
            try settingsStore.change(edits)
            return true
        } catch {
            settingsWindow?.sync() // the controls go back to what is in effect
            reportSettingsWriteError(error)
            return false
        }
    }

    @discardableResult
    private func changeSetting(_ key: String, _ value: Any) -> Bool { changeSettings([([key], JSONValue(any: value))]) }

    /// settings.json was not written: a file that cannot be parsed is left as it is.
    func reportSettingsWriteError(_ error: Error) {
        if case SettingsFile.UpdateError.notParsable(let why) = error {
            let a = NSAlert()
            a.messageText = L("settings.json не читается, файл не изменён", "settings.json cannot be parsed; the file was left unchanged")
            a.informativeText = why
            a.alertStyle = .warning
            a.addButton(withTitle: "OK")
            Alerts.present(id: "settingsParseError", a)
        } else if quitting {
            let a = NSAlert()
            a.messageText = error.localizedDescription
            a.alertStyle = .warning
            Alerts.present(id: "settingsWriteFailed", a)
        } else {
            showError(error.localizedDescription, in: keyWindowController)
        }
    }

    // MARK: A file that cannot be read

    private func settingsReadabilityChanged() {
        settingsNoticeClosed = false
        windowControllers.forEach(showSettingsNotice)
        settingsWindow?.sync()
    }

    /// In every window; closing it in one closes it in all, until the file breaks again.
    func showSettingsNotice(in wc: MainWindowController) {
        wc.noticeBar.onOpenSettings = { [weak self] in self?.openSettingsFile() }
        wc.noticeBar.onClose = { [weak self] in
            guard let self else { return }
            self.settingsNoticeClosed = true
            self.windowControllers.forEach { $0.noticeBar.settingsAreUnreadable = false }
        }
        wc.noticeBar.settingsAreUnreadable = settingsStore.isUnreadable && !settingsNoticeClosed
    }

    static var unreadableSettingsMessage: String {
        L("Не удалось прочитать settings.json. Настройки нельзя менять, пока файл не исправлен.",
          "Cannot read settings.json. Settings cannot be changed until the file is fixed.")
    }

    /// The checkbox of a search bar: remembered for the next launch and new windows; other open bars keep theirs, as
    /// with their other checkboxes.
    func rememberSearchSpecialCharacters(_ on: Bool) {
        guard settings.searchSpecialCharacters != on else { return }
        changeSetting("searchSpecialCharacters", on)
    }

    // MARK: Language (settings window)

    /// Takes effect at the next launch: the interface never mixes languages.
    func setLanguage(_ value: String) {
        if changeSetting("language", value) { offerRestartForLanguage() }
    }

    /// Asks when the next launch would be in another language than this one.
    func offerRestartForLanguage() {
        guard InterfaceLanguage.resolve(setting: settings.language) != L10n.language else { return }
        let alert = NSAlert()
        alert.messageText = L("Перезапустить znotes, чтобы сменить язык?", "Restart znotes to change the language?")
        alert.informativeText = L("Вкладки и несохранённый текст останутся на месте.", "Your tabs and unsaved text will be kept.")
        alert.addButton(withTitle: L("Перезапустить сейчас", "Restart Now"))
        alert.addButton(withTitle: L("Позже", "Later")).keyEquivalent = "\u{1b}"
        if Alerts.present(id: "restartForLanguage", alert) == .alertFirstButtonReturn { restart() }
    }

    // MARK: Settings window

    /// "Settings…": one window for the app, created when first asked for.
    @objc func showSettings(_ sender: Any?) {
        plugins?.refreshLanguages()
        let controller = settingsWindow ?? SettingsWindowController(app: self)
        settingsWindow = controller
        controller.sync()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// settings.json as a tab.
    func openSettingsFile() {
        flushSettings()
        do { try settingsStore.createFileIfMissing() } catch { return reportSettingsWriteError(error) }
        open([AppPaths.settingsFile], in: keyWindowController)
        keyWindowController?.window?.makeKeyAndOrderFront(nil)
    }

    func setTreeSort(_ sort: TreeSort) {
        guard sort != settings.treeSort else { return }
        changeSetting("treeSort", sort.rawValue)
    }

    func toggleTreeColumn(_ column: TreeColumn) {
        let columns = TreeColumn.allCases.filter { settings.treeColumns.contains($0) != ($0 == column) }
        changeSetting("treeColumns", columns.map(\.rawValue))
    }

    // MARK: settings.json in a tab

    /// A tab showing settings.json without edits follows the file silently: our own write must not ask
    /// "changed on disk, reload?". A tab with edits keeps the usual question.
    func reloadCleanSettingsTabs() {
        let path = AppPaths.settingsFile.standardizedFileURL.resolvingSymlinksInPath().path
        for wc in windowControllers {
            for doc in wc.documents where !doc.isDirty && !doc.needsLoadFromDisk
                && doc.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == path {
                reloadKeepingSelection(doc, in: wc)
            }
        }
    }

    /// The reread replaces the whole text, which would move the cursor to the end.
    func reloadKeepingSelection(_ doc: Document, in wc: MainWindowController) {
        let old = doc.text, selection = doc.selection
        reload(doc, in: wc, encoding: doc.encoding, confirm: false)
        let new = Self.selection(selection, movedFrom: old, to: doc.text)
        if doc.wasShown { doc.editor?.textView.setSelectedRange(new) } else { doc.restoredSelection = new }
    }

    /// Where `selection` of the old text is in the new one: what follows the changed part moves with its text,
    /// the rest keeps its offset, inside the new length.
    private static func selection(_ selection: NSRange, movedFrom old: String, to new: String) -> NSRange {
        let a = Array(old.utf16), b = Array(new.utf16)
        let limit = min(a.count, b.count)
        var prefix = 0, suffix = 0
        while prefix < limit, a[prefix] == b[prefix] { prefix += 1 }
        while suffix < limit - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        // A position where text was only inserted is both before and after the change: the start of a
        // selection goes with the text behind it, a cursor or an end stays.
        func moved(_ x: Int, followsText: Bool) -> Int {
            x >= a.count - suffix && (followsText || x > prefix) ? x + b.count - a.count : min(x, b.count)
        }
        let start = moved(selection.location, followsText: selection.length > 0)
        let end = moved(NSMaxRange(selection), followsText: false)
        return NSRange(location: start, length: max(0, end - start))
    }

    // MARK: Menus

    private func toggle(_ key: String, _ path: KeyPath<AppSettings, Bool>) { changeSetting(key, !settings[keyPath: path]) }

    @objc func toggleInvisibles(_ sender: Any?) { toggle("showInvisibles", \.showInvisibles) }
    @objc func toggleWrapLines(_ sender: Any?) { toggle("wrapLines", \.wrapLines) }
    @objc func toggleMarkdownWidthLimit(_ sender: Any?) { toggle("limitMarkdownWidth", \.limitMarkdownWidth) }
    @objc func toggleToolbar(_ sender: Any?) { toggle("showToolbar", \.showToolbar) }
    @objc func toggleLineNumbers(_ sender: Any?) { toggle("showLineNumbers", \.showLineNumbers) }
    @objc func toggleCurrentLineHighlight(_ sender: Any?) { toggle("highlightCurrentLine", \.highlightCurrentLine) }
    @objc func toggleBracketHighlight(_ sender: Any?) { toggle("highlightBrackets", \.highlightBrackets) }
    @objc func toggleSyntaxHighlighting(_ sender: Any?) { toggle("syntaxHighlighting", \.syntaxHighlighting) }
    @objc func toggleJSONValidation(_ sender: Any?) { toggle("validateJSON", \.validateJSON) }
    @objc func toggleAutoCompletion(_ sender: Any?) { toggle("autoComplete", \.autoComplete) }
    @objc func toggleHTMLTagClosing(_ sender: Any?) { toggle("closeHTMLTags", \.closeHTMLTags) }
    @objc func toggleSurroundSelection(_ sender: Any?) { toggle("surroundSelection", \.surroundSelection) }
    @objc func toggleIndentWithSpaces(_ sender: Any?) { toggle("indentWithSpaces", \.indentWithSpaces) }

    @objc func setTabWidth(_ sender: Any?) {
        guard let n = (sender as? NSMenuItem)?.tag, n > 0 else { return }
        changeSetting("tabWidth", n)
    }

    @objc func setTheme(_ sender: Any?) {
        guard let tag = (sender as? NSMenuItem)?.tag, AppSettings.Theme.allCases.indices.contains(tag) else { return }
        changeSetting("theme", AppSettings.Theme.allCases[tag].rawValue)
    }
}
