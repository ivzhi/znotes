import AppKit
import ZNotesCore
import ZNotesPlugins

/// Container of one plugin panel; the plugin fills it with subviews.
final class PluginPanelView: NSView {
    /// In place of the text: the keys go here and not to the text below until the plugin adds a view that takes them.
    var isCover = false
    /// A subview came while the container itself had the focus.
    var onFill: (() -> Void)?
    var onWidth: ((CGFloat) -> Void)?

    init(title: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 400))
        autoresizingMask = [.width, .height]
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { isCover }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard isCover else { return }
        // Later: the plugin is still building the view.
        DispatchQueue.main.async { [weak self] in
            if let self, self.window?.firstResponder === self { self.onFill?() }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onWidth?(newSize.width)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }
}

/// Plugin panels: the place next to the text shows the visible panel of the active tab, its cover stands in place of the text.
extension MainWindowController {
    func setUpPluginPanel() {
        sideSplit.minPanelSize = 80
        sideSplit.onChange = { [weak self] in
            guard let self, let panel = self.shownPanel else { return }
            PluginHost.shared?.runtime.setPanelSize(panel, self.sideSplit.state.size)
        }
        sideSplit.onSizeChosen = { [weak self] size in
            guard let self else { return }
            if self.shownPanel?.kind == .side { self.sidePanelDefaults.size = size }
            self.arrangePanels()
        }
        sideSplit.onCollapse = { [weak self] in
            guard let self, let panel = self.shownPanel else { return }
            PluginHost.shared?.runtime.panelCollapsedByUser(panel)
        }
        sideSplit.onPanelLayout = { [weak self] width in
            guard let self, let panel = self.shownPanel else { return }
            PluginHost.shared?.runtime.panelLaidOut(panel, width: Double(width))
        }
    }

    /// The first visible line of the text stays where it was while `change` makes the text narrower or wider.
    func keepingFirstLine(_ change: () -> Void) {
        // Only for the tab on screen: when tabs change, the panel is placed before the other tab's editor appears.
        let doc = activeDocument.flatMap { $0.editor != nil && $0.editor === shownEditor ? $0 : nil }
        let anchor = doc?.pluginVisibleRange()?.location
        change()
        guard let doc, let anchor else { return }
        if reapplyRestoredScroll(doc) { return }
        // Wrapped text comes back to its place by itself; here it does so at once.
        if let editor = doc.editor, editor.settings.wrapLines { editor.putTopBack() } else { doc.pluginScroll(to: anchor, center: false) }
    }

    /// Shows the active tab's visible panels, or nothing.
    func refreshPluginPanel() {
        refreshCover()
        let runtime = PluginHost.shared?.runtime
        let panel = activeDocument.flatMap { runtime?.visiblePanel(for: $0) }
        guard panel !== shownPanel else { return }
        keepingFirstLine { place(panel, runtime) }
        focusLeavesHiddenPanels()
    }

    private func refreshCover() {
        let runtime = PluginHost.shared?.runtime
        let panel = activeDocument.flatMap { runtime?.visiblePanel(for: $0, cover: true) }
        let view = panel.flatMap { runtime?.nativeView($0) as? PluginPanelView }
        guard view !== cover else { return }
        let focus = window?.firstResponder as? NSView
        // From the find bar, too: with the text away it has nothing to search.
        let hadFocus = [cover, shownEditor?.scrollView, view == nil ? nil : findBar].contains { place in place.map { focus?.isDescendant(of: $0) == true } ?? false }

        cover?.removeFromSuperview()
        cover?.onFill = nil
        cover?.onWidth = nil
        cover = view
        if let panel, let view {
            view.isCover = true
            view.onFill = { [weak self] in self?.focusText() }
            view.onWidth = { [weak runtime, weak panel] width in
                if let panel { runtime?.panelLaidOut(panel, width: Double(width)) }
            }
            editorHost.addSubview(view, positioned: .below, relativeTo: findBar)
        }
        layoutEditorArea()
        // When tabs change, the panel is placed before the other tab's editor, which is covered when it appears.
        if let shownEditor, shownEditor === activeDocument?.editor { shownEditor.setCovered(view != nil) }
        if hadFocus { focusText() }
        // Plugins that follow the visible lines had none to follow.
        if view == nil, let doc = activeDocument, doc.editor === shownEditor { runtime?.scrolled(doc) }
    }

    /// Something needs the text itself: search, a jump to a line.
    func uncoverText() {
        if cover != nil, let doc = activeDocument { PluginHost.shared?.runtime.uncoverText(of: doc) }
    }

    /// The first view of the cover that takes keys, or the cover.
    var coverFocus: NSView? {
        func first(in view: NSView) -> NSView? { view.subviews.lazy.compactMap { $0.canBecomeKeyView ? $0 : first(in: $0) }.first }
        return cover.map { first(in: $0) ?? $0 }
    }

    private func place(_ panel: PluginPanel?, _ runtime: PluginRuntime?) {
        let focusInPanel = (window?.firstResponder as? NSView)?.isDescendant(of: sideSplit.panel) == true

        shownPanel = panel
        sideSplit.panel.subviews.forEach { $0.removeFromSuperview() }
        if let panel, let runtime, let view = runtime.nativeView(panel) as? NSView {
            if panel.kind == .side, panel.size == 0 { runtime.setPanelSize(panel, sidePanelDefaults.size) }
            view.frame = sideSplit.panel.bounds
            sideSplit.panel.addSubview(view)
            sideSplit.panelFirst = panel.edge == .left
            arrangePanels(plugin: PanelState(collapsed: false, size: panel.size))
        } else {
            arrangePanels(plugin: PanelState(collapsed: true, size: sideSplit.state.size))
        }
        if focusInPanel { focusText() }
    }

    /// Plugins load after the window: at launch the scroll position saved with the panel open was applied to the
    /// wider text. If the user has not scrolled since, apply it again now that the panel is back.
    private func reapplyRestoredScroll(_ doc: Document) -> Bool {
        guard restoredDocument == doc.id, let editor = doc.editor, editor.isAtRestoredScroll else { return false }
        editor.applyRestoredScroll()
        return true
    }

    // MARK: Test dump

    func coverDump() -> [String: Any] {
        rootView.layoutSubtreeIfNeeded()
        var d: [String: Any] = ["textHidden": shownEditor?.scrollView.isHidden ?? false,
                                "focused": cover.map { (window?.firstResponder as? NSView)?.isDescendant(of: $0) == true } ?? false]
        guard let cover, let doc = activeDocument, let p = PluginHost.shared?.runtime.visiblePanel(for: doc, cover: true) else { return d }
        d["id"] = p.id
        d["plugin"] = p.pluginID
        d["fillsTextArea"] = cover.superview === editorHost && cover.frame == shownEditor?.scrollView.frame
        return d
    }

    func panelDump() -> [String: Any] {
        rootView.layoutSubtreeIfNeeded()
        var d: [String: Any] = ["visible": !sideSplit.panel.isHidden, "width": Double(sideSplit.panel.frame.width),
                                "splitWidth": Double(sideSplit.bounds.width), "editorWidth": Double(editorHost.frame.width),
                                "containers": sideSplit.panel.subviews.count]
        guard let p = shownPanel else { return d }
        d["id"] = p.id
        d["plugin"] = p.pluginID
        d["kind"] = "\(p.kind)"
        d["edge"] = sideSplit.panel.frame.minX < editorHost.frame.minX ? "left" : "right"
        let container = p.view as? NSView
        d["subviews"] = container?.subviews.count ?? 0
        d["text"] = container?.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n") ?? ""
        return d
    }
}
