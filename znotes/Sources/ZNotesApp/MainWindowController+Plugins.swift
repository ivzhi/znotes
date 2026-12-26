import AppKit
import ZNotesCore
import ZNotesPlugins

/// Container of one plugin panel; the plugin fills it with subviews.
final class PluginPanelView: NSView {
    init(title: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 400))
        autoresizingMask = [.width, .height]
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }
}

/// Plugin panels: the place next to the text shows the visible panel of the active tab.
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

    /// Shows the active tab's visible panel, or nothing.
    func refreshPluginPanel() {
        let runtime = PluginHost.shared?.runtime
        let panel = activeDocument.flatMap { runtime?.visiblePanel(for: $0) }
        guard panel !== shownPanel else { return }
        keepingFirstLine { place(panel, runtime) }
        focusLeavesHiddenPanels()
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
        if focusInPanel, let tv = activeDocument?.editor?.textView { window?.makeFirstResponder(tv) }
    }

    /// Plugins load after the window: at launch the scroll position saved with the panel open was applied to the
    /// wider text. If the user has not scrolled since, apply it again now that the panel is back.
    private func reapplyRestoredScroll(_ doc: Document) -> Bool {
        guard restoredDocument == doc.id, let editor = doc.editor, editor.isAtRestoredScroll else { return false }
        editor.applyRestoredScroll()
        return true
    }

    // MARK: Test dump

    func panelDump() -> [String: Any] {
        rootView.layoutSubtreeIfNeeded()
        var d: [String: Any] = ["visible": !sideSplit.panel.isHidden, "width": Double(sideSplit.panel.frame.width),
                                "splitWidth": Double(sideSplit.bounds.width), "editorWidth": Double(editorHost.frame.width),
                                "containers": sideSplit.panel.subviews.count]
        guard let p = shownPanel else { return d }
        d["id"] = p.id
        d["plugin"] = p.pluginID
        d["kind"] = p.kind == .side ? "side" : "split"
        d["edge"] = sideSplit.panel.frame.minX < editorHost.frame.minX ? "left" : "right"
        let container = p.view as? NSView
        d["subviews"] = container?.subviews.count ?? 0
        d["text"] = container?.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n") ?? ""
        return d
    }
}
