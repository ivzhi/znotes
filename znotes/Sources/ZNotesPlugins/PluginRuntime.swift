import Darwin
import Foundation
import ZNotesCore
import ZNotesPluginABI

// MARK: - What the runtime needs from the app

/// Selection as the editor sees it.
public struct PluginSelection: Equatable, Sendable {
    public enum Kind: UInt32, Sendable { case linear = 0, multi = 1, block = 2 }
    public var kind: Kind
    public var ranges: [NSRange]
    /// Block rectangle: anchor line/visual column, head line/visual column.
    public var block: (anchorLine: Int, anchorColumn: Int, headLine: Int, headColumn: Int)?

    public init(kind: Kind, ranges: [NSRange], block: (anchorLine: Int, anchorColumn: Int, headLine: Int, headColumn: Int)? = nil) {
        self.kind = kind
        self.ranges = ranges
        self.block = block
    }

    public static func == (a: PluginSelection, b: PluginSelection) -> Bool {
        a.kind == b.kind && a.ranges == b.ranges && a.block.map { [$0.0, $0.1, $0.2, $0.3] } == b.block.map { [$0.0, $0.1, $0.2, $0.3] }
    }
}

/// A tab's document as plugins see it. Implemented by the app (and by fakes in tests).
public protocol PluginDocument: AnyObject {
    var pluginDocumentID: UUID { get }
    /// Reads the file of a tab that was not loaded yet. Host functions call it before anything below; the getters
    /// themselves never touch the disk.
    func pluginLoadIfNeeded()
    /// Current text (UTF-16 indexing).
    var pluginText: NSString { get }
    /// Bumped on every change of the text.
    var pluginRevision: UInt64 { get }
    var pluginFilePath: String? { get }
    var pluginIsDirty: Bool { get }
    /// Applies validated, sorted, non-overlapping edits (offsets relative to the current text) as one undo step.
    func pluginApply(_ edits: [(range: NSRange, text: String)], undoName: String)
    func pluginSelection() -> PluginSelection
    func pluginSetSelection(_ ranges: [NSRange])
    /// The cell with the cursor; nil: the cursor is in no grid.
    func pluginTableCursor() -> PluginTableCursor?
    /// Which of the cells at the caret has the cursor, until the caret moves. The grid may come later. False: there are several
    /// selections, or the table is of another plugin than `plugin`.
    func pluginSetTableCursor(row: Int, column: Int, plugin: String) -> Bool
    /// From the first visible screen line to the end of the last one.
    func pluginVisibleRange() -> NSRange?
    /// Puts the screen line of `offset` at the top (or the center) of the visible area.
    func pluginScroll(to offset: Int, center: Bool)
    /// Puts checked decorations in place of what the layer had. Throws `DecorationStore.Refusal`.
    func pluginSetDecorations(_ decorations: [Decoration], layer: DecorationStore.LayerID, revision: UInt64) throws
    func pluginClearDecorations(_ layer: DecorationStore.LayerID)
    /// The plugin wants the text as a column of the width in the settings. The document keeps it until the plugin takes it
    /// back or `pluginRemoveDecorations`.
    func pluginSetTextColumn(_ on: Bool, plugin: String)
    func pluginRemoveDecorations(of plugin: String)
    /// On the lines of `target`: the selection and the scroll position stay; nil: on the current selection, as from the menu.
    func pluginRunListCommand(_ command: ListCommand, target: NSRange?)
    /// Saves the file as ⌘S does. False: impossible now, `done` is not called. Otherwise `done` comes after this call
    /// returns: false when the user cancelled or the file was not written.
    func pluginSave(done: @escaping (Bool) -> Void) -> Bool
}

/// The cell of a grid that has the cursor.
public struct PluginTableCursor: Equatable, Sendable {
    public var table: DecorationStore.WidgetID
    /// From 0; row 0 is the header.
    public var row: Int, column: Int
    /// Of the grid.
    public var rows: Int, columns: Int

    public init(table: DecorationStore.WidgetID, row: Int, column: Int, rows: Int, columns: Int) {
        self.table = table
        (self.row, self.column) = (row, column)
        (self.rows, self.columns) = (rows, columns)
    }
}

/// The app side: documents, UI refresh and user-visible messages.
public protocol PluginHostUI: AnyObject {
    func pluginDocuments() -> [PluginDocument]
    func pluginActiveDocument() -> PluginDocument?
    /// Commands or toolbars changed: rebuild the Plugins menu and the toolbar.
    func pluginUIChanged()
    /// Only toolbars changed. A plugin may do it on every key.
    func pluginToolbarsChanged()
    /// The text of plugins in the status bar of a document changed (`PluginRuntime.status`). A plugin may do it on every key.
    func pluginStatusChanged(_ doc: PluginDocument)
    /// znotes disabled a plugin because of an error; tell the user.
    func pluginWasDisabled(id: String, name: String, reason: String)
    /// User value of a plugin setting from settings.json (nil: use the manifest default).
    func pluginSettingValue(pluginID: String, key: String) -> JSONValue?
    /// Font size of the text in points, zoom included (`host.editor_font_size`).
    func pluginEditorFontSize() -> Double
    /// The setting for the margins of the text in points (`host.text_margin`).
    func pluginTextMargin() -> Double
    /// The width of a column of text in the settings, "characters" or "percent" (`host.text_column_unit`,
    /// `host.text_column`); nil: it is not limited.
    func pluginTextColumn() -> (unit: String, value: Double)?
    /// The previous run crashed in this plugin (`hostTwice`: the last two runs crashed in the host inside its calls);
    /// it was disabled before loading. Offer "Enable Again".
    func pluginWasDisabledAfterCrash(id: String, name: String, hostTwice: Bool)
    /// The visible panel of a document changed (`PluginRuntime.visiblePanel`).
    func pluginPanelsChanged(_ doc: PluginDocument)
    /// A command of the user opened the panel of a document, also when it is visible already. Comes before
    /// `pluginPanelsChanged`.
    func pluginPanelOpened(_ doc: PluginDocument)
    /// A new empty container view for a panel.
    func pluginMakePanelView(title: String) -> AnyObject
    /// The panel is gone: remove what the plugin left in its container.
    func pluginRemovePanelSubviews(_ view: AnyObject)
}

public extension PluginHostUI {
    func pluginPanelOpened(_ doc: PluginDocument) {}
    func pluginStatusChanged(_ doc: PluginDocument) {}
    func pluginTextColumn() -> (unit: String, value: Double)? { nil }
    func pluginToolbarsChanged() { pluginUIChanged() }
}

// MARK: - Runtime

/// A toolbar item a plugin set.
public struct PluginToolbarItem: Equatable, Sendable {
    public enum Kind: UInt32, Sendable { case button = 0, toggle = 1, dropdown = 2, separator = 3 }
    public var pluginID: String
    public var kind: Kind
    public var state: UInt32
    public var id: String
    public var title: String
    public var symbol: String
    public var commandID: String
    public var options: [String]

    public var isOn: Bool { state & UInt32(ZN_TB_STATE_ON) != 0 }
    public var isEnabled: Bool { state & UInt32(ZN_TB_STATE_DISABLED) == 0 }
    /// A dropdown whose button always has its title: no option is ever shown on it.
    public var isTitleOnly: Bool { state & UInt32(ZN_TB_STATE_TITLE_ONLY) != 0 }
    /// The chosen option of a dropdown; nil when none is, there is no such option, or the button shows only its title.
    public var selectedOption: Int? {
        if isTitleOnly { return nil }
        let i = Int((state & UInt32(ZN_TB_STATE_SELECTED_MASK)) >> UInt32(ZN_TB_STATE_SELECTED_SHIFT)) - 1
        return options.indices.contains(i) ? i : nil
    }
}

/// A loaded, enabled plugin.
public final class PluginInstance {
    public let handle: UInt64
    public let manifest: PluginManifest
    public let directory: URL
    /// Shipped with znotes: language plugins translate its texts.
    let builtin: Bool
    /// CrashGuard slot: calls into this plugin are marked with it.
    let slot: UInt32
    weak var runtime: PluginRuntime?
    var api = ZnPluginApiV1()
    var apiSize = 0
    public internal(set) var alive = true
    /// Set by report_error / a panic during a call; applied when the outermost call returns.
    var pendingError: LMessage?
    var pendingPanic = false
    var pendingPosts: [UInt64: (fn: @convention(c) (UnsafeMutableRawPointer?) -> Void, data: UnsafeMutableRawPointer?,
                                drop: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?)] = [:]
    var nextPost: UInt64 = 1
    /// Toolbar items per document handle (0 = every attached tab).
    var toolbars: [UInt64: [PluginToolbarItem]] = [:]
    var callDepth = 0
    /// Documents (handles) this plugin got DOC_ATTACHED for and not yet DOC_DETACHED.
    var attached: Set<UInt64> = []
    /// Texts in the status bar by document handle.
    var statuses: [UInt64: String] = [:]
    /// `deinit` is running.
    var stopping = false

    init(handle: UInt64, manifest: PluginManifest, directory: URL, builtin: Bool = false, slot: UInt32 = 0) {
        self.handle = handle
        self.builtin = builtin
        self.slot = slot
        self.manifest = manifest
        self.directory = directory
    }

    public var id: String { manifest.id }
}

/// Runs plugins: loads them, implements the host function table, routes events and commands.
///
/// Everything here runs on the main thread, except the few host functions documented as thread-safe.
public final class PluginRuntime {
    public let store: PluginStore
    public let commands = CommandRegistry()
    public weak var ui: PluginHostUI?
    public private(set) var instances: [String: PluginInstance] = [:]
    /// Errors of plugins that are enabled but failed to load, by id.
    public private(set) var loadErrors: [String: String] = [:]
    /// Per-tab plugin state (doc_state bytes and manual attachment), by document id and plugin id.
    public internal(set) var tabStates: [UUID: [String: TabPluginState]] = [:]
    /// Language of the interface. Set before the plugins are loaded: they ask for it once.
    public var language = LanguageTag.russian
    /// Texts of built-in plugins from the active language plugin, by plugin id and English text. Installed plugins bring
    /// their own translations and never get here.
    public var pluginTranslations: ((_ pluginID: String, _ en: String) -> String?)?
    /// Called when per-tab plugin state changes (the session must be written).
    public var onTabStateChange: (() -> Void)?
    /// Plugin disabled at this launch because the previous run crashed in it.
    public private(set) var crashedLastTime: String?

    // Global handle tables: C callbacks only get a handle.
    nonisolated(unsafe) static var liveInstances: [UInt64: PluginInstance] = [:]
    nonisolated(unsafe) static var nextHandle: UInt64 = 0x1000
    private var docHandles: [ObjectIdentifier: UInt64] = [:]
    private var docsByHandle: [UInt64: WeakDoc] = [:]
    private struct WeakDoc { weak var doc: PluginDocument? }

    // Event delivery: no nested delivery while a plugin is in a call.
    private var deliveringDepth = 0
    private var queuedEvents: [() -> Void] = []
    private var selectionChangeScheduled: Set<UInt64> = []
    private var scrollScheduled: Set<UInt64> = []
    private var lastScrollSent: [UInt64: TimeInterval] = [:]
    /// The visible range plugins are expected to know: at the last SCROLL, or when it was first checked or asked for.
    private var lastVisible: [UInt64: NSRange?] = [:]
    /// Plugins may know another range than `lastVisible`: they need a SCROLL after the next layout even if it is equal.
    private var visibleOutdated: Set<UInt64> = []
    private var visibleCheckScheduled: Set<UInt64> = []
    /// SCROLL is sent at most once per this interval and document.
    static let frameInterval: TimeInterval = 1.0 / 60
    /// Live panels by handle (see Panels.swift).
    var panels: [UInt64: PluginPanel] = [:]
    /// Commands running now: a panel shown meanwhile was asked for by the user.
    private(set) var commandDepth = 0

    public init(store: PluginStore) {
        self.store = store
    }

    static func newHandle() -> UInt64 {
        nextHandle += 1
        return nextHandle
    }

    // MARK: Documents

    /// The stable handle of a document (created on first use).
    public func handle(for doc: PluginDocument) -> UInt64 {
        let key = ObjectIdentifier(doc)
        if let h = docHandles[key], docsByHandle[h]?.doc === doc { return h }
        let h = Self.newHandle()
        docHandles[key] = h
        docsByHandle[h] = WeakDoc(doc: doc)
        return h
    }

    func document(_ h: UInt64) -> PluginDocument? { docsByHandle[h]?.doc }

    /// Every document a plugin may have a handle of.
    var knownDocuments: [PluginDocument] { docsByHandle.values.compactMap(\.doc) }

    /// What the manifest and the user say. Who actually is attached: `attachedPlugins`.
    private func shouldAttach(_ inst: PluginInstance, _ doc: PluginDocument) -> Bool {
        if isAttachedByCommand(inst.id, doc) { return true }
        switch inst.manifest.activation {
        case .global: return true
        case .extensions(let exts):
            let ext = ((doc.pluginFilePath ?? "") as NSString).pathExtension.lowercased()
            return exts.contains(ext) || tabStates[doc.pluginDocumentID]?[inst.id]?.attached == true
        case .manual: return tabStates[doc.pluginDocumentID]?[inst.id]?.attached == true
        }
    }

    /// Did a command for any tab attach the plugin? The session remembers it together with the panels: a restart does not
    /// close the tab.
    public func isAttachedByCommand(_ pluginID: String, _ doc: PluginDocument) -> Bool {
        tabStates[doc.pluginDocumentID]?[pluginID]?.attachedByCommand == true
    }

    /// Ends what a command for any tab began. The panels do not come back by themselves the next time, unless the plugin
    /// stays attached for another reason.
    private func forgetCommandAttachment(_ pluginID: String, _ doc: PluginDocument) {
        guard isAttachedByCommand(pluginID, doc), var s = tabStates[doc.pluginDocumentID]?[pluginID] else { return }
        s.attachedByCommand = nil
        setTabState(doc.pluginDocumentID, pluginID, s)
        if !(instances[pluginID].map { shouldAttach($0, doc) } ?? (s.attached == true)) { hidePanelRecords(of: pluginID, in: doc) }
        onTabStateChange?()
    }

    /// Did the plugin get DOC_ATTACHED for this document?
    func isTold(_ inst: PluginInstance, _ doc: PluginDocument) -> Bool {
        docHandles[ObjectIdentifier(doc)].map { docsByHandle[$0]?.doc === doc && inst.attached.contains($0) } ?? false
    }

    /// Plugins attached to the document: they got DOC_ATTACHED and receive its events.
    public func attachedPlugins(_ doc: PluginDocument) -> [PluginInstance] {
        guard !instances.isEmpty else { return [] }
        return instances.values.filter { $0.alive && isTold($0, doc) }.sorted { $0.id < $1.id }
    }

    /// Brings the attachments of an open document in line with the rules and tells the plugins whose state changed,
    /// so DOC_ATTACHED and DOC_DETACHED come exactly once however often this runs.
    private func updateAttachments(_ doc: PluginDocument, only: PluginInstance? = nil) {
        guard !instances.isEmpty, ui?.pluginDocuments().contains(where: { $0 === doc }) == true else { return }
        for inst in (only.map { [$0] } ?? instances.values.sorted { $0.id < $1.id }) where inst.alive {
            let want = shouldAttach(inst, doc)
            guard want != isTold(inst, doc) else { continue }
            if want {
                inst.attached.insert(handle(for: doc))
                send(ZN_EV_DOC_ATTACHED, doc: doc, to: [inst])
            } else {
                detach(inst, doc)
            }
        }
    }

    /// Decorations and panels go first (PANEL_DESTROYED), then DOC_DETACHED.
    private func detach(_ inst: PluginInstance, _ doc: PluginDocument) {
        inst.attached.remove(handle(for: doc))
        setStatus(inst, doc, "")
        removeDecorations(of: inst, in: doc)
        removePanels(of: inst, in: doc)
        send(ZN_EV_DOC_DETACHED, doc: doc, to: [inst])
    }

    /// "Plugins › X › Enable for This Tab" (manual activation). Off: also what a command for any tab attached.
    public func setManuallyAttached(_ pluginID: String, _ doc: PluginDocument, _ on: Bool) {
        var s = tabStates[doc.pluginDocumentID]?[pluginID] ?? TabPluginState()
        s.attached = on ? true : nil
        setTabState(doc.pluginDocumentID, pluginID, s)
        if !on { forgetCommandAttachment(pluginID, doc) }
        guard let inst = instances[pluginID], inst.alive else { return }
        updateAttachments(doc, only: inst)
        ui?.pluginUIChanged()
    }

    func setTabState(_ doc: UUID, _ plugin: String, _ s: TabPluginState) {
        var m = tabStates[doc] ?? [:]
        m[plugin] = s.isEmpty ? nil : s
        tabStates[doc] = m.isEmpty ? nil : m
    }

    /// Session restore.
    public func restoreTabState(_ doc: UUID, _ states: [String: TabPluginState]?) { tabStates[doc] = states }

    /// What the session stores for a tab. State of uninstalled plugins is dropped here.
    public func tabStateForSession(_ doc: UUID) -> [String: TabPluginState]? {
        guard let m = tabStates[doc] else { return nil }
        let installed = Set(store.records.map(\.id))
        let kept = m.filter { installed.contains($0.key) }
        return kept.isEmpty ? nil : kept
    }

    // MARK: Enable / disable

    /// Loads every enabled plugin, in id order (that order decides shortcut conflicts). A plugin the previous run
    /// crashed in is disabled first and not loaded.
    public func loadEnabledPlugins() {
        // Language plugins have nothing to load. Nothing enabled: inflight is not even read.
        let enabled = store.records.filter { $0.enabled && $0.language == nil }
        guard !enabled.isEmpty else { return }
        startCrashGuard()
        for r in enabled where store.record(r.id)?.enabled == true { _ = try? enable(r.id, persist: false) }
    }

    /// Opens CrashGuard once (on the first load) and disables the previous run's culprit.
    private func startCrashGuard() {
        guard !CrashGuard.isLive else { return }
        guard let culprit = CrashGuard.start(pluginsDirectory: store.root), let r = store.record(culprit.id), r.enabled else { return }
        let id = culprit.id
        let reason: LMessage = switch culprit.kind {
        case .plugin: LMessage("в прошлый раз znotes аварийно завершился во время работы плагина",
                               "znotes crashed while this plugin was running last time")
        case .hostTwice: LMessage("znotes дважды подряд аварийно завершился, когда выполнял запрос этого плагина. Возможно, ошибка не в плагине",
                                  "znotes crashed twice in a row while handling a request from this plugin. The error may not be in the plugin")
        }
        store.setEnabled(id, false, reason: reason)
        let name = (try? ManifestValidator.read(folder: store.directory(of: r))).map { text($0.name, of: r) } ?? id
        crashedLastTime = id
        ui?.pluginWasDisabledAfterCrash(id: id, name: name, hostTwice: culprit.kind == .hostTwice)
    }

    /// Loads and initializes a plugin, then attaches it to open documents. Throws a user-readable PluginError.
    @discardableResult
    public func enable(_ id: String, persist: Bool = true) throws -> PluginInstance {
        if let i = instances[id], i.alive { return i }
        guard let record = store.record(id), record.language == nil else { throw PluginError.notInstalled(id) }
        let dir = store.directory(of: record)
        do {
            let manifest = try ManifestValidator.read(folder: dir)
            startCrashGuard()
            let slot = CrashGuard.slot(id)
            let lib = try PluginLoader.load(folder: dir, manifest: manifest, slot: slot)
            let inst = PluginInstance(handle: Self.newHandle(), manifest: manifest, directory: dir, builtin: record.builtin == true, slot: slot)
            inst.runtime = self
            // The host offers a zeroed table of its size; the plugin writes up to that and reports its own size.
            let cap = MemoryLayout<ZnPluginApiV1>.size
            let table = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16)
            defer { table.deallocate() }
            memset(table, 0, cap)
            table.storeBytes(of: UInt32(cap), as: UInt32.self)
            Self.setInstance(inst.handle, inst)
            let rc = callPlugin(inst) { lib.entry(Self.hostTable, table.assumingMemoryBound(to: ZnPluginApiV1.self)) }
            guard rc == ZN_OK else { Self.setInstance(inst.handle, nil); throw PluginError.entryFailed(rc) }
            let size = Int(table.load(as: UInt32.self))
            guard size >= Self.minPluginTableSize else {
                Self.setInstance(inst.handle, nil)
                throw PluginError.pluginTableTooSmall(UInt32(size))
            }
            // Read only what both sides know; the rest stays zero (= absent optional functions).
            var api = ZnPluginApiV1()
            withUnsafeMutableBytes(of: &api) { $0.copyMemory(from: UnsafeRawBufferPointer(start: table, count: min(size, cap))) }
            api.struct_size = UInt32(size)
            inst.api = api
            inst.apiSize = size
            instances[id] = inst
            loadErrors[id] = nil
            let initRC = callPlugin(inst) { api.`init`!(api.ctx, inst.handle) }
            if initRC != ZN_OK || !inst.alive {
                if inst.alive { finishDisable(inst, reason: PluginError.initFailed(initRC).message, callDeinit: false) }
                throw PluginError.initFailed(initRC)
            }
            if persist { store.setEnabled(id, true) }
            for doc in ui?.pluginDocuments() ?? [] { updateAttachments(doc, only: inst) }
            if let active = ui?.pluginActiveDocument() { send(ZN_EV_ACTIVE_DOC_CHANGED, doc: active, to: [inst]) }
            ui?.pluginUIChanged()
            return inst
        } catch let e as PluginError {
            loadErrors[id] = e.message.text(in: language)
            if persist { store.setEnabled(id, false, reason: e.message) }
            ui?.pluginUIChanged()
            throw e
        }
    }

    // The smallest structs of v1, ZN_*_MIN_SIZE of the header. They end at a field, not at the size of the struct: a field
    // added later must not refuse plugins built before it.
    static var minPluginTableSize: Int { MemoryLayout<ZnPluginApiV1>.offset(of: \ZnPluginApiV1.on_command)! + MemoryLayout<UnsafeRawPointer>.size }
    static var minEditSize: Int { MemoryLayout<ZnEdit>.offset(of: \ZnEdit.text)! + MemoryLayout<ZnStr>.size }
    static var minTableSize: Int { MemoryLayout<ZnTable>.offset(of: \ZnTable.cells)! + MemoryLayout<ZnArray>.size }
    static var minLayoutSize: Int { MemoryLayout<ZnLayout>.offset(of: \ZnLayout.rule_width)! + MemoryLayout<Float>.size }
    static var minSyntaxSize: Int { MemoryLayout<ZnSyntax>.offset(of: \ZnSyntax.language)! + MemoryLayout<ZnStr>.size }
    static var minWidgetTextSize: Int { MemoryLayout<ZnWidgetText>.offset(of: \ZnWidgetText.text)! + MemoryLayout<ZnStr>.size }

    /// Turned off by the user: deinit, then everything the plugin added is removed.
    public func disable(_ id: String) {
        store.setEnabled(id, false)
        loadErrors[id] = nil
        guard let inst = instances[id], inst.alive else { ui?.pluginUIChanged(); return }
        finishDisable(inst, reason: nil, callDeinit: true)
    }

    /// Removes the plugin and its settings subtree (the caller removes settings.json part).
    public func uninstall(_ id: String) {
        if let inst = instances[id], inst.alive { finishDisable(inst, reason: nil, callDeinit: true) }
        instances[id] = nil
        loadErrors[id] = nil
        store.uninstall(id)
        ui?.pluginUIChanged()
    }

    private func finishDisable(_ inst: PluginInstance, reason: LMessage?, callDeinit: Bool) {
        guard inst.alive else { return }
        if callDeinit, let deinitFn = inst.api.deinit {
            inst.stopping = true
            // Before `deinit`: the plugin is told about every view of its widgets.
            removeDecorations(of: inst)
            _ = callPlugin(inst, checkResult: false) {
                deinitFn(inst.api.ctx)
                inst.alive = false // events queued by calls from deinit must not reach the freed plugin
                return ZnStatus(ZN_OK)
            }
        }
        inst.alive = false
        Self.setInstance(inst.handle, nil)
        commands.removeAll(pluginID: inst.id)
        inst.toolbars = [:]
        inst.attached = []
        let statuses = inst.statuses
        inst.statuses = [:]
        for h in statuses.keys { document(h).map { ui?.pluginStatusChanged($0) } }
        removeDecorations(of: inst)
        removePanels(of: inst)
        // Queued main-thread callbacks never run; their data is released by drop_fn.
        let posts = inst.pendingPosts
        inst.pendingPosts = [:]
        for p in posts.values { CrashGuard.plugin(inst.slot) { p.drop?(p.data) } }
        if let reason {
            store.setEnabled(inst.id, false, reason: reason)
            ui?.pluginWasDisabled(id: inst.id, name: text(inst.manifest.name, of: inst), reason: reason.text(in: language))
        }
        ui?.pluginUIChanged()
    }

    /// Any call into plugin code. Decides what a return code means and applies a pending disable when the
    /// outermost call returns.
    @discardableResult
    func callPlugin(_ inst: PluginInstance, checkResult: Bool = true, _ body: () -> ZnStatus) -> ZnStatus {
        inst.callDepth += 1
        deliveringDepth += 1
        let rc = CrashGuard.plugin(inst.slot, body)
        deliveringDepth -= 1
        inst.callDepth -= 1
        if checkResult, inst.alive {
            if rc == ZN_ERR_PANIC {
                inst.pendingError = inst.pendingError ?? LMessage("паника без сообщения", "panic without a message")
                inst.pendingPanic = true
            } else if !Self.isSafe(rc) {
                inst.pendingError = inst.pendingError ?? LMessage("неожиданный код возврата \(rc)", "unexpected return code \(rc)")
            }
        }
        if inst.callDepth == 0, inst.alive, let err = inst.pendingError {
            inst.pendingError = nil
            let panic = inst.pendingPanic
            inst.pendingPanic = false
            finishDisable(inst, reason: err, callDeinit: !panic)
        }
        if deliveringDepth == 0 { drainEvents() }
        return rc
    }

    /// Codes that do not disable a plugin: OK, "nothing to do" and host errors passed back.
    static func isSafe(_ rc: ZnStatus) -> Bool { rc == ZN_OK || rc == ZN_ERR_PLUGIN || (rc < 0 && rc >= -99) }

    func L(_ ru: LText, _ en: LText) -> String { L10n.text(ru, en, in: language) }

    // MARK: Languages

    func translation(of en: String, pluginID: String, builtin: Bool) -> String? {
        guard builtin, !en.isEmpty, let text = pluginTranslations?(pluginID, en), !text.isEmpty else { return nil }
        return text
    }

    /// What to show for a text of a plugin: the active language plugin first (built-in plugins only), then the plugin's
    /// own translation, then English, then what there is.
    private func text(_ t: LocalizedText, pluginID: String, builtin: Bool) -> String {
        t.english.flatMap { translation(of: $0, pluginID: pluginID, builtin: builtin) } ?? t.value(language)
    }

    public func text(_ t: LocalizedText, of inst: PluginInstance) -> String { text(t, pluginID: inst.id, builtin: inst.builtin) }

    /// Also for a plugin that is not loaded.
    public func text(_ t: LocalizedText, of r: PluginRecord) -> String { text(t, pluginID: r.id, builtin: r.builtin == true) }

    // MARK: Commands

    /// Runs a plugin command for a document (nil: the active one).
    @discardableResult
    public func runCommand(pluginID: String, commandID: String, doc: PluginDocument? = nil) -> ZnStatus {
        guard let inst = instances[pluginID], inst.alive, let onCommand = inst.api.on_command else { return ZnStatus(ZN_ERR_STALE) }
        let target = doc ?? ui?.pluginActiveDocument()
        let h = target.map { handle(for: $0) } ?? 0
        if let target, !isTold(inst, target), commands.commands(of: pluginID).contains(where: { $0.id == commandID && $0.anyTab }) {
            // A panel left from an earlier attachment (the file had another name) is not what this command asks for.
            hidePanelRecords(of: pluginID, in: target)
            var s = tabStates[target.pluginDocumentID]?[pluginID] ?? TabPluginState()
            s.attachedByCommand = true
            setTabState(target.pluginDocumentID, pluginID, s)
            onTabStateChange?()
            updateAttachments(target, only: inst)
            ui?.pluginUIChanged()
            // DOC_ATTACHED may have ended with the plugin disabled: it must not happen again as soon as it is enabled.
            guard inst.alive else {
                forgetCommandAttachment(pluginID, target)
                return ZnStatus(ZN_ERR_STALE)
            }
        }
        commandDepth += 1
        defer { commandDepth -= 1 }
        return withZnStr(commandID) { s in callPlugin(inst) { onCommand(inst.api.ctx, s, h) } }
    }

    /// What plugins say about the document in the status bar; nil: nothing.
    public func status(for doc: PluginDocument) -> String? {
        guard instances.values.contains(where: { !$0.statuses.isEmpty }) else { return nil }
        let h = handle(for: doc)
        let texts = attachedPlugins(doc).compactMap { $0.statuses[h] }
        return texts.isEmpty ? nil : texts.joined(separator: "  · ")
    }

    /// `text`: one line; empty: none.
    func setStatus(_ inst: PluginInstance, _ doc: PluginDocument, _ text: String) {
        let h = handle(for: doc)
        guard inst.statuses[h] ?? "" != text else { return }
        inst.statuses[h] = text.isEmpty ? nil : text
        ui?.pluginStatusChanged(doc)
    }

    public func toolbarItems(for doc: PluginDocument) -> [PluginToolbarItem] {
        let h = handle(for: doc)
        return attachedPlugins(doc).flatMap { $0.toolbars[h] ?? $0.toolbars[0] ?? [] }
    }

    // MARK: Events from the app

    public func textChanged(_ doc: PluginDocument, range: NSRange, replacement: String) {
        let targets = attachedPlugins(doc)
        guard !targets.isEmpty else { return }
        // Nothing to compare the range after this edit with: report it.
        let h = handle(for: doc)
        if lastVisible[h] == nil { visibleOutdated.insert(h) }
        let rev = doc.pluginRevision
        send(ZN_EV_TEXT_CHANGED, doc: doc, to: targets, { e in
            e.rev = rev
            e.range = ZnRange(start: UInt32(range.location), len: UInt32(range.length))
        }, text: replacement)
    }

    /// An event of the editor that is put off has not been delivered yet. For the test hooks: a SCROLL may wait for the
    /// next frame on a timer.
    public var hasPendingEditorEvents: Bool {
        !selectionChangeScheduled.isEmpty || !scrollScheduled.isEmpty || !visibleCheckScheduled.isEmpty
    }

    /// Coalesced to one event per runloop turn.
    public func selectionChanged(_ doc: PluginDocument) {
        let h = handle(for: doc)
        guard !selectionChangeScheduled.contains(h), !attachedPlugins(doc).isEmpty else { return }
        selectionChangeScheduled.insert(h)
        DispatchQueue.main.async { [weak self, weak doc] in
            self?.selectionChangeScheduled.remove(h)
            guard let self, let doc else { return }
            self.send(ZN_EV_SELECTION_CHANGED, doc: doc, to: self.attachedPlugins(doc))
        }
    }

    /// The visible part of the document moved or changed its size. At most one SCROLL per frame; it carries no position (the plugin asks
    /// `visible_range`), and one always follows the last movement.
    public func scrolled(_ doc: PluginDocument) {
        guard !attachedPlugins(doc).isEmpty else { return }
        let h = handle(for: doc)
        guard scrollScheduled.insert(h).inserted else { return }
        let wait = (lastScrollSent[h] ?? 0) + Self.frameInterval - ProcessInfo.processInfo.systemUptime
        let deliver = { [weak self, weak doc] in
            guard let self else { return }
            self.scrollScheduled.remove(h)
            guard let doc, self.document(h) === doc else { return }
            self.lastScrollSent[h] = ProcessInfo.processInfo.systemUptime
            self.lastVisible.updateValue(doc.pluginVisibleRange(), forKey: h)
            self.visibleOutdated.remove(h)
            self.send(ZN_EV_SCROLL, doc: doc, to: self.attachedPlugins(doc))
        }
        if wait > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: deliver) } else { DispatchQueue.main.async(execute: deliver) }
    }

    /// The editor laid its text out: other lines may be visible at the same scroll position, and nothing else tells the
    /// plugins. TextKit replaces estimated line heights with real ones when it likes, and an edit moves the lines below
    /// it. TEXT_CHANGED is not enough for an edit: it is sent before the layout, when `visible_range` is still the old one.
    public func textLaidOut(_ doc: PluginDocument) {
        guard !attachedPlugins(doc).isEmpty else { return }
        let h = handle(for: doc)
        guard visibleCheckScheduled.insert(h).inserted else { return }
        // Later: asking for the visible range lays text out, which must not happen inside a layout pass.
        DispatchQueue.main.async { [weak self, weak doc] in
            guard let self else { return }
            self.visibleCheckScheduled.remove(h)
            // A SCROLL on its way reports the current lines anyway.
            guard let doc, self.document(h) === doc, !self.scrollScheduled.contains(h) else { return }
            let now = doc.pluginVisibleRange()
            let last = self.lastVisible[h] ?? now
            if self.lastVisible[h] == nil { self.lastVisible.updateValue(now, forKey: h) }
            if last != now || self.visibleOutdated.contains(h) { self.scrolled(doc) }
        }
    }

    /// A plugin asked for the visible range. Between an edit and the layout the answer may be neither the old nor the
    /// new one (several edits in a row), so the plugin has to hear of the final range.
    func visibleRangeRead(_ doc: PluginDocument, _ range: NSRange?) {
        let h = handle(for: doc)
        guard let last = lastVisible[h] else { lastVisible.updateValue(range, forKey: h); return }
        if last != range { visibleOutdated.insert(h) }
    }

    public func activeDocumentChanged(_ doc: PluginDocument?) {
        let targets = instances.values.filter(\.alive).sorted { $0.id < $1.id }
        send(ZN_EV_ACTIVE_DOC_CHANGED, doc: doc, to: targets)
    }

    public func didSave(_ doc: PluginDocument) { send(ZN_EV_DID_SAVE, doc: doc, to: attachedPlugins(doc)) }

    /// A tab appeared: a new or opened document, or a closed tab the user reopened.
    public func documentOpened(_ doc: PluginDocument) { updateAttachments(doc) }

    /// "Save As" or another file name: extension rules may attach or detach plugins.
    public func documentPathChanged(_ doc: PluginDocument) {
        updateAttachments(doc)
        if !instances.isEmpty { ui?.pluginUIChanged() }
    }

    /// A tab was closed: DOC_DETACHED, then its handle becomes stale.
    public func documentClosed(_ doc: PluginDocument) {
        for inst in attachedPlugins(doc) { detach(inst, doc) }
        let key = ObjectIdentifier(doc)
        if let h = docHandles.removeValue(forKey: key) {
            docsByHandle[h] = nil
            lastScrollSent[h] = nil
            lastVisible[h] = nil
            visibleOutdated.remove(h)
            for i in instances.values { i.toolbars[h] = nil }
        }
    }

    /// The user closed the tab itself, not its window, which would keep its tabs as they are. After `documentClosed`.
    public func tabGivenUp(_ doc: PluginDocument) {
        for plugin in (tabStates[doc.pluginDocumentID] ?? [:]).keys { forgetCommandAttachment(plugin, doc) }
    }

    public func settingsChanged(pluginID: String, key: String = "") {
        guard let inst = instances[pluginID], inst.alive else { return }
        send(ZN_EV_SETTINGS_CHANGED, doc: nil, to: [inst], key: key)
    }

    /// A `host.*` value changed: every plugin gets SETTINGS_CHANGED with its key.
    public func hostSettingChanged(_ key: String) {
        for id in instances.keys.sorted() { settingsChanged(pluginID: id, key: key) }
    }

    public func appWillTerminate() {
        for inst in instances.values.filter(\.alive).sorted(by: { $0.id < $1.id }) {
            send(ZN_EV_APP_WILL_TERMINATE, doc: nil, to: [inst])
            let posts = inst.pendingPosts
            inst.pendingPosts = [:]
            for p in posts.values { CrashGuard.plugin(inst.slot) { p.drop?(p.data) } }
        }
    }

    func enqueue(_ e: @escaping () -> Void) {
        if deliveringDepth > 0 { queuedEvents.append(e) } else { e() }
    }

    private func drainEvents() {
        while deliveringDepth == 0, !queuedEvents.isEmpty {
            let e = queuedEvents.removeFirst()
            e()
        }
    }

    func send(_ type: ZnEventType, doc: PluginDocument?, to targets: [PluginInstance],
              _ fill: @escaping (inout ZnEvent) -> Void = { _ in }, text: String = "", key: String = "") {
        // Now, not at delivery: the document may be closed by then, and a closed one must not get a new handle.
        send(type, docHandle: doc.map { handle(for: $0) } ?? 0, to: targets, fill, text: text, key: key)
    }

    func send(_ type: ZnEventType, docHandle h: UInt64, to targets: [PluginInstance],
              _ fill: @escaping (inout ZnEvent) -> Void = { _ in }, text: String = "", key: String = "") {
        let run = { [weak self] in
            guard let self else { return }
            for inst in targets where inst.alive {
                guard let onEvent = inst.api.on_event else { continue }
                var e = ZnEvent()
                e.struct_size = UInt32(MemoryLayout<ZnEvent>.size)
                e.type = type.rawValue
                e.doc = h
                fill(&e)
                withZnStr(text) { t in
                    withZnStr(key) { k in
                        e.text = t
                        e.key = k
                        _ = self.callPlugin(inst) { withUnsafePointer(to: &e) { onEvent(inst.api.ctx, $0) } }
                    }
                }
            }
        }
        if deliveringDepth > 0 { queuedEvents.append(run) } else { run() }
    }
}

// MARK: - Plugin memory
//
// Every read of a plugin's argument and every write to its out-pointer goes through these helpers: inside a host
// function they run under the calling plugin's CrashGuard mark (`CrashGuard.pluginMemory`), so a bad pointer from the
// plugin is the plugin's crash. Compute the value first, then write it: no other host code inside.

func withZnStr<R>(_ s: String, _ body: (ZnStr) -> R) -> R {
    // A text of the editor is an NSString: `withUTF8` converts it character by character, slowly for a large one.
    // nil: half of a surrogate pair, `withUTF8` replaces it.
    if !s.isContiguousUTF8, let d = (s as NSString).data(using: String.Encoding.utf8.rawValue) {
        return d.withUnsafeBytes { b in body(ZnStr(ptr: b.baseAddress?.assumingMemoryBound(to: CChar.self), len: b.count)) }
    }
    var s = s
    return s.withUTF8 { b in body(ZnStr(ptr: UnsafeRawPointer(b.baseAddress)?.assumingMemoryBound(to: CChar.self), len: b.count)) }
}

/// Decodes a borrowed string; nil for invalid UTF-8 or NULL with a length.
func string(_ s: ZnStr) -> String? {
    if s.len == 0 { return "" }
    guard let p = s.ptr else { return nil }
    return CrashGuard.pluginMemory {
        let bytes = UnsafeRawBufferPointer(start: p, count: s.len).bindMemory(to: UInt8.self)
        // Fast also for 50 MB. Invalid bytes are replaced, so the result differs from them; the BOM stays, unlike with
        // the decoders of Foundation.
        var text = String(decoding: bytes, as: UTF8.self)
        let isValid = text.withUTF8 { $0.count == bytes.count && memcmp($0.baseAddress!, bytes.baseAddress!, bytes.count) == 0 }
        return isValid ? text : nil
    }
}

/// Copies `len` bytes the plugin lent (`ptr` checked for NULL by the caller when `len` > 0).
func readBytes(_ b: ZnStr) -> Data {
    guard b.len > 0, let p = b.ptr else { return Data() }
    return CrashGuard.pluginMemory { Data(bytes: UnsafeRawPointer(p), count: b.len) }
}

/// Copies bytes into a buffer the plugin frees with buf_free.
func makeBuf(_ bytes: some Collection<UInt8>) -> ZnBuf {
    let n = bytes.count
    let p = malloc(max(n, 1))!.assumingMemoryBound(to: UInt8.self)
    _ = UnsafeMutableBufferPointer(start: p, count: n).initialize(from: bytes)
    return ZnBuf(ptr: p, len: n)
}

/// Writes a computed value to a plugin's out-pointer.
func writeOut<T>(_ value: T, to out: UnsafeMutablePointer<T>) {
    CrashGuard.pluginMemory { out.pointee = value }
}

/// `struct_size` (the first field) of a plugin's out-struct.
func structSize(_ out: UnsafeRawPointer) -> UInt32 {
    CrashGuard.pluginMemory { out.load(as: UInt32.self) }
}

/// Reads a plugin-provided struct whose first field is `struct_size`: at least `minSize`, at most our size; the
/// rest is zero.
func readSized<T>(_ p: UnsafeRawPointer?, minSize: Int, as: T.Type) -> T? {
    guard let p else { return nil }
    return CrashGuard.pluginMemory {
        let size = Int(p.loadUnaligned(as: UInt32.self))
        guard size >= minSize else { return nil }
        return readPrefix(p, count: min(size, MemoryLayout<T>.size), as: T.self)
    }
}

func readPrefix<T>(_ p: UnsafeRawPointer, count: Int, as: T.Type) -> T {
    let tmp = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
    defer { tmp.deallocate() }
    memset(tmp, 0, MemoryLayout<T>.size)
    CrashGuard.pluginMemory { tmp.copyMemory(from: p, byteCount: count) }
    return tmp.load(as: T.self)
}

/// Elements of a ZnArray, walked with its elem_size.
func readArray<T>(_ a: ZnArray, minElem: Int, as: T.Type) -> [T]? {
    if a.n == 0 { return [] }
    guard let base = a.ptr, a.elem_size >= minElem, a.n < 10_000_000 else { return nil }
    let count = min(a.elem_size, MemoryLayout<T>.size)
    if a.elem_size == MemoryLayout<T>.stride, count == MemoryLayout<T>.size {
        // The same layout on both sides, the usual case: in one piece. The pointer may be badly aligned.
        return CrashGuard.pluginMemory {
            [T](unsafeUninitializedCapacity: a.n) { buffer, n in
                UnsafeMutableRawPointer(buffer.baseAddress!).copyMemory(from: base, byteCount: a.n * a.elem_size)
                n = a.n
            }
        }
    }
    return CrashGuard.pluginMemory { (0..<a.n).map { readPrefix(base + $0 * a.elem_size, count: count, as: T.self) } }
}

/// Writes `value` into a caller-provided out-struct, no further than the caller's `struct_size`.
func writeSized<T>(_ value: T, to out: UnsafeMutableRawPointer) {
    var v = value
    withUnsafeBytes(of: &v) { b in
        CrashGuard.pluginMemory {
            let cap = Int(out.load(as: UInt32.self))
            out.copyMemory(from: b.baseAddress!, byteCount: min(cap, b.count))
            out.storeBytes(of: UInt32(min(cap, MemoryLayout<T>.size)), as: UInt32.self)
        }
    }
}
