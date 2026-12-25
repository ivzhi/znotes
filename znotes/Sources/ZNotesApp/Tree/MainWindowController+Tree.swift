import AppKit
import ZNotesCore

/// Folder tree on the left of the window, and how it shares the width with the text and the plugin panel.
extension MainWindowController {
    /// In a narrower window the tree and the plugin panel do not fit together: the one opened last is shown, the other
    /// one comes back when the window gets wider.
    static let widthForTreeAndPluginPanel: CGFloat = 462
    /// The text is not narrower than this next to the tree.
    static let minTextWidth: CGFloat = 160

    func setUpTreePanel() {
        treeSplit.panelFirst = true
        treeSplit.minPanelSize = CGFloat(TreeState.minWidth)
        treeSplit.onChange = { [weak self] in self?.app.markSessionChanged() }
        treeSplit.onCollapse = { [weak self] in self?.collapseTree() }
        treeSplit.aroundDrag = { [weak self] drag in
            if let self { self.keepingFirstLine(drag) } else { drag() }
        }
    }

    // MARK: Width

    /// Who is shown and how wide it may be. The tree gets narrower first, then the plugin panel.
    /// `plugin`: the state the plugin panel is about to have.
    func arrangePanels(plugin: PanelState? = nil) {
        let plugin = plugin ?? sideSplit.state
        let yielding = whoYields(plugin)
        let text = Self.minTextWidth
        var rest = text
        if !plugin.collapsed, !yielding.plugin {
            rest += sideSplit.dividerThickness + (plugin.size > 0 ? CGFloat(plugin.size) : text) // 0: half of the room
        }
        // Not so much that the tree gets narrower than its minimum: then the plugin panel gives way.
        let most = rootView.bounds.width - treeSplit.dividerThickness - CGFloat(TreeState.minWidth)
        if rootView.bounds.width > 0 { rest = max(text, min(rest, most)) }
        treeSplit.arrange(minPrimarySize: rest, yielding: yielding.tree)
        sideSplit.arrange(minPrimarySize: treeSplit.isPanelShown ? text : 100, yielding: yielding.plugin)
        if sideSplit.state != plugin { sideSplit.state = plugin }
        editorToolbar.setNeedsRefresh()
    }

    private func whoYields(_ plugin: PanelState) -> (tree: Bool, plugin: Bool) {
        let width = rootView.bounds.width
        guard !treeSplit.state.collapsed, !plugin.collapsed, width > 0, width < Self.widthForTreeAndPluginPanel else { return (false, false) }
        return (!isTreeOpenedLast, isTreeOpenedLast)
    }

    /// The window has another width.
    func rearrangePanels() {
        let yielding = whoYields(sideSplit.state)
        if yielding == (treeSplit.isYielding, sideSplit.isYielding) { return arrangePanels() }
        keepingFirstLine {
            arrangePanels()
            rootView.layoutSubtreeIfNeeded()
        }
        focusLeavesHiddenPanels()
    }

    /// The user opened the plugin panel, or asked for it again while there was no room for it.
    func pluginPanelOpened() {
        guard isTreeOpenedLast else { return }
        isTreeOpenedLast = false
        app.markSessionChanged()
        rearrangePanels()
    }

    func focusLeavesHiddenPanels() {
        guard let view = window?.firstResponder as? NSView, view.isHiddenOrHasHiddenAncestor else { return }
        focusText()
    }

    func focusText() {
        if let tv = activeDocument?.editor?.textView { window?.makeFirstResponder(tv) }
    }

    // MARK: Showing and hiding

    @objc func toggleTree(_ sender: Any?) {
        // Open, but hidden for lack of room: the user wants to see it.
        if treeSplit.isPanelShown { collapseTree() } else { expandTree() }
    }

    func expandTree() {
        keepingFirstLine {
            isTreeOpenedLast = true
            treeSplit.state.collapsed = false
            arrangePanels()
        }
        focusLeavesHiddenPanels()
        app.markSessionChanged()
    }

    func collapseTree() {
        guard !treeSplit.state.collapsed else { return }
        let hadFocus = (window?.firstResponder as? NSView)?.isDescendant(of: treeSplit.panel) == true
        keepingFirstLine {
            treeSplit.state.collapsed = true
            arrangePanels()
        }
        if hadFocus { focusText() }
        app.markSessionChanged()
    }

    // MARK: Session

    func treeSessionState() -> TreeState {
        TreeState(collapsed: treeSplit.state.collapsed, width: treeSplit.state.size, expanded: pendingTreeState.expanded,
                  openedLast: isTreeOpenedLast)
    }
}
