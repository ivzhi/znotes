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
            if let self, self.shownPanel?.kind == .side { self.sidePanelDefaults.size = size }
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

    /// Shows the active tab's visible panel, or nothing. The first visible line of the text stays where it was when
    /// the text gets narrower or wider.
    func refreshPluginPanel() {
        let runtime = PluginHost.shared?.runtime
        let panel = activeDocument.flatMap { runtime?.visiblePanel(for: $0) }
        guard panel !== shownPanel else { return }
        // Only for the tab on screen: when tabs change, the panel is placed before the other tab's editor appears.
        let doc = activeDocument.flatMap { $0.editor != nil && $0.editor === shownEditor ? $0 : nil }
        let anchor = doc?.pluginVisibleRange()?.location
        let focusInPanel = (window?.firstResponder as? NSView)?.isDescendant(of: sideSplit.panel) == true

        shownPanel = panel
        sideSplit.panel.subviews.forEach { $0.removeFromSuperview() }
        if let panel, let runtime, let view = runtime.nativeView(panel) as? NSView {
            if panel.kind == .side, panel.size == 0 { runtime.setPanelSize(panel, sidePanelDefaults.size) }
            view.frame = sideSplit.panel.bounds
            sideSplit.panel.addSubview(view)
            sideSplit.panelFirst = panel.edge == .left
            sideSplit.state = PanelState(collapsed: false, size: panel.size)
        } else {
            sideSplit.state.collapsed = true
        }
        if focusInPanel, let tv = activeDocument?.editor?.textView { window?.makeFirstResponder(tv) }

        guard let doc, let anchor else { return }
        if !reapplyRestoredScroll(doc) { doc.pluginScroll(to: anchor, center: false) }
    }

    /// Plugins load after the window: at launch the scroll position saved with the panel open was applied to the
    /// wider text. If the user has not scrolled since, apply it again now that the panel is back.
    private func reapplyRestoredScroll(_ doc: Document) -> Bool {
        // At the top there is nothing to restore, and laying out the whole text would make every later key slow: TextKit
        // moves all paragraphs it has laid out after an edit.
        guard doc.restoredScrollY > 0, let r = restoredScroll, r.document == doc.id, let editor = doc.editor,
              abs(editor.scrollView.contentView.bounds.minY - r.y) < 0.5 else { return false }
        let tv = editor.textView, clip = editor.scrollView.contentView
        if let tlm = tv.textLayoutManager, tv.text.length < 2_000_000 { tlm.ensureLayout(for: tlm.documentRange) }
        tv.sizeToFit()
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: doc.restoredScrollY))
        editor.scrollView.reflectScrolledClipView(clip)
        restoredScroll = (doc.id, clip.bounds.minY)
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
