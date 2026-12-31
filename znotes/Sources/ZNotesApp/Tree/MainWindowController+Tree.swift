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
        startOrStopTree()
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

    /// The text of the active tab, or the panel in its place.
    func focusText() {
        if let view = coverFocus {
            // The plugin may have chosen the view itself.
            if let focus = window?.firstResponder as? NSView, focus !== cover, let cover, focus.isDescendant(of: cover) { return }
            window?.makeFirstResponder(view)
            return
        }
        if let tv = activeDocument?.editor?.textView { window?.makeFirstResponder(tv) }
    }

    // MARK: Showing and hiding

    @objc func toggleTree(_ sender: Any?) {
        // Open, but hidden for lack of room: the user wants to see it.
        if treeSplit.isPanelShown { collapseTree() } else { expandTree() }
    }

    /// By the user: the tree goes to the file of the active tab. Without one it stays where it was; the first time it
    /// shows the home folder.
    func expandTree() {
        mayStartTree = true
        let isFirst = folderTree == nil && pendingTreeState.expanded.isEmpty
        keepingFirstLine {
            isTreeOpenedLast = true
            treeSplit.state.collapsed = false
            arrangePanels()
        }
        if activeDocument?.fileURL != nil {
            showCurrentFile()
        } else if isFirst { folderTree?.reveal(ConsoleState.homeDirectory, expandsLast: true) }
        window?.makeFirstResponder(folderTree?.outline)
        app.markSessionChanged()
    }

    func collapseTree() {
        guard !treeSplit.state.collapsed else { return }
        let hadFocus = focusInTree
        keepingFirstLine {
            treeSplit.state.collapsed = true
            arrangePanels()
        }
        if hadFocus { focusText() }
        app.markSessionChanged()
    }

    /// When asked, and on an edit (`documentEdited`): switching tabs does not move the tree.
    func showCurrentFile() {
        if let url = activeDocument?.fileURL { folderTree?.reveal(url.standardizedFileURL.path, isOpenFile: true) }
    }

    /// The tree goes to the file the user edits. A plugin's edit in a background tab does not move it.
    func documentEdited(_ doc: Document) {
        if doc === activeDocument, let url = doc.fileURL { folderTree?.follow(edited: url) }
    }

    /// Where a tab without a file is offered to be saved. Nil: the tree is not on the screen, has no current folder, or
    /// that folder is gone from the disk.
    var treeFolderForSaving: URL? {
        guard treeSplit.isPanelShown, let path = folderTree?.currentFolder else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    // MARK: Contents

    /// A window restored with the tree open reads folders after the window is ready.
    func startRestoredTree() {
        mayStartTree = true
        startOrStopTree()
    }

    /// The disk is not touched while the tree is not on the screen.
    private func startOrStopTree() {
        guard mayStartTree, treeSplit.isPanelShown else { folderTree?.stop(); return }
        (folderTree ?? makeTree()).start()
    }

    private func makeTree() -> FolderTree {
        let settings = app.settings
        let tree = FolderTree(expanded: pendingTreeState.expanded, showsHidden: settings.showHiddenFiles, pageSize: settings.treePageSize)
        tree.onChange = { [weak self] in self?.app.markSessionChanged() }
        tree.onLeave = { [weak self] in self?.focusText() }
        tree.onShowCurrent = { [weak self] in self?.showCurrentFile() }
        tree.onOpen = { [weak self] paths in
            if let self { self.app.openAskingAboutBigFiles(paths.map { URL(fileURLWithPath: $0) }, in: self) }
        }
        tree.onPathsRejected = { [weak self] in
            guard let window = self?.window else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("Пути не скопированы", "The paths were not copied")
            alert.informativeText = L("В одном из имён есть управляющий символ, например перевод строки. Переименуйте этот файл или папку.",
                                      "One of the names contains a control character, such as a line break. Rename that file or folder.")
            Alerts.presentSheet(id: "treePathsRejected", alert, for: window)
        }
        tree.onRename = { [weak self] path, name, done in self?.app.relocator.rename(path, to: name, done: done) }
        tree.onRenameFailed = { [weak self] name, reason in
            self?.noticeBar.message = L("Не удалось переименовать «\(name)». \(reason)", "Cannot rename “\(name)”. \(reason)")
        }
        tree.finder.onProblem = { [weak self] in self?.noticeBar.message = $0 }
        tree.onCopyFiles = { [weak self] in self?.app.fileClipboard = FileClipboard(paths: $0, isCut: $1) }
        tree.canPaste = { [weak self] in self.map { $0.app.canStartTransfer && !$0.app.fileClipboard.paths.isEmpty } ?? false }
        tree.onPaste = { [weak self] in if let self { self.app.paste(into: $0, from: self) } }
        tree.canDrop = { [weak self] in self.map { $0.app.canStartTransfer && $0.window?.attachedSheet == nil } ?? false }
        tree.onDrop = { [weak self] files, folder in if let self { self.app.move(files, into: folder, from: self) } }
        tree.setCut(app.fileClipboard.cut)
        tree.onSort = { [weak self] in self?.app.setTreeSort($0) }
        tree.onToggleColumn = { [weak self] in self?.app.toggleTreeColumn($0) }
        tree.onFavorite = { [weak self] paths, add in
            self?.app.changeFavorites { favorites in paths.forEach { add ? favorites.add($0) : favorites.remove($0) } }
        }
        tree.isFavorite = { [weak self] in self?.app.favorites.contains($0) ?? false }
        tree.setFavorites(app.favorites.paths)
        tree.view.frame = treeSplit.panel.bounds
        treeSplit.panel.addSubview(tree.view)
        folderTree = tree
        tree.setOpen(app.openFiles.files)
        app.openFilesChanged()
        refreshTree()
        return tree
    }

    /// Settings, or the active tab.
    func refreshTree() {
        guard let tree = folderTree else { return }
        tree.apply(showsHidden: app.settings.showHiddenFiles, pageSize: app.settings.treePageSize,
                   sort: app.settings.treeSort, columns: app.settings.treeColumns, dates: app.settings.treeDates)
        tree.view.showCurrent.isEnabled = activeDocument?.fileURL != nil
    }

    var focusInTree: Bool { folderTree != nil && (window?.firstResponder as? NSView)?.isDescendant(of: treeSplit.panel) == true }

    // MARK: Session

    func treeSessionState() -> TreeState {
        TreeState(collapsed: treeSplit.state.collapsed, width: treeSplit.state.size, expanded: folderTree?.model.expanded ?? pendingTreeState.expanded,
                  openedLast: isTreeOpenedLast)
    }

    // MARK: Test dump

    func treeDump() -> [String: Any] {
        rootView.layoutSubtreeIfNeeded()
        var d: [String: Any] = ["shown": treeSplit.isPanelShown, "collapsed": treeSplit.state.collapsed, "created": folderTree != nil,
                                "width": Double(treeSplit.isPanelShown ? treeSplit.panel.frame.width : 0), "focus": focusInTree]
        guard let tree = folderTree else { return d }
        if let rename = tree.rename { d["renaming"] = ["path": rename.path, "text": rename.field.stringValue, "reason": rename.reason.label.stringValue] }
        d["read"] = tree.monitor.readPaths
        d["sort"] = tree.model.sort.rawValue
        d["columns"] = tree.shownColumns.map(\.rawValue)
        d["favorites"] = tree.view.favorites.items.map { ["path": $0.path, "title": $0.title, "available": $0.isAvailable] as [String: Any] }
        d["watched"] = tree.monitor.watchedPaths.sorted()
        d["expanded"] = tree.model.expanded
        d["selected"] = tree.outline.selectedRowIndexes.compactMap { tree.node(at: $0)?.key.replacingOccurrences(of: "\0", with: "#") }
        d["rows"] = (0..<tree.outline.numberOfRows).map { i -> [String: Any] in
            var row: [String: Any] = ["level": tree.outline.level(forRow: i)]
            switch tree.node(at: i)?.row {
            case .entry(let path, let file, let state)?:
                row["path"] = path
                row["kind"] = "\(file.kind)"
                row["state"] = "\(state)"
            case .pager(_, let section, let page, let pages)?: row["pager"] = "\(section) \(page + 1)/\(pages)"
            case .message(_, let message)?: row["message"] = TreeMessageView.text(message)
            case nil: break
            }
            return row
        }
        return d
    }
}
