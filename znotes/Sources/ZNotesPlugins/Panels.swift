import Foundation
import ZNotesCore
import ZNotesPluginABI

/// A panel a plugin created next to the text of one tab, or in its place. The view is made by the app on first use.
public final class PluginPanel {
    public enum Kind: UInt32, Sendable { case side = 0, split = 1, cover = 2 }
    public enum Edge: UInt32, Sendable { case right = 0, left = 1 }

    public let handle: UInt64
    public let id: String
    public let title: String
    public let kind: Kind
    public let edge: Edge
    public let pluginID: String
    /// Width in points; 0 = the host's default (side: the window's last chosen width, split: half).
    public internal(set) var size: Double
    /// At most one panel next to the text and one cover of a tab are visible.
    public internal(set) var isVisible = false
    public internal(set) weak var document: PluginDocument?
    /// The container (NSView), owned by the host; nil until it is needed.
    public internal(set) var view: AnyObject?
    let owner: PluginInstance
    var isCover: Bool { kind == .cover }
    /// Width of the last PANEL_RESIZED, and the one to report next.
    var reportedWidth: Double?
    var pendingWidth: Double?

    init(handle: UInt64, id: String, title: String, kind: Kind, edge: Edge, size: Double, document: PluginDocument, owner: PluginInstance) {
        self.handle = handle
        self.id = id
        self.title = title
        self.kind = kind
        self.edge = edge
        self.size = size
        self.document = document
        self.owner = owner
        pluginID = owner.id
    }
}

/// Panels: `panel_*` of the host table, their session records and events.
///
/// The session record (`TabPluginState.panels`) holds what the user sees: it is written when a panel is shown, hidden
/// or resized, survives disabling the plugin and closing the tab, and is dropped by an explicit `panel_destroy`.
extension PluginRuntime {
    static let maxPanelIDBytes = 128

    // MARK: Host functions

    func createPanel(_ inst: PluginInstance, _ doc: PluginDocument, _ desc: UnsafePointer<ZnPanelDesc>?, _ out: UnsafeMutablePointer<ZnPanel>?) -> ZnStatus {
        let minSize = MemoryLayout<ZnPanelDesc>.offset(of: \ZnPanelDesc.title)! + MemoryLayout<ZnStr>.size
        guard let out, let d = readSized(desc, minSize: minSize, as: ZnPanelDesc.self) else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        guard let kind = PluginPanel.Kind(rawValue: d.kind), let edge = PluginPanel.Edge(rawValue: d.edge),
              d.size.isFinite, d.size >= 0 else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        guard d.id.len <= Self.maxPanelIDBytes, d.title.len <= Self.maxStringBytes else { return ZnStatus(ZN_ERR_TOO_LARGE) }
        guard let id = string(d.id), let title = string(d.title) else { return ZnStatus(ZN_ERR_INVALID_UTF8) }
        guard !id.isEmpty else { return ZnStatus(ZN_ERR_INVALID_ARG) }
        guard isTold(inst, doc) else { return ZnStatus(ZN_ERR_STALE) } // no DOC_DETACHED would ever remove the panel
        guard !panels.values.contains(where: { $0.owner === inst && $0.document === doc && $0.id == id }) else {
            return ZnStatus(ZN_ERR_CONFLICT)
        }
        // A record of another kind belongs to an older design of the plugin's panel.
        let saved = tabStates[doc.pluginDocumentID]?[inst.id]?.panels?.first { $0.id == id && $0.kind == kind.name }
        let panel = PluginPanel(handle: Self.newHandle(), id: id, title: title, kind: kind,
                                edge: saved.map { .init(name: $0.edge) } ?? edge, size: saved?.size ?? d.size, document: doc, owner: inst)
        panels[panel.handle] = panel
        writeOut(panel.handle, to: out)
        if saved?.visible == true { show(panel) }
        return ZnStatus(ZN_OK)
    }

    /// The calling plugin's own live panel.
    func panel(_ h: ZnPanel, of inst: PluginInstance) -> PluginPanel? {
        guard let p = panels[h], p.owner === inst, p.document != nil else { return nil }
        return p
    }

    public func nativeView(_ panel: PluginPanel) -> AnyObject? {
        if panel.view == nil { panel.view = ui?.pluginMakePanelView(title: panel.title) }
        return panel.view
    }

    func setPanelVisible(_ panel: PluginPanel, _ on: Bool) {
        // A cover needs no room next to the text.
        if on, panel.kind != .cover, commandDepth > 0, let doc = panel.document { ui?.pluginPanelOpened(doc) }
        guard panel.isVisible != on else { return }
        if on { show(panel) } else { hide(panel) }
    }

    /// `panel_destroy`: the plugin does not want this panel any more, so its record goes too — except from `deinit`,
    /// where the plugin only cleans up and the panel must come back when it is enabled again.
    func destroyPanel(_ panel: PluginPanel) {
        if !panel.owner.stopping, let doc = panel.document { updatePanelRecord(doc, panel.pluginID, panel.id, nil) }
        remove(panel)
    }

    // MARK: From the app

    /// The panel to show next to the document's text or, with `cover`, in its place.
    public func visiblePanel(for doc: PluginDocument, cover: Bool = false) -> PluginPanel? {
        panels.isEmpty ? nil : panels.values.first { $0.isVisible && $0.isCover == cover && $0.document === doc }
    }

    /// A command of znotes needs the text itself.
    public func uncoverText(of doc: PluginDocument) {
        if let cover = visiblePanel(for: doc, cover: true) { setPanelVisible(cover, false) }
    }

    /// The user closed the panel with the divider.
    public func panelCollapsedByUser(_ panel: PluginPanel) { setPanelVisible(panel, false) }

    /// The user dragged the divider (or the host resolved the default width of a side panel). 0: the default again,
    /// after a drag that closed the panel.
    public func setPanelSize(_ panel: PluginPanel, _ size: Double) {
        guard size.isFinite, size >= 0, panel.size != size else { return }
        panel.size = size
        save(panel)
    }

    /// The panel's width on screen. PANEL_RESIZED is coalesced to one per runloop turn, with the last width.
    public func panelLaidOut(_ panel: PluginPanel, width: Double) {
        guard panels[panel.handle] === panel else { return }
        let scheduled = panel.pendingWidth != nil
        panel.pendingWidth = width
        guard !scheduled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = panel.pendingWidth else { return }
            panel.pendingWidth = nil
            guard self.panels[panel.handle] === panel, panel.isVisible, let doc = panel.document,
                  panel.reportedWidth.map({ abs($0 - w) > 0.5 }) ?? true else { return }
            panel.reportedWidth = w
            self.sendPanel(ZN_EV_PANEL_RESIZED, panel, doc, value: w)
        }
    }

    // MARK: Internals

    /// Panels of a plugin that is not attached to the tab: they are not shown again when it is.
    func hidePanelRecords(of plugin: String, in doc: PluginDocument) {
        for var r in tabStates[doc.pluginDocumentID]?[plugin]?.panels ?? [] where r.visible {
            r.visible = false
            updatePanelRecord(doc, plugin, r.id, r)
        }
    }

    private func show(_ panel: PluginPanel) {
        guard let doc = panel.document else { return }
        // There is one place next to the text and one over it: whatever was there is hidden, also for plugins that are off now.
        if let other = visiblePanel(for: doc, cover: panel.isCover), other !== panel { hide(other, refresh: false) }
        for (plugin, state) in tabStates[doc.pluginDocumentID] ?? [:] {
            for r in state.panels ?? [] where r.visible && (r.kind == PluginPanel.Kind.cover.name) == panel.isCover
                && !(plugin == panel.pluginID && r.id == panel.id) {
                var hidden = r
                hidden.visible = false
                updatePanelRecord(doc, plugin, r.id, hidden)
            }
        }
        panel.isVisible = true
        save(panel)
        ui?.pluginPanelsChanged(doc)
        sendPanel(ZN_EV_PANEL_VISIBILITY, panel, doc, value: 1)
    }

    private func hide(_ panel: PluginPanel, refresh: Bool = true) {
        guard let doc = panel.document else { return }
        panel.isVisible = false
        save(panel)
        if refresh { ui?.pluginPanelsChanged(doc) }
        sendPanel(ZN_EV_PANEL_VISIBILITY, panel, doc, value: 0)
    }

    /// Takes the panel off the screen; its handle is stale from now on. Its record stays.
    private func remove(_ panel: PluginPanel) {
        panels[panel.handle] = nil
        let doc = panel.document
        if panel.isVisible, let doc { ui?.pluginPanelsChanged(doc) }
        // Now, not at delivery: see `send`.
        let docHandle = doc.map { handle(for: $0) }
        // The plugin removes its subviews on PANEL_DESTROYED (or in deinit); the host drops what is left afterwards.
        // The container lives until then: the plugin has an unretained pointer to it.
        enqueue { [weak self] in
            if let self, let docHandle { self.send(ZN_EV_PANEL_DESTROYED, docHandle: docHandle, to: [panel.owner], { $0.panel = panel.handle }) }
            guard let view = panel.view else { return }
            panel.view = nil
            // Views of the plugin's own classes run its code here.
            CrashGuard.plugin(panel.owner.slot) { self?.ui?.pluginRemovePanelSubviews(view) }
        }
    }

    func removePanels(of inst: PluginInstance, in doc: PluginDocument? = nil) {
        for p in panels.values.filter({ $0.owner === inst && (doc == nil || $0.document === doc) }).sorted(by: { $0.handle < $1.handle }) {
            remove(p)
        }
    }

    private func sendPanel(_ type: ZnEventType, _ panel: PluginPanel, _ doc: PluginDocument, value: Double) {
        let h = panel.handle
        send(type, doc: doc, to: [panel.owner], { $0.panel = h; $0.value = value })
    }

    private func save(_ panel: PluginPanel) {
        guard let doc = panel.document else { return }
        updatePanelRecord(doc, panel.pluginID, panel.id, TabPanelState(id: panel.id, kind: panel.kind.name, edge: panel.edge.name,
                                                                      visible: panel.isVisible, size: panel.size))
    }

    private func updatePanelRecord(_ doc: PluginDocument, _ plugin: String, _ id: String, _ record: TabPanelState?) {
        var s = tabStates[doc.pluginDocumentID]?[plugin] ?? TabPluginState()
        var list = s.panels ?? []
        if let i = list.firstIndex(where: { $0.id == id }) {
            if let record { list[i] = record } else { list.remove(at: i) }
        } else if let record { list.append(record) } else { return }
        s.panels = list.isEmpty ? nil : list
        setTabState(doc.pluginDocumentID, plugin, s)
        onTabStateChange?()
    }
}

extension PluginPanel.Kind {
    /// In session.json.
    var name: String {
        switch self {
        case .side: "side"
        case .split: "split"
        case .cover: "cover"
        }
    }
}

extension PluginPanel.Edge {
    var name: String { self == .right ? "right" : "left" }
    init(name: String) { self = name == "left" ? .left : .right }
}
