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
        editor.textView.apply(edits.map { TextEdit($0.range, $0.text) }, actionName: undoName)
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
        guard wasShown, let tv = editor?.textView else { restoredSelection = ranges.first ?? restoredSelection; return }
        if ranges.count == 1 { tv.setSelectedRange(ranges[0]); tv.scrollRangeToVisible(ranges[0]) } else { tv.setSelections(ranges) }
    }

    func pluginVisibleRange() -> NSRange? {
        guard wasShown, let tv = editor?.textView else { return nil }
        let rect = tv.visibleRect
        guard rect.height > 0 else { return nil }
        // Half a point inside: a line whose last pixels touch the edge is not visible.
        let top = ScreenLine.at(y: rect.minY + 0.5, in: tv), bottom = ScreenLine.at(y: rect.maxY - 0.5, in: tv)
        let length = tv.text.length
        let start = min(top?.range.location ?? 0, length)
        return NSRange(location: start, length: max(0, min(bottom.map { NSMaxRange($0.range) } ?? length, length) - start))
    }

    /// Nothing to scroll in a tab that was never shown: its position is restored when it is.
    func pluginScroll(to offset: Int, center: Bool) {
        guard wasShown, let editor else { return }
        let tv = editor.textView, clip = editor.scrollView.contentView
        // Heights above the target are estimates until TextKit has laid the text out there: scrolling lays it out and
        // may move the line, so repeat until it stays in place.
        for _ in 0..<8 {
            guard let line = ScreenLine.containing(offset, in: tv) else { return }
            let bottom = max(tv.frame.height, line.rect.maxY + tv.textContainerInset.height)
            if bottom > tv.frame.height { tv.setFrameSize(NSSize(width: tv.frame.width, height: bottom)) }
            let wanted = center ? line.rect.midY - clip.bounds.height / 2 : line.rect.minY
            let y = max(0, min(wanted, bottom - clip.bounds.height))
            if abs(clip.bounds.minY - y) < 0.25 { break }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y)) // x stays: long unwrapped lines keep their position
            editor.scrollView.reflectScrolledClipView(clip)
            tv.textLayoutManager?.textViewportLayoutController.layoutViewport()
        }
    }
}

/// One line on screen: a wrapped paragraph has several.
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

    /// The line at `y` of the text view; the last one below the text.
    static func at(y: CGFloat, in tv: NSTextView) -> ScreenLine? {
        guard let tlm = tv.textLayoutManager else { return nil }
        let y = max(0, y - tv.textContainerOrigin.y)
        guard let f = tlm.textLayoutFragment(for: NSPoint(x: 0, y: y)) ?? last(tlm) else { return nil }
        return ScreenLine(f, in: tv) { line, _ in f.layoutFragmentFrame.minY + line.typographicBounds.maxY > y }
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
        let store = PluginStore()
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

    func pluginWasDisabled(id: String, name: String, reason: String) { notify(name: name, reason: reason) }

    func pluginPanelsChanged(_ doc: PluginDocument) {
        app.windowControllers.first { $0.activeDocument === doc }?.refreshPluginPanel()
    }

    func pluginMakePanelView(title: String) -> AnyObject { PluginPanelView(title: title) }

    func pluginRemovePanelSubviews(_ view: AnyObject) { (view as? NSView)?.subviews.forEach { $0.removeFromSuperview() } }

    func pluginSettingValue(pluginID: String, key: String) -> JSONValue? { app.settings.plugins?[pluginID]?[key] }

    func pluginEditorFontSize() -> Double { app.effectiveSettings.fontSize }

    /// The previous run crashed inside this plugin: it is already disabled; offer to turn it back on.
    func pluginWasDisabledAfterCrash(id: String, name: String, hostTwice: Bool) {
        let msg = hostTwice
            ? L("Плагин «\(name)» выключен: znotes дважды подряд аварийно завершился, когда выполнял его запрос. Возможно, ошибка не в плагине.",
                "Plugin “\(name)” was disabled: znotes crashed twice in a row while handling its request. The error may not be in the plugin.")
            : L("Плагин «\(name)» выключен: в прошлый раз znotes аварийно завершился во время его работы.",
                "Plugin “\(name)” was disabled: znotes crashed while it was running last time.")
        notifications.append(msg)
        let window = app.keyWindowController?.window
        guard !TestHooks.isActive, let window, window.isVisible, window.attachedSheet == nil else {
            Alerts.note(id: "pluginCrashed")
            NSLog("znotes: \(msg)")
            return
        }
        let a = NSAlert()
        a.messageText = msg
        a.informativeText = L("Вкладки восстановлены. Если плагин снова уронит znotes, он снова будет выключен.",
                              "Tabs were restored. If the plugin crashes znotes again, it is disabled again.")
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: L("Включить снова", "Enable Again"))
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
                item.isEnabled = attached
                sub.addItem(item)
            }
            if case .global = inst.manifest.activation {} else if let doc {
                if !sub.items.isEmpty { sub.addItem(.separator()) }
                let manual = runtime.tabStates[doc.id]?[inst.id]?.attached == true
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

    /// Text of the confirmation shown before installing: name, version, API, permissions, warnings.
    func installSummary(_ c: PluginCandidate) -> (title: String, text: String) {
        let m = c.manifest
        if let language = m.language {
            let name = m.name.value(language)
            var lines = [L("Версия: \(m.version)", "Version: \(m.version)"), L("Код языка: \(language.code)", "Language code: \(language.code)"),
                         "id: \(m.id)"]
            if let d = m.description { lines.append(d.value(runtime.language)) }
            lines.append(L("Это перевод интерфейса: в плагине только тексты, кода нет.",
                           "This is a translation of the interface: the plugin has only texts and no code."))
            if c.replaces != nil { lines.append(L("Установленная версия будет заменена.", "The installed version will be replaced.")) }
            return (L("Установить язык «\(name)»?", "Install the language “\(name)”?"), lines.joined(separator: "\n\n"))
        }
        var lines = [
            L("Версия: \(m.version)", "Version: \(m.version)"),
            L("API: v\(m.apiVersion)", "API: v\(m.apiVersion)"),
            "id: \(m.id)",
        ]
        if let d = m.description { lines.append(d.value(runtime.language)) }
        let perms = m.permissions.map { p in PluginManifest.knownPermissions[p].map { "• " + $0.text(in: runtime.language) } ?? "• \(p)" }
        if !perms.isEmpty { lines.append(L("Разрешения:", "Permissions:") + "\n" + perms.joined(separator: "\n")) }
        lines.append(L("Плагин работает с вашими правами, изоляции нет. Устанавливайте только плагины, которым доверяете.",
                       "The plugin runs with your permissions; there is no isolation. Install only plugins you trust."))
        if c.quarantined {
            lines.append(L("⚠︎ Плагин скачан из интернета: znotes загрузит его код с вашими правами.",
                           "⚠︎ The plugin was downloaded from the internet: znotes will load its code with your permissions."))
        }
        if c.replaces != nil { lines.append(L("Установленная версия будет заменена.", "The installed version will be replaced.")) }
        return (L("Установить плагин «\(m.name.value(runtime.language))»?", "Install plugin “\(m.name.value(runtime.language))”?"),
                lines.joined(separator: "\n\n"))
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
        let s = installSummary(candidate)
        let alert = NSAlert()
        alert.messageText = s.title
        alert.informativeText = s.text
        alert.alertStyle = candidate.quarantined ? .critical : .warning
        alert.addButton(withTitle: L("Установить", "Install"))
        alert.addButton(withTitle: L("Отмена", "Cancel"))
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
        try? SettingsFile.update(["plugins", id], to: nil)
        app.reloadPluginSettings()
        app.markSessionChanged() // doc_state of the plugin leaves the session at the next write
        refreshUI()
    }

    /// Saves one plugin's settings into settings.json (only that subtree) and tells the plugin.
    func saveSettings(_ id: String, _ values: [String: JSONValue], in window: NSWindow?) -> Bool {
        do {
            try SettingsFile.update(["plugins", id], to: .object(values))
        } catch {
            report(L("settings.json не читается как JSON, настройки не сохранены. Исправьте файл вручную.",
                     "settings.json is not valid JSON; settings were not saved. Fix the file by hand."), in: window)
            return false
        }
        app.reloadPluginSettings()
        runtime.settingsChanged(pluginID: id)
        return true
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
