import AppKit
import ZNotesCore
import ZNotesPlugins

/// A tab's document as plugins see it.
extension Document: PluginDocument {
    var pluginDocumentID: UUID { id }
    /// Plugins see a background tab's file as it is on disk: it is read when a plugin first asks, like showing the tab does.
    func pluginLoadIfNeeded() { if needsLoadFromDisk { Self.diskLoader?(self) } }
    var pluginText: NSString { editor?.textView.text ?? (text as NSString) }
    var pluginRevision: UInt64 { revision }
    var pluginFilePath: String? { fileURL?.path }
    var pluginIsDirty: Bool { isDirty }

    func pluginApply(_ edits: [(range: NSRange, text: String)], undoName: String) {
        // A background tab gets its editor now: the edit is undoable there and its changes count (`revision`).
        let editor = makeEditorIfNeeded(settings: PluginHost.shared?.app.effectiveSettings ?? AppSettings())
        // A lone LF means a new line: plugins made before files kept their breaks know no other.
        editor.textView.apply(edits.map { TextEdit($0.range, TextCodec.convertLoneFeeds($0.text, to: lineEnding)) }, actionName: undoName)
    }

    func pluginSelection() -> PluginSelection {
        guard wasShown, let tv = editor?.textView else { return PluginSelection(kind: .linear, ranges: [selection]) }
        if let b = tv.block {
            return PluginSelection(kind: .block, ranges: tv.blockSegments,
                                   block: (b.anchorLine, b.anchorColumn, b.headLine, b.headColumn))
        }
        let all = tv.allSelectionRanges
        return PluginSelection(kind: all.count > 1 ? .multi : .linear, ranges: all)
    }

    func pluginSetSelection(_ ranges: [NSRange]) {
        guard wasShown, let tv = editor?.textView else {
            restoredSelection = ranges.first ?? restoredSelection
            // A tab that was at the start of its text shows the selection when it appears.
            if restoredScrollY <= 0 { restoredTop = nil }
            return
        }
        if ranges.count == 1 { tv.setSelectedRange(ranges[0]); tv.scrollRangeToVisible(ranges[0]) } else { tv.setSelections(ranges) }
    }

    func pluginTableCursor() -> PluginTableCursor? {
        guard wasShown, let cell = editor?.textView.tableCell else { return nil }
        return PluginTableCursor(table: cell.table, row: cell.row, column: cell.column, rows: cell.grid.rows, columns: cell.grid.columns)
    }

    func pluginSetTableCursor(row: Int, column: Int, plugin: String) -> Bool {
        guard wasShown, let editor else { return false }
        return editor.decorations.setCursor(row: row, column: column, of: plugin)
    }

    func pluginVisibleRange() -> NSRange? {
        guard wasShown, let tv = editor?.textView else { return nil }
        guard tv.visibleRect.height > 0 else { return nil }
        let rows = tv.visibleRows(), length = tv.text.length
        guard let first = rows.first, let last = rows.last else { return NSRange(location: length, length: 0) }
        let start = min(first.range.location, length)
        return NSRange(location: start, length: max(0, min(NSMaxRange(last.range), length) - start))
    }

    /// Nothing to scroll in a tab that was never shown: its position is restored when it is.
    func pluginScroll(to offset: Int, center: Bool) {
        guard wasShown, let editor else { return }
        let height = editor.scrollView.contentView.bounds.height
        editor.scrollRow(at: offset) { center ? $0.midY - height / 2 : $0.minY }
    }

    func pluginRunListCommand(_ command: ListCommand, target: NSRange?) {
        let editor = makeEditorIfNeeded(settings: PluginHost.shared?.app.effectiveSettings ?? AppSettings())
        // The editor of a tab that was never shown does not have its selection yet.
        editor.textView.performListCommand(command, target: target ?? (wasShown ? nil : selection))
    }

    func pluginSetTextColumn(_ on: Bool, plugin: String) { setTextColumn(on, plugin: plugin) }

    func pluginSave(done: @escaping (Bool) -> Void) -> Bool { Self.saver?(self, done) ?? false }
}

/// Where TextKit would draw a row of the text now; `DrawnRow` is what is on the screen.
struct ScreenLine {
    /// UTF-16 range in the document (with the line break).
    let range: NSRange
    /// In the text view's coordinates.
    let rect: NSRect

    private init?(_ fragment: NSTextLayoutFragment, in tv: NSTextView, where pick: (NSTextLineFragment, Int) -> Bool) {
        guard let tcm = tv.textLayoutManager?.textContentManager else { return nil }
        let start = tcm.offset(from: tcm.documentRange.location, to: fragment.rangeInElement.location)
        let lines = fragment.textLineFragments
        guard let line = lines.first(where: { pick($0, start) }) ?? lines.last else { return nil }
        range = NSRange(location: start + line.characterRange.location, length: line.characterRange.length)
        rect = line.typographicBounds.offsetBy(dx: fragment.layoutFragmentFrame.minX + tv.textContainerOrigin.x,
                                               dy: fragment.layoutFragmentFrame.minY + tv.textContainerOrigin.y)
    }

    /// The line that shows the character at `offset`; at a soft wrap, the line that starts there.
    static func containing(_ offset: Int, in tv: NSTextView) -> ScreenLine? {
        guard let tlm = tv.textLayoutManager, let tcm = tlm.textContentManager,
              let loc = tcm.location(tcm.documentRange.location, offsetBy: offset) else { return nil }
        tlm.ensureLayout(for: NSTextRange(location: loc))
        guard let f = tlm.textLayoutFragment(for: loc) ?? last(tlm) else { return nil }
        return ScreenLine(f, in: tv) { line, start in offset < start + NSMaxRange(line.characterRange) }
    }

    private static func last(_ tlm: NSTextLayoutManager) -> NSTextLayoutFragment? {
        var f: NSTextLayoutFragment?
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.endLocation, options: [.reverse, .ensuresLayout]) { f = $0; return false }
        return f
    }
}

/// Connects the plugin runtime to windows, documents and menus. One per app.
final class PluginHost: PluginHostUI {
    nonisolated(unsafe) static var shared: PluginHost?
    unowned let app: AppController
    let runtime: PluginRuntime
    /// Errors shown to the user (also for test dumps).
    private(set) var notifications: [String] = []
    /// By plugin id, as of the last `refreshLanguages`.
    var languageStatuses: [String: PluginStore.LanguageStatus] = [:]

    init(app: AppController) {
        self.app = app
        let store = InterfaceLanguage.store ?? PluginStore()
        store.removeUnusedDirectories()
        runtime = PluginRuntime(store: store)
        runtime.language = L10n.language
        runtime.pluginTranslations = { id, en in L10n.catalog?.text(plugin: id, en) }
        runtime.ui = self
        runtime.onTabStateChange = { [weak app] in app?.markSessionChanged() }
        let rt = runtime
        Document.onPluginTextChange = { doc, range, text in rt.textChanged(doc, range: range, replacement: text) }
        // Later: the path changes in the middle of saving, when the document is not marked clean yet. DID_SAVE goes to the
        // plugins attached under the old name. `documentPathChanged` ignores a tab closed in between.
        Document.onPathChange = { doc in DispatchQueue.main.async { rt.documentPathChanged(doc) } }
        Document.diskLoader = { [unowned app] doc in
            app.loadFromDisk(doc, in: app.windowControllers.first { $0.documents.contains { $0 === doc } })
        }
        Document.saver = { [unowned app] doc, done in
            func window() -> MainWindowController? { app.windowControllers.first { $0.documents.contains { $0 === doc } } }
            guard window() != nil else { return false }
            // Later: saving can ask questions, and the plugin is in the middle of a call.
            DispatchQueue.main.async {
                guard let wc = window() else { done(false); return }
                app.save(doc, in: wc, completion: done)
            }
            return true
        }
        Document.widgetHost = runtime
        Self.shared = self
    }

    /// Loads enabled plugins; called once the first window is on screen.
    func loadEnabledPlugins() {
        runtime.commands.reserved = reservedShortcuts()
        runtime.loadEnabledPlugins()
        for (id, err) in runtime.loadErrors { notify(name: id, reason: err) }
        refreshUI()
    }

    // MARK: PluginHostUI

    func pluginDocuments() -> [PluginDocument] { app.allDocuments }
    func pluginActiveDocument() -> PluginDocument? { app.keyWindowController?.activeDocument }

    private var refreshScheduled = false
    func pluginUIChanged() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refreshUI()
        }
    }

    private var toolbarRefreshScheduled = false
    func pluginToolbarsChanged() {
        guard !toolbarRefreshScheduled else { return }
        toolbarRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.toolbarRefreshScheduled = false
            self?.app.windowControllers.forEach { $0.refreshPluginToolbar() }
        }
    }

    func pluginWasDisabled(id: String, name: String, reason: String) { notify(name: name, reason: reason) }

    func pluginPanelsChanged(_ doc: PluginDocument) {
        app.windowControllers.first { $0.activeDocument === doc }?.refreshPluginPanel()
    }

    func pluginStatusChanged(_ doc: PluginDocument) {
        app.windowControllers.first { $0.activeDocument === doc }?.scheduleStatusUpdate()
    }

    func pluginPanelOpened(_ doc: PluginDocument) {
        app.windowControllers.first { $0.activeDocument === doc }?.pluginPanelOpened()
    }

    func pluginMakePanelView(title: String) -> AnyObject { PluginPanelView(title: title) }

    func pluginRemovePanelSubviews(_ view: AnyObject) { (view as? NSView)?.subviews.forEach { $0.removeFromSuperview() } }

    func pluginSettingValue(pluginID: String, key: String) -> JSONValue? { app.settings.plugins?[pluginID]?[key] }

    func pluginEditorFontSize() -> Double { app.effectiveSettings.fontSize }
    func pluginTextMargin() -> Double { Double(app.settings.textMargin) }
    func pluginTextColumn() -> (unit: String, value: Double)? { app.settings.markdownWidth.map { ($0.unit.rawValue, Double($0.value)) } }

    /// The previous run crashed inside this plugin: it is already disabled; offer to turn it back on.
    func pluginWasDisabledAfterCrash(id: String, name: String, hostTwice: Bool) {
        // Not `name`: for a built-in plugin it may come from an installed translation.
        let name = PluginQuestions.name(store.record(id).flatMap(manifest), id: id)
        let msg = PluginQuestions.crashed(name: name, hostTwice: hostTwice)
        notifications.append(msg)
        let window = app.keyWindowController?.window
        guard !TestHooks.isActive, let window, window.isVisible, window.attachedSheet == nil else {
            Alerts.note(id: "pluginCrashed")
            NSLog("znotes: \(msg)")
            return
        }
        let a = PluginQuestions.enableAgain(message: msg)
        a.beginSheetModal(for: window) { [weak self] r in
            if r == .alertSecondButtonReturn { self?.setEnabled(id, true, in: window) }
        }
    }

    private func notify(name: String, reason: String) {
        let msg = L("Плагин «\(name)» выключен из-за ошибки: \(reason)", "Plugin “\(name)” was disabled because of an error: \(reason)")
        notifications.append(msg)
        app.showError(msg, in: app.keyWindowController)
    }

    // MARK: Menu and toolbar

    func refreshUI() {
        for wc in app.windowControllers {
            rebuildPluginsMenu(in: wc)
            wc.refreshPluginToolbar()
        }
        PluginManagerWindowController.shared?.reload()
    }

    /// Shortcuts of the host's own in-window menus (plugins may not take them).
    func reservedShortcuts() -> Set<Shortcut> {
        var set = Set<Shortcut>()
        func walk(_ m: NSMenu) {
            for i in m.items {
                if let sub = i.submenu { walk(sub); continue }
                guard !i.keyEquivalent.isEmpty else { continue }
                var mods: Shortcut.Modifiers = []
                let f = i.keyEquivalentModifierMask
                if f.contains(.command) { mods.insert(.command) }
                if f.contains(.shift) || i.keyEquivalent != i.keyEquivalent.lowercased() { mods.insert(.shift) }
                if f.contains(.option) { mods.insert(.option) }
                if f.contains(.control) { mods.insert(.control) }
                set.insert(Shortcut(key: Self.keyName(i.keyEquivalent), modifiers: mods))
            }
        }
        for m in MenuBuilder.inWindowMenus(recentMenuDelegate: nil) + [MenuBuilder.systemMainMenu()] { walk(m) }
        return set
    }

    static func keyName(_ k: String) -> String {
        switch k {
        case Keys.up: return "up"
        case Keys.down: return "down"
        case "\t": return "tab"
        case "\r": return "return"
        default: return k.lowercased()
        }
    }

    static func keyEquivalent(_ s: Shortcut) -> (String, NSEvent.ModifierFlags) {
        var f: NSEvent.ModifierFlags = []
        if s.modifiers.contains(.command) { f.insert(.command) }
        if s.modifiers.contains(.shift) { f.insert(.shift) }
        if s.modifiers.contains(.option) { f.insert(.option) }
        if s.modifiers.contains(.control) { f.insert(.control) }
        let special: [String: Int] = ["up": NSUpArrowFunctionKey, "down": NSDownArrowFunctionKey, "left": NSLeftArrowFunctionKey,
                                      "right": NSRightArrowFunctionKey, "home": NSHomeFunctionKey, "end": NSEndFunctionKey,
                                      "pageup": NSPageUpFunctionKey, "pagedown": NSPageDownFunctionKey]
        if let c = special[s.key] { return (String(Character(UnicodeScalar(c)!)), f) }
        if s.key.hasPrefix("f"), let n = Int(s.key.dropFirst()) { return (String(Character(UnicodeScalar(NSF1FunctionKey + n - 1)!)), f) }
        switch s.key {
        case "tab": return ("\t", f)
        case "space": return (" ", f)
        case "return": return ("\r", f)
        case "escape": return ("\u{1b}", f)
        case "delete": return ("\u{8}", f)
        default: return (s.key, f)
        }
    }

    func rebuildPluginsMenu(in wc: MainWindowController) {
        guard let menu = wc.menuBar.menus.first(where: { $0.identifier == MenuBuilder.pluginsMenuID }) else { return }
        menu.removeAllItems()
        menu.autoenablesItems = false
        let manage = ClosureMenuItem(title: L("Управление плагинами…", "Manage Plugins…")) { [weak self] in self?.showManager() }
        menu.addItem(manage)
        let doc = wc.activeDocument
        let enabled = runtime.instances.values.filter(\.alive).sorted { $0.id < $1.id }
        if enabled.isEmpty {
            menu.addItem(.separator())
            let none = NSMenuItem(title: runtime.store.records.allSatisfy { $0.language != nil } ? L("Плагины не установлены", "No plugins installed")
                                                                       : L("Нет включённых плагинов", "No plugins enabled"),
                                  action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        menu.addItem(.separator())
        for inst in enabled {
            let sub = NSMenu(title: runtime.text(inst.manifest.name, of: inst))
            sub.autoenablesItems = false
            sub.identifier = NSUserInterfaceItemIdentifier(inst.id)
            let attached = doc.map { runtime.isAttachedForMenu(inst, $0) } ?? false
            for c in runtime.commands.commands(of: inst.id) {
                let item = ClosureMenuItem(title: runtime.text(c.title, of: inst)) { [weak self, weak wc] in
                    guard let self, let doc = wc?.activeDocument else { return }
                    self.runtime.runCommand(pluginID: c.pluginID, commandID: c.id, doc: doc)
                }
                if let s = c.shortcut {
                    let (key, mods) = Self.keyEquivalent(s)
                    item.keyEquivalent = key
                    item.keyEquivalentModifierMask = mods
                }
                item.isEnabled = attached || c.anyTab && doc != nil
                sub.addItem(item)
            }
            if case .global = inst.manifest.activation {} else if let doc {
                if !sub.items.isEmpty { sub.addItem(.separator()) }
                let manual = runtime.tabStates[doc.id]?[inst.id]?.attached == true || runtime.isAttachedByCommand(inst.id, doc)
                let t = ClosureMenuItem(title: L("Включить для вкладки", "Enable for This Tab")) { [weak self, weak doc] in
                    guard let self, let doc else { return }
                    self.runtime.setManuallyAttached(inst.id, doc, !manual)
                }
                t.state = attached ? .on : .off
                sub.addItem(t)
            }
            let parent = NSMenuItem(title: sub.title, action: nil, keyEquivalent: "")
            parent.submenu = sub
            menu.addItem(parent)
        }
    }

    /// Shown in the tooltip of an item. A list has those of its options, if they are commands `<command>-<index>`.
    func shortcut(of item: PluginToolbarItem) -> String? {
        let commands = runtime.commands.commands(of: item.pluginID)
        func shortcut(_ id: String) -> String? { commands.first { $0.id == id }?.shortcut?.description }
        if let own = shortcut(item.commandID) { return own }
        let options = item.options.indices.compactMap { shortcut("\(item.commandID)-\($0)") }
        guard let first = options.first, let last = options.last else { return nil }
        return first == last ? first : "\(first)…\(last)"
    }

    /// Shortcuts of a plugin work in the text of the active tab and in the plugin's own panels. In the terminal, the find bar
    /// and other fields the same keys mean something else.
    func mayTakeKeys(_ pluginID: String, in wc: MainWindowController) -> Bool {
        guard let doc = wc.activeDocument, let focus = wc.window?.firstResponder as? NSView else { return false }
        if doc.editor?.textView.hasTextFocus == true { return true }
        return [false, true].contains { cover in
            guard let panel = runtime.visiblePanel(for: doc, cover: cover), panel.pluginID == pluginID, let view = panel.view as? NSView else { return false }
            return focus.isDescendant(of: view)
        }
    }

    func toolbarItems(for doc: Document) -> [PluginToolbarItem] { runtime.toolbarItems(for: doc) }

    func runToolbarItem(_ item: PluginToolbarItem, option: Int? = nil, doc: Document) {
        let cmd = option.map { "\(item.commandID):\($0)" } ?? item.commandID
        runtime.runCommand(pluginID: item.pluginID, commandID: cmd, doc: doc)
    }

    // MARK: Manager and installation

    func showManager() {
        let wc = PluginManagerWindowController.shared ?? PluginManagerWindowController(host: self)
        PluginManagerWindowController.shared = wc
        refreshLanguages()
        wc.reload()
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    /// Inspects a folder, asks the user (unless `confirm` is given, for tests), installs and enables.
    func install(from folder: URL, in window: NSWindow?, confirm: Bool? = nil, completion: ((String?) -> Void)? = nil) {
        let candidate: PluginCandidate
        do { candidate = try runtime.store.inspect(folder) } catch {
            let msg = (error as? PluginError)?.message.text(in: runtime.language) ?? error.localizedDescription
            report(msg, in: window)
            completion?(msg)
            return
        }
        let finish = { [weak self] (ok: Bool) in
            guard let self else { return }
            guard ok else { completion?(nil); return }
            do {
                if self.runtime.instances[candidate.manifest.id]?.alive == true { self.runtime.disable(candidate.manifest.id) }
                try self.changingPlugins { try self.runtime.store.install(candidate, stripQuarantine: candidate.quarantined) }
                if candidate.manifest.language == nil {
                    self.runtime.commands.reserved = self.reservedShortcuts()
                    try self.runtime.enable(candidate.manifest.id)
                }
                self.app.flushSession(synchronously: true) // the session is safe before the first init
                completion?(nil)
            } catch {
                let msg = (error as? PluginError)?.message.text(in: self.runtime.language) ?? error.localizedDescription
                self.report(msg, in: window)
                completion?(msg)
            }
            self.refreshUI()
        }
        if let confirm { finish(confirm); return }
        let alert = PluginQuestions.install(candidate)
        if let window { alert.beginSheetModal(for: window) { finish($0 == .alertFirstButtonReturn) } }
        else { finish(alert.runModal() == .alertFirstButtonReturn) }
    }

    func setEnabled(_ id: String, _ on: Bool, in window: NSWindow?) {
        if let r = store.record(id), r.language != nil {
            guard setLanguageEnabled(r, on, in: window) else { return }
        } else if on {
            runtime.commands.reserved = reservedShortcuts()
            app.flushSession(synchronously: true)
            do { try runtime.enable(id) } catch {
                report((error as? PluginError)?.message.text(in: runtime.language) ?? error.localizedDescription, in: window)
            }
        } else {
            runtime.disable(id)
        }
        refreshUI()
    }

    func uninstall(_ id: String) {
        changingPlugins { runtime.uninstall(id) }
        if app.settings.plugins?[id] != nil { try? app.settingsStore.change([(["plugins", id], nil)]) }
        app.markSessionChanged() // doc_state of the plugin leaves the session at the next write
        refreshUI()
    }

    /// Saves one plugin's settings into settings.json (only that subtree); the plugin is told when they are others now.
    func saveSettings(_ id: String, _ values: [String: JSONValue], in window: NSWindow?) -> Bool {
        do {
            try app.settingsStore.change([(["plugins", id], .object(values))])
            return true
        } catch SettingsFile.UpdateError.notParsable {
            report(L("settings.json не читается как JSON, настройки не сохранены. Исправьте файл вручную.",
                     "settings.json is not valid JSON; settings were not saved. Fix the file by hand."), in: window)
        } catch {
            report(error.localizedDescription, in: window)
        }
        return false
    }

    func report(_ msg: String, in window: NSWindow?) {
        notifications.append(msg)
        if let window, window.isVisible, window.attachedSheet == nil, !TestHooks.isActive {
            let a = NSAlert()
            a.messageText = msg
            a.beginSheetModal(for: window)
        } else {
            app.showError(msg, in: app.keyWindowController)
        }
    }
}

extension PluginRuntime {
    func isAttachedForMenu(_ inst: PluginInstance, _ doc: PluginDocument) -> Bool { attachedPlugins(doc).contains { $0 === inst } }
}
