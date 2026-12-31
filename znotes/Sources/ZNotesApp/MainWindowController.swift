import AppKit
import ZNotesCore
import ZNotesPlugins

/// Vertical layout of the window: in-window menu / button bar / folder tree + `MainAreaView` / messages / status bar.
final class RootView: NSView {
    var menuBar: NSView?
    var editorToolbar: NSView?
    /// Height of the button bar; 0 hides it (View › Button Bar).
    var editorToolbarHeight: CGFloat = 0 { didSet { needsLayout = true } }
    var content: NSView?
    var noticeBar: NoticeBar?
    var statusBar: NSView?

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        let w = bounds.width
        func place(_ v: NSView?, _ h: CGFloat) {
            guard let v else { return }
            v.isHidden = h == 0
            v.frame = NSRect(x: 0, y: y, width: w, height: h)
            y += h
        }
        place(menuBar, InWindowMenuBar.height)
        place(editorToolbar, editorToolbarHeight)
        let statusH = StatusBarView.height
        let room = max(0, bounds.height - y - statusH)
        let noticeH = min(room, noticeBar?.height(forWidth: w) ?? 0)
        content?.frame = NSRect(x: 0, y: y, width: w, height: room - noticeH)
        noticeBar?.isHidden = noticeH == 0
        noticeBar?.frame = NSRect(x: 0, y: y + room - noticeH, width: w, height: noticeH)
        statusBar?.frame = NSRect(x: 0, y: bounds.height - statusH, width: w, height: statusH)
    }
}

/// Everything to the right of the folder tree: tabs / plugin toolbar / editor + panels.
final class MainAreaView: NSView {
    let tabBar: NSView
    let pluginToolbar: NSView
    let content: NSView
    /// Height of the plugin toolbar; 0 hides it.
    var pluginToolbarHeight: CGFloat = 0 { didSet { needsLayout = true } }

    init(tabBar: NSView, pluginToolbar: NSView, content: NSView) {
        self.tabBar = tabBar
        self.pluginToolbar = pluginToolbar
        self.content = content
        super.init(frame: .zero)
        [tabBar, pluginToolbar, content].forEach(addSubview)
        place()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// At once, not in the next layout: whoever changes the width of the tree puts the first line of the text back right
    /// after it, and the text must have its new width by then.
    override func resizeSubviews(withOldSize oldSize: NSSize) { place() }

    override func layout() {
        super.layout()
        place()
    }

    private func place() {
        let w = bounds.width, top = TabBarView.height + pluginToolbarHeight
        tabBar.frame = NSRect(x: 0, y: 0, width: w, height: TabBarView.height)
        pluginToolbar.isHidden = pluginToolbarHeight == 0
        pluginToolbar.frame = NSRect(x: 0, y: TabBarView.height, width: w, height: pluginToolbarHeight)
        content.frame = NSRect(x: 0, y: top, width: w, height: max(0, bounds.height - top))
    }
}

/// Split container with a collapsible secondary pane (bottom console, side plugin panel). A vertical one may have the
/// panel on the left (`panelFirst`); size 0 means half of the width.
final class PanelSplitView: NSSplitView, NSSplitViewDelegate {
    let primary = NSView()
    let panel = NSView()
    var state: PanelState {
        didSet {
            // Another panel was shown (or this one hidden) in the middle of a drag: that is its width before the drag.
            if sizeBeforeDrag != nil, !recording { sizeBeforeDrag = state.size }
            applyState()
        }
    }
    var onChange: (() -> Void)?
    /// Vertical split only: the panel is on the left.
    var panelFirst = false {
        didSet { if oldValue != panelFirst { insertArrangedSubview(panel, at: panelFirst ? 0 : 1) } }
    }
    /// The user may not drag the panel narrower than this; dragged further, it collapses.
    var minPanelSize: CGFloat = 0
    /// The user chose a width: the divider moved, or a drag ended with the panel open.
    var onSizeChosen: ((Double) -> Void)?
    /// The user collapsed the panel with the divider.
    var onCollapse: (() -> Void)?
    /// The whole drag of the divider happens inside; lets the owner keep what was on the screen before it.
    var aroundDrag: ((() -> Void) -> Void)?
    /// The visible panel was laid out; its size.
    var onPanelLayout: ((CGFloat) -> Void)?
    /// Room the panel leaves for the rest.
    private(set) var minPrimarySize: CGFloat = 100
    /// There is no room for the panel now. It is off the screen, but `state` stays: it comes back when there is.
    private(set) var isYielding = false
    var isPanelShown: Bool { !state.collapsed && !isYielding }
    /// The stored size is applied once the view has a real size; before that no layout may overwrite it.
    private var sizeApplied = false
    private var applying = false
    /// The view itself is changing its size; NSSplitView then reports divider moves nobody made.
    private var resizing = false
    /// Panel width set by the last layout: any other width is the user's.
    private var laidOutWidth: CGFloat = 0
    /// Vertical split, while the user drags the divider: the size to go back to if the drag closes the panel.
    private var sizeBeforeDrag: Double?
    /// `state` is changing because of the divider.
    private var recording = false

    init(vertical: Bool, state: PanelState) {
        self.state = state
        super.init(frame: .zero)
        isVertical = vertical
        dividerStyle = .thin
        delegate = self
        addArrangedSubview(primary)
        addArrangedSubview(panel)
        applyState()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Both at once: the text is laid out anew only one time.
    func arrange(minPrimarySize: CGFloat, yielding: Bool) {
        guard minPrimarySize != self.minPrimarySize || yielding != isYielding else { return }
        let wasShown = isPanelShown
        self.minPrimarySize = minPrimarySize
        isYielding = yielding
        // Off the screen before and after: laying it out would make the text narrower for a moment and move it.
        if wasShown || isPanelShown { applyState() }
    }

    /// A side panel that is not on the screen has no divider, not even at the edge of the window.
    override var dividerColor: NSColor { isVertical && !isPanelShown ? .clear : super.dividerColor }

    private var extent: CGFloat { isVertical ? bounds.width : bounds.height }

    func applyState() {
        applying = true
        let before = (panel.isHidden, primary.frame)
        defer {
            applying = false
            // NSSplitView moves the layer of its divider only in its own layout: without one the line stays where it was,
            // over the text. Only after a change, as this is also called from a layout.
            if before != (panel.isHidden, primary.frame) { needsLayout = true }
        }
        if !isPanelShown {
            panel.isHidden = true
            // `adjustSubviews` leaves room for the divider: the text would get narrower and wider again at every size of the
            // window, and lose its place.
            if isVertical { primary.frame = bounds } else { adjustSubviews() }
            return
        }
        // NSSplitView keeps its own "collapsed" bookkeeping and re-hides a panel it had collapsed when the divider is
        // moved with setPosition, so the two panes are laid out explicitly. The panel's size is its own frame; the
        // divider takes `dividerThickness` of the space.
        panel.isHidden = false
        guard extent > 0 else { return }
        sizeApplied = true
        let wanted = state.size > 0 ? CGFloat(state.size) : ((extent - dividerThickness) / 2).rounded()
        let size = min(wanted, max(0, extent - minPrimarySize - dividerThickness))
        // Whole points between the text and the console: with an edge between two pixels AppKit rounds the scroll position
        // each time the console opens or closes, and the text creeps to the start of the file. Older sessions have such sizes.
        let primaryExtent = isVertical ? extent - size - dividerThickness : (extent - size - dividerThickness).rounded()
        let w = bounds.width, h = bounds.height
        if isVertical {
            primary.frame = NSRect(x: panelFirst ? size + dividerThickness : 0, y: 0, width: primaryExtent, height: h)
            panel.frame = NSRect(x: panelFirst ? 0 : primaryExtent + dividerThickness, y: 0, width: size, height: h)
            laidOutWidth = size
            needsDisplay = true
            onPanelLayout?(size)
        } else {
            primary.frame = NSRect(x: 0, y: 0, width: w, height: primaryExtent)
            let top = primaryExtent + dividerThickness
            panel.frame = NSRect(x: 0, y: top, width: w, height: h - top)
        }
    }

    /// Side panel: the wanted width (or half) is applied again at every size of the window, so it comes back after the
    /// window was too narrow for it. The console keeps NSSplitView's own resizing.
    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        if isVertical { applyState() } else { adjustSubviews() }
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        guard minPanelSize > 0 else { return proposed }
        return panelFirst ? minPanelSize : minPrimarySize
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        guard minPanelSize > 0 else { return proposed }
        return extent - dividerThickness - (panelFirst ? minPrimarySize : minPanelSize)
    }

    /// The divider of the console stands at whole points while it is dragged, too (see `applyState`).
    func splitView(_ splitView: NSSplitView, constrainSplitPosition proposed: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        isVertical ? proposed : proposed.rounded()
    }

    /// While the window grows or shrinks, the editor area takes the change; the panel keeps its size.
    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool { view !== panel }

    override func setFrameSize(_ newSize: NSSize) {
        resizing = isVertical
        super.setFrameSize(newSize)
        resizing = false
    }

    /// A side panel that is not on the screen has no divider: the text begins at the edge of the window. NSSplitView would
    /// take the clicks there and pull out an empty panel.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let view = super.hitTest(point)
        guard view === self, isVertical, !isPanelShown else { return view }
        return primary.hitTest(convert(point, from: superview))
    }

    override func resetCursorRects() {
        if !isVertical || isPanelShown { super.resetCursorRects() }
    }

    /// NSSplitView tracks the whole drag inside `mouseDown`. Whether the panel is closed is decided at its end: until
    /// then the user may drag the divider back.
    override func mouseDown(with event: NSEvent) {
        guard isVertical else { return super.mouseDown(with: event) }
        guard isPanelShown else { return }
        if let aroundDrag { aroundDrag { drag(event) } } else { drag(event) }
    }

    private func drag(_ event: NSEvent) {
        sizeBeforeDrag = state.size
        super.mouseDown(with: event)
        let before = sizeBeforeDrag ?? state.size
        sizeBeforeDrag = nil
        guard !state.collapsed else { return }
        guard isPanelClosed else {
            if state.size != before { onSizeChosen?(state.size) }
            return
        }
        // The widths on the way to the edge were not a choice.
        if state.size != before { record(before) }
        onCollapse?()
    }

    private var isPanelClosed: Bool { panel.isHidden || isSubviewCollapsed(panel) }

    private func record(_ size: Double) {
        recording = true
        state.size = size
        recording = false
        onChange?()
    }

    override func layout() {
        super.layout()
        if !sizeApplied, isPanelShown, extent > 0 { applyState() }
    }

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { subview === panel }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        // A side panel's width is the user's choice: only the divider changes it, not the window.
        if resizing { return }
        if let onCollapse, !applying, isPanelShown, isPanelClosed {
            if sizeBeforeDrag == nil { onCollapse() }
            return
        }
        guard !panel.isHidden, extent > 0, sizeApplied, !applying else { return }
        if isVertical, abs(panel.frame.width - laidOutWidth) <= 0.5 { return }
        let size = Double(isVertical ? panel.frame.width : panel.frame.height)
        if size > 20, abs(size - state.size) > 0.5 {
            record(size)
            if sizeBeforeDrag == nil { onSizeChosen?(size) }
            if isVertical { onPanelLayout?(CGFloat(size)) }
        }
    }
}

final class MainWindowController: NSWindowController, NSWindowDelegate, TabBarDelegate, NSMenuItemValidation {
    unowned let app: AppController
    private(set) var documents: [Document] = [] {
        didSet { NotificationCenter.default.post(name: .znOpenFilesChanged, object: nil) }
    }
    private(set) var activeIndex = 0
    let menuBar: InWindowMenuBar
    let tabBar = TabBarView()
    let editorToolbar: EditorToolbarView
    /// Empty undo history handed to the window while the terminal or the tree has the focus: ⌘Z must not edit the document then.
    private let consoleUndoManager = UndoManager()
    private var focusObservation: NSKeyValueObservation?
    private var undoObservers: [NSObjectProtocol] = []
    let statusBar = StatusBarView()
    let noticeBar = NoticeBar()
    let pluginToolbar = PluginToolbarView()
    let rootView = RootView()
    let findBar = FindBar(frame: NSRect(x: 0, y: 0, width: 600, height: FindBar.rowHeight))
    /// Editor area | side plugin panel.
    let sideSplit: PanelSplitView
    /// (Editor area + side panel) over the bottom panel (console in a later stage).
    let bottomSplit: PanelSplitView
    /// Tabs and plugin toolbar over `bottomSplit`.
    let mainArea: MainAreaView
    /// Folder tree | `mainArea`.
    let treeSplit: PanelSplitView
    /// The user opened the tree after the plugin panel: it stays when the window is too narrow for both (see +Tree).
    var isTreeOpenedLast: Bool
    /// The restored tree, kept until its contents exist.
    var pendingTreeState: TreeState
    /// Contents of the tree; created when it is first shown.
    var folderTree: FolderTree?
    /// False while the window is being restored: the disk is read after it is ready.
    var mayStartTree = false
    private(set) var shownEditor: EditorController?
    /// Plugin panel on screen (see +Plugins).
    var shownPanel: PluginPanel?
    /// The panel in place of the text (see +Plugins).
    var cover: PluginPanelView?
    /// Default width of new side panels: the last one the user chose in this window.
    var sidePanelDefaults: PanelState
    /// The last tab whose scroll position was restored from the session.
    var restoredDocument: UUID?
    /// Width of the text area when that was done; nil once the launch is over.
    private var widthAtRestore: CGFloat?
    /// Bottom console; created on first expand (see +Console).
    var console: ConsolePanel?
    /// Restored console tabs, kept until the panel exists so they are written back to the session unchanged.
    var pendingConsoleState: ConsoleState?
    private var statusUpdateScheduled = false

    init(app: AppController, frame: NSRect?, bottomPanel: PanelState = PanelState(), sidePanel: PanelState = PanelState(),
         console restoredConsole: ConsoleState? = nil, tree: TreeState = TreeState()) {
        self.app = app
        pendingConsoleState = restoredConsole
        menuBar = InWindowMenuBar(menus: MenuBuilder.inWindowMenus(recentMenuDelegate: app))
        editorToolbar = EditorToolbarView(menus: menuBar.menus)
        // The panel itself belongs to a tab and appears when its plugin has loaded.
        sidePanelDefaults = PanelState(collapsed: true, size: sidePanel.size > 0 ? sidePanel.size : PanelState().size)
        sideSplit = PanelSplitView(vertical: true, state: sidePanelDefaults)
        bottomSplit = PanelSplitView(vertical: false, state: bottomPanel)
        mainArea = MainAreaView(tabBar: tabBar, pluginToolbar: pluginToolbar, content: bottomSplit)
        treeSplit = PanelSplitView(vertical: true, state: PanelState(collapsed: tree.collapsed, size: tree.width))
        isTreeOpenedLast = tree.openedLast
        pendingTreeState = tree
        let rect = frame ?? NSRect(x: 0, y: 0, width: 900, height: 640)
        let window = MainWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                backing: .buffered, defer: true)
        window.minSize = NSSize(width: 420, height: 260)
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.menuBar = menuBar
        super.init(window: window)
        window.delegate = self

        rootView.menuBar = menuBar
        rootView.editorToolbar = editorToolbar
        rootView.editorToolbarHeight = app.settings.showToolbar ? EditorToolbarView.height : 0
        tabBar.activeTabColor = Theme.editorBackground(app.settings.colors)
        editorToolbar.fallbackTargets = [self, app]
        rootView.content = treeSplit
        rootView.statusBar = statusBar
        rootView.noticeBar = noticeBar
        noticeBar.onChange = { [weak rootView] in rootView?.needsLayout = true }
        [menuBar, editorToolbar, treeSplit, noticeBar, statusBar].forEach(rootView.addSubview)
        treeSplit.primary.addSubview(mainArea)
        mainArea.frame = treeSplit.primary.bounds
        mainArea.autoresizingMask = [.width, .height]
        bottomSplit.primary.addSubview(sideSplit)
        sideSplit.frame = bottomSplit.primary.bounds
        sideSplit.autoresizingMask = [.width, .height]
        editorHost.addSubview(findBar)
        findBar.onLayoutChange = { [weak self] in self?.layoutEditorArea() }
        findBar.onNeedsText = { [weak self] in self?.uncoverText() }
        findBar.onLeave = { [weak self] in self?.focusText() }
        findBar.specialsBox.state = app.settings.searchSpecialCharacters ? .on : .off
        findBar.onSpecialsChange = { [weak app] in app?.rememberSearchSpecialCharacters($0) }
        window.contentView = rootView
        tabBar.delegate = self
        bottomSplit.onChange = { [weak app] in app?.markSessionChanged() }
        setUpTreePanel()
        setUpPluginPanel()
        pluginToolbar.onRun = { [weak self] item, option in
            guard let self, let doc = self.activeDocument else { return }
            PluginHost.shared?.runToolbarItem(item, option: option, doc: doc)
        }
        pluginToolbar.shortcut = { item in
            PluginHost.shared?.shortcut(of: item)
        }
        menuBar.mayTakeKeys = { [weak self] plugin in
            guard let self else { return false }
            return PluginHost.shared?.mayTakeKeys(plugin, in: self) ?? false
        }
        if let host = PluginHost.shared { host.rebuildPluginsMenu(in: self) }
        // `frame` is that of a window with its title bar, not of the contents.
        if let frame { window.setFrame(frame, display: false) } else { window.center() }
        arrangePanels()
        focusObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            self?.editorToolbar.setNeedsRefresh()
        }
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange, .NSUndoManagerDidCloseUndoGroup] {
            undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let self, let um = n.object as? UndoManager else { return }
                // The document's history, or the one of the text field that has the focus (find bar).
                if um === self.activeDocument?.undoManager || um === (self.window?.firstResponder as? NSTextView)?.undoManager {
                    self.editorToolbar.setNeedsRefresh()
                }
            })
        }
        // Typing or selecting in the find/replace field changes Undo and Copy without touching the document.
        for name in [NSText.didChangeNotification, NSTextView.didChangeSelectionNotification] {
            undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                guard let self, let v = n.object as? NSView, v.window === self.window else { return }
                self.editorToolbar.setNeedsRefresh()
            })
        }
    }

    deinit { undoObservers.forEach(NotificationCenter.default.removeObserver) }

    /// A setting changed (menu, bar, settings.json): show or hide the bar and bring the buttons up to date.
    func settingsDidChange() {
        rootView.editorToolbarHeight = app.settings.showToolbar ? EditorToolbarView.height : 0
        tabBar.activeTabColor = Theme.editorBackground(app.settings.colors)
        editorToolbar.setNeedsRefresh()
        refreshTree()
    }

    required init?(coder: NSCoder) { fatalError() }

    var mainWindow: MainWindow { window as! MainWindow }
    var activeDocument: Document? { documents.indices.contains(activeIndex) ? documents[activeIndex] : nil }
    var editorHost: NSView { sideSplit.primary }

    /// Find bar on top of the editor area, below it the editor or the panel in its place.
    func layoutEditorArea() {
        let b = editorHost.bounds
        let h = findBar.height(forWidth: b.width)
        findBar.frame = NSRect(x: 0, y: b.height - h, width: b.width, height: h)
        findBar.autoresizingMask = [.width, .minYMargin]
        findBar.needsLayout = true
        let rest = NSRect(x: 0, y: 0, width: b.width, height: b.height - h)
        shownEditor?.scrollView.frame = rest
        cover?.frame = rest
    }

    // MARK: Tabs

    func addDocument(_ doc: Document, activate: Bool = true, at index: Int? = nil) {
        watch(doc)
        let i = index.map { min(max(0, $0), documents.count) } ?? documents.count
        documents.insert(doc, at: i)
        if activate { activeIndex = i } else if i <= activeIndex, documents.count > 1 { activeIndex += 1 }
        PluginHost.shared?.runtime.documentOpened(doc)
        if activate { self.activate(i) } else { refreshTabs() }
        app.markSessionChanged()
    }

    func activate(_ index: Int) {
        guard documents.indices.contains(index) else { return }
        activeIndex = index
        refreshPluginPanel() // first: the editor appears and restores its scroll position at its final width
        showActiveEditor()
        refreshTabs()
        refreshTitle()
        if let host = PluginHost.shared {
            host.runtime.activeDocumentChanged(activeDocument)
            host.rebuildPluginsMenu(in: self)
            refreshPluginToolbar()
        }
        app.markSessionChanged()
    }

    /// The window, the terminal, a toolbar or a panel changed the size of the text area: other lines are visible now.
    @objc private func visibleAreaResized() {
        if let width = widthAtRestore, let doc = activeDocument, let clip = doc.editor?.scrollView.contentView,
           clip.frame.width != width {
            // The scroller took its place after the scroll position was restored: the lines are elsewhere now.
            widthAtRestore = nil
            DispatchQueue.main.async { [weak self] in
                guard self?.activeDocument === doc, let editor = doc.editor, editor.isAtRestoredScroll else { return }
                editor.applyRestoredScroll()
            }
        }
        if let doc = activeDocument { PluginHost.shared?.runtime.scrolled(doc) }
    }

    /// Shows the active tab's plugin toolbar items; the strip is hidden when there are none.
    func refreshPluginToolbar() {
        let items = activeDocument.flatMap { PluginHost.shared?.toolbarItems(for: $0) } ?? []
        pluginToolbar.update(items)
        let h = items.isEmpty ? 0 : PluginToolbarView.height
        if mainArea.pluginToolbarHeight != h { mainArea.pluginToolbarHeight = h }
    }

    func index(of doc: Document) -> Int? { documents.firstIndex { $0 === doc } }

    private func hideShownEditor() {
        shownEditor?.leaveScreen()
    }

    private func showActiveEditor() {
        guard let doc = activeDocument else { return }
        if doc.needsLoadFromDisk { app.loadFromDisk(doc, in: self) }
        // Not `doc.editor == nil`: a plugin edit in a background tab may have created the editor already.
        let firstTime = !doc.wasShown
        doc.wasShown = true
        // The editor of a closed tab missed the settings changed since.
        if firstTime { doc.editor?.apply(settings: app.effectiveSettings) }
        let editor = doc.makeEditorIfNeeded(settings: app.effectiveSettings)
        if shownEditor !== editor {
            hideShownEditor()
            editor.scrollView.autoresizingMask = [.width, .height]
            editorHost.addSubview(editor.scrollView, positioned: .below, relativeTo: findBar)
            shownEditor = editor
            layoutEditorArea()
            findBar.editor = editor
        }
        editor.setCovered(false)
        editor.willShow()
        editor.onSelectionChange = { [weak self, weak doc] in
            self?.scheduleStatusUpdate()
            self?.app.markSessionChanged()
            if let doc { PluginHost.shared?.runtime.selectionChanged(doc) }
        }
        editor.onFontSwitch = { [weak self] in self?.editorToolbar.setNeedsRefresh() }
        editor.onScroll = { [weak self, weak doc] in
            self?.app.markSessionChanged()
            if let doc { PluginHost.shared?.runtime.scrolled(doc) }
        }
        editor.textView.onLayout = { [weak doc] in
            if let doc { PluginHost.shared?.runtime.textLaidOut(doc) }
        }
        let clip = editor.scrollView.contentView, center = NotificationCenter.default
        center.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(visibleAreaResized), name: NSView.frameDidChangeNotification, object: clip)
        editor.textView.onDropFiles = { [weak self] urls in
            if let self { self.app.openAskingAboutBigFiles(urls, in: self) }
        }
        if firstTime {
            let hasPlace = doc.restoredTop != nil || doc.restoredScrollY > 0
            editor.restoreViewState()
            restoredDocument = doc.id
            widthAtRestore = hasPlace ? editor.scrollView.contentView.frame.width : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.widthAtRestore = nil }
        }
        // Last: the scroll position is restored in a text that is not hidden.
        editor.setCovered(cover != nil)
        focusText()
        scheduleStatusUpdate()
        if doc.needsDiskCheckOnShow {
            doc.needsDiskCheckOnShow = false
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.app.checkDisk(doc, in: self, restoredSession: true)
            }
        }
    }

    func refreshTabs() {
        tabBar.update(items: documents.map {
            TabItem(title: $0.displayName, tooltip: $0.fileURL?.path, isDirty: $0.showsUnsaved)
        }, selected: activeIndex)
    }

    func refreshTitle() {
        guard let window, let doc = activeDocument else { return }
        window.title = doc.displayName
        window.representedURL = doc.fileURL
        window.isDocumentEdited = doc.isDirty
        refreshTree()
    }

    private func watch(_ doc: Document) {
        doc.onChange = { [weak self] d in self?.documentChanged(d) }
        doc.onUserEdit = { [weak self] d in self?.documentEdited(d) }
    }

    private func documentChanged(_ doc: Document) {
        refreshTabs()
        if doc === activeDocument {
            refreshTitle()
            scheduleStatusUpdate()
            if !findBar.isHidden { findBar.refresh() }
        }
        app.markSessionChanged()
    }

    func scheduleStatusUpdate() {
        guard !statusUpdateScheduled else { return }
        statusUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusUpdateScheduled = false
            self.editorToolbar.refreshNow()
            guard let doc = self.activeDocument, let editor = doc.editor else { return }
            let pos = editor.caretPosition()
            self.statusBar.update(line: pos.line, column: pos.column, selected: pos.selected, document: doc)
        }
    }

    /// Replaces the active tab (an empty untitled one by an opened file, an unchanged one by the same file with edits).
    func replaceActive(with doc: Document) {
        guard let old = activeDocument else { addDocument(doc); return }
        if shownEditor === old.editor { hideShownEditor(); shownEditor = nil }
        old.onChange = nil
        watch(doc)
        documents[activeIndex] = doc
        if let runtime = PluginHost.shared?.runtime {
            runtime.documentClosed(old)
            runtime.restoreTabState(old.id, nil) // this tab cannot be reopened
            runtime.documentOpened(doc)
        }
        activate(activeIndex)
    }

    /// Removes a tab without asking. The document goes to the "reopen closed tab" stack.
    func removeTab(at index: Int) {
        guard documents.indices.contains(index) else { return }
        let doc = documents.remove(at: index)
        if shownEditor === doc.editor {
            hideShownEditor()
            shownEditor = nil
        }
        doc.onChange = nil
        app.documentClosed(doc)
        if documents.isEmpty {
            addDocument(app.makeUntitledDocument())
            return
        }
        if index < activeIndex || activeIndex >= documents.count { activeIndex = max(0, activeIndex - 1) }
        activate(min(activeIndex, documents.count - 1))
    }

    func requestCloseTab(at index: Int) {
        guard documents.indices.contains(index) else { return }
        let doc = documents[index]
        // ⌘W on the only, empty tab closes the window.
        if documents.count == 1, doc.isEmptyUntitled { window?.performClose(nil); return }
        guard doc.asksToSaveOnClose else { removeTab(at: index); return }
        activate(index)
        let alert = NSAlert()
        alert.messageText = L("Сохранить изменения в «\(doc.displayName)»?", "Save changes to “\(doc.displayName)”?")
        alert.informativeText = L("Если не сохранить, изменения будут потеряны. Вкладку можно вернуть по ⌘⇧T до выхода из программы.",
                                  "Unsaved changes will be lost. You can reopen the tab with ⌘⇧T until you quit.")
        alert.addButton(withTitle: L("Сохранить", "Save"))
        alert.addButton(withTitle: L("Отмена", "Cancel"))
        alert.addButton(withTitle: L("Не сохранять", "Don't Save"))
        Alerts.presentSheet(id: "closeUnsavedTab", alert, for: window!) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                self.app.save(doc, in: self) { ok in
                    if ok, let i = self.index(of: doc) { self.removeTab(at: i) }
                }
            case .alertThirdButtonReturn:
                if let i = self.index(of: doc) { self.removeTab(at: i) }
            default: break
            }
        }
    }

    // MARK: TabBarDelegate

    func tabBar(_ bar: TabBarView, didSelect index: Int) { if index != activeIndex { activate(index) } }
    func tabBar(_ bar: TabBarView, didClose index: Int) { requestCloseTab(at: index) }

    func tabBar(_ bar: TabBarView, moveFrom from: Int, to: Int) {
        guard documents.indices.contains(from), documents.indices.contains(to) else { return }
        let active = activeDocument
        let d = documents.remove(at: from)
        documents.insert(d, at: to)
        if let active, let i = index(of: active) { activeIndex = i }
        refreshTabs()
        app.markSessionChanged()
    }

    func tabBarDidDoubleClickEmptyArea(_ bar: TabBarView) { newDocument(nil) }
    func tabBar(_ bar: TabBarView, didDropFiles urls: [URL]) { app.openAskingAboutBigFiles(urls, in: self) }

    func tabBar(_ bar: TabBarView, menuFor index: Int) -> NSMenu? {
        let m = NSMenu()
        func add(_ title: String, _ enabled: Bool = true, _ block: @escaping () -> Void) {
            let i = ClosureMenuItem(title: title, block: block)
            i.isEnabled = enabled
            m.addItem(i)
        }
        m.autoenablesItems = false
        add(L("Закрыть", "Close")) { [weak self] in self?.requestCloseTab(at: index) }
        add(L("Закрыть другие", "Close Others"), documents.count > 1) { [weak self] in self?.closeOthers(keeping: index) }
        add(L("Закрыть справа", "Close Tabs to the Right"), index < documents.count - 1) { [weak self] in
            self?.closeToTheRight(of: index)
        }
        m.addItem(.separator())
        let url = documents.indices.contains(index) ? documents[index].fileURL : nil
        add(L("Показать в Finder", "Reveal in Finder"), url != nil) {
            if let url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        add(L("Скопировать путь", "Copy Path"), url != nil) {
            if let url { Self.copyToPasteboard(url.path) }
        }
        add(L("Открыть во внешнем терминале", "Open in External Terminal")) { [weak self] in
            guard let self else { return }
            let dir = url?.deletingLastPathComponent() ?? URL(fileURLWithPath: ConsoleState.homeDirectory, isDirectory: true)
            self.app.openInExternalTerminal(folder: dir, in: self)
        }
        return m
    }

    private func closeOthers(keeping index: Int) {
        guard documents.indices.contains(index) else { return }
        let keep = documents[index]
        closeSequentially(documents.filter { $0 !== keep })
    }

    private func closeToTheRight(of index: Int) {
        guard index + 1 < documents.count else { return }
        closeSequentially(Array(documents[(index + 1)...]))
    }

    /// Closes tabs one by one; the ones with something to save ask (via sheet) before the next is processed.
    private func closeSequentially(_ docs: [Document]) {
        guard let first = docs.first else { return }
        guard let i = index(of: first) else { closeSequentially(Array(docs.dropFirst())); return }
        if first.asksToSaveOnClose {
            requestCloseTab(at: i)
            // Continue after the sheet is dismissed.
            DispatchQueue.main.async { [weak self] in self?.continueWhenNoSheet(Array(docs.dropFirst())) }
        } else {
            removeTab(at: i)
            closeSequentially(Array(docs.dropFirst()))
        }
    }

    private func continueWhenNoSheet(_ docs: [Document]) {
        if window?.attachedSheet != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.continueWhenNoSheet(docs) }
        } else {
            closeSequentially(docs)
        }
    }

    static func copyToPasteboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    // MARK: Session

    func sessionState() -> WindowState {
        let f = window?.frame ?? .zero
        return WindowState(frame: [f.origin.x, f.origin.y, f.width, f.height].map(Double.init), tabs: Self.tabStates(documents),
                           activeTabIndex: activeIndex, bottomPanel: bottomSplit.state, sidePanel: sidePanelDefaults,
                           console: consoleSessionState(), tree: treeSessionState())
    }

    static func tabStates(_ documents: [Document]) -> [TabState] {
        documents.map { d -> TabState in
            let sel = d.selection
            return TabState(id: d.id, filePath: d.fileURL?.path, untitledNumber: d.untitledNumber, isDirty: d.isDirty,
                            hasContent: d.isUntitled || d.isDirty, encoding: d.encoding, hasBOM: d.hasBOM,
                            lineEnding: d.lineEnding, selection: [sel.location, sel.length], scrollY: d.scrollY,
                            fingerprint: d.fingerprint, indent: d.indentOverride,
                            plugins: PluginHost.shared?.runtime.tabStateForSession(d.id),
                            monospaced: d.monospaced, formattedMonospaced: d.formattedMonospaced, language: d.languageOverride?.token,
                            lineEndingChosen: d.lineEndingChosen ? true : nil,
                            rawOffsets: d.restoredSelectionCountsLF && !d.wasShown ? nil : true, top: d.top,
                            suggestedName: d.isUntitled ? d.suggestedName : nil)
        }
    }

    // MARK: NSWindowDelegate

    /// The question about closing is open, or the message that it failed. Meanwhile files are not compared with the disk:
    /// a second sheet would wait for its turn and keep a closed window on the screen.
    private(set) var isAskingToClose = false

    /// The window stays open: the checks put off by the question.
    private func finishAskingToClose() {
        // Later: the sheet is still closing.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isAskingToClose = false
            for doc in self.documents {
                // A restored tab nobody has looked at yet is checked when it is shown.
                let restored = doc.needsDiskCheckOnShow
                if restored, doc !== self.activeDocument { continue }
                doc.needsDiskCheckOnShow = false
                self.app.checkDisk(doc, in: self, restoredSession: restored)
            }
        }
    }

    /// Closing keeps every tab, so the only question is about files: write the changes into them or not.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.attachedSheet == nil else { return false } // another question is open
        let changed = documents.filter(\.hasUnsavedFile)
        guard !changed.isEmpty else { return true }
        isAskingToClose = true
        Alerts.presentSheet(id: "closeWindowWithChangedFiles", UnsavedFiles.question(changed), for: sender) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                let failures = self.app.saveFiles(self.documents.filter(\.hasUnsavedFile))
                guard let first = failures.first else { self.window?.close(); return }
                if let i = self.index(of: first.doc) { self.activate(i) }
                // Later: the question is still closing.
                DispatchQueue.main.async {
                    let alert = UnsavedFiles.report(failures, title: L("Окно не закрыто: не все файлы удалось сохранить",
                                                                       "The window was not closed: some files could not be saved"))
                    Alerts.presentSheet(id: "saveFailed", alert, for: sender) { [weak self] _ in self?.finishAskingToClose() }
                }
            case .alertThirdButtonReturn: self.window?.close()
            default: self.finishAskingToClose()
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        console?.pollCwd() // the last folders, while the shells are alive
        let state = sessionState(), docs = documents, panel = console
        hideShownEditor()
        shownEditor = nil
        docs.forEach { $0.onChange = nil }
        documents.removeAll()
        console = nil
        folderTree?.stop()
        app.windowClosed(self, state: state, documents: docs)
        panel?.terminateAll()
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        focusInConsole || focusInTree ? consoleUndoManager : activeDocument?.undoManager
    }
    func windowDidResignKey(_ notification: Notification) { app.flushSession() }
    func windowDidBecomeKey(_ notification: Notification) {
        app.markSessionChanged()
        editorToolbar.setNeedsRefresh()
    }
    func windowDidResize(_ notification: Notification) { rearrangePanels() }
    func windowDidMove(_ notification: Notification) { app.markSessionChanged() }
    func windowDidEndLiveResize(_ notification: Notification) { app.markSessionChanged() }

    // MARK: Actions

    @objc func newDocument(_ sender: Any?) { addDocument(app.makeUntitledDocument()) }
    @objc func saveDocument(_ sender: Any?) { if let d = activeDocument { app.save(d, in: self) } }
    @objc func saveDocumentAs(_ sender: Any?) { if let d = activeDocument { app.save(d, in: self, saveAs: true) } }
    @objc func saveAllDocuments(_ sender: Any?) { app.saveAll(in: self) }
    @objc func closeTab(_ sender: Any?) { requestCloseTab(at: activeIndex) }
    @objc func closeWindow(_ sender: Any?) { window?.performClose(sender) }
    @objc func reopenClosedTab(_ sender: Any?) { app.reopenClosedTab(in: self) }

    @objc func revertDocumentToSaved(_ sender: Any?) {
        guard let doc = activeDocument, doc.fileURL != nil else { return }
        app.reload(doc, in: self, encoding: nil, confirm: doc.isDirty)
    }

    @objc func showInFinder(_ sender: Any?) {
        if let url = activeDocument?.fileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    @objc func copyPath(_ sender: Any?) {
        if let url = activeDocument?.fileURL { Self.copyToPasteboard(url.path) }
    }

    @objc func selectNextTab(_ sender: Any?) {
        guard documents.count > 1 else { return }
        activate((activeIndex + 1) % documents.count)
    }

    @objc func selectPreviousTab(_ sender: Any?) {
        guard documents.count > 1 else { return }
        activate((activeIndex - 1 + documents.count) % documents.count)
    }

    @objc func selectTabByNumber(_ sender: Any?) {
        guard let n = (sender as? NSMenuItem)?.tag, !documents.isEmpty else { return }
        activate(n == 9 ? documents.count - 1 : min(n - 1, documents.count - 1))
    }

    /// The font of the current tab only; the text and the tab's saved state stay as they are.
    @objc func toggleMonospacedFont(_ sender: Any?) { activeDocument?.showsMonospaced.toggle() }

    @objc func zoomIn(_ sender: Any?) { app.changeFontSize(by: 1) }
    @objc func zoomOut(_ sender: Any?) { app.changeFontSize(by: -1) }
    @objc func resetZoom(_ sender: Any?) { app.changeFontSize(by: 0) }

    @objc func setLineEnding(_ sender: Any?) {
        guard let doc = activeDocument, let tag = (sender as? NSMenuItem)?.tag,
              LineEnding.allCases.indices.contains(tag) else { return }
        let e = LineEnding.allCases[tag]
        doc.chooseLineEnding(e)
        scheduleStatusUpdate()
        app.markSessionChanged()
    }

    @objc func convertLineEndings(_ sender: Any?) {
        guard let doc = activeDocument, let tag = (sender as? NSMenuItem)?.tag, LineEnding.allCases.indices.contains(tag) else { return }
        doc.editor?.convertLineEndings(to: LineEnding.allCases[tag]) { [weak self] in
            self?.scheduleStatusUpdate()
            self?.app.markSessionChanged()
        }
    }

    @objc func convertEncoding(_ sender: Any?) {
        guard let doc = activeDocument, let tag = (sender as? NSMenuItem)?.tag,
              TextEncoding.allCases.indices.contains(tag) else { return }
        let e = TextEncoding.allCases[tag]
        guard e != doc.encoding else { return }
        if !TextCodec.canEncode(doc.text, as: e) {
            if let bad = TextCodec.firstUnencodable(in: doc.text, as: e) {
                uncoverText()
                app.showError(bad.message(for: e), in: self)
                if let view = doc.editor?.textView {
                    view.setSelectedRange(NSRange(location: bad.utf16Offset, length: bad.scalar.utf16.count))
                    view.scrollRangeToVisible(view.selectedRange())
                }
            } else {
                app.showError(L("Текст содержит символы, которых нет в \(e.displayName).",
                                "The text contains characters that \(e.displayName) cannot represent."), in: self)
            }
            return
        }
        doc.convert(to: e)
        scheduleStatusUpdate()
        app.markSessionChanged() // isDirty may stay the same, so its observer does not fire
    }

    @objc func reinterpretEncoding(_ sender: Any?) {
        guard let doc = activeDocument, doc.fileURL != nil, let tag = (sender as? NSMenuItem)?.tag,
              TextEncoding.allCases.indices.contains(tag) else { return }
        app.reload(doc, in: self, encoding: TextEncoding.allCases[tag], confirm: doc.isDirty)
    }

    @objc func toggleBOM(_ sender: Any?) {
        guard let doc = activeDocument, doc.encoding.bom != nil else { return }
        doc.toggleBOM()
        scheduleStatusUpdate()
        app.markSessionChanged() // isDirty may stay the same, so its observer does not fire
    }

    @objc func goToLine(_ sender: Any?) {
        guard let doc = activeDocument, let editor = doc.editor, let window else { return }
        uncoverText()
        let alert = NSAlert()
        alert.messageText = L("Перейти к строке", "Go to Line")
        alert.informativeText = L("Строка 1–\(editor.lineIndex.lineCount). Можно указать колонку: 120:5",
                                  "Line 1–\(editor.lineIndex.lineCount). A column may follow: 120:5")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.placeholderString = L("Номер строки", "Line number")
        alert.accessoryView = field
        alert.addButton(withTitle: L("Перейти", "Go", note: "button: go to the line"))
        alert.addButton(withTitle: L("Отмена", "Cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let parts = field.stringValue.trimmingCharacters(in: .whitespaces).split(separator: ":").map {
                Int($0.trimmingCharacters(in: .whitespaces))
            }
            guard let line = parts.first ?? nil, line > 0 else { return }
            editor.goTo(line: line, column: (parts.count > 1 ? parts[1] : nil) ?? 1)
        }
    }

    // MARK: Find

    @objc func showFindBar(_ sender: Any?) { findBar.show(replace: false) }
    @objc func showReplaceBar(_ sender: Any?) { findBar.show(replace: true) }
    @objc func findNextMatch(_ sender: Any?) { findBar.find(forward: true) }
    @objc func findPreviousMatch(_ sender: Any?) { findBar.find(forward: false) }
    @objc func replaceAllMatches(_ sender: Any?) {
        if findBar.isHidden || findBar.findField.stringValue.isEmpty { findBar.show(replace: true) } else { findBar.replaceAll(sender) }
    }
    @objc func useSelectionForFind(_ sender: Any?) { findBar.useSelectionForFind() }
    @objc func closeFindBar(_ sender: Any?) { findBar.close(sender) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let doc = activeDocument
        switch item.action {
        case #selector(ZNotesActions.toggleMonospacedFont(_:)):
            item.state = doc?.showsMonospaced == true ? .on : .off
            return doc != nil
        case #selector(ZNotesListActions.toggleChecklist(_:)), #selector(ZNotesListActions.toggleBulletedList(_:)),
             #selector(ZNotesListActions.toggleNumberedList(_:)), #selector(ZNotesListActions.toggleListItemDone(_:)):
            return cover == nil && doc?.editor?.textView.isEditable == true && doc?.editor?.textView.isInTableCell != true
        case #selector(ZNotesActions.setLineEnding(_:)):
            item.state = (doc.map { LineEnding.allCases.indices.contains(item.tag) && LineEnding.allCases[item.tag] == $0.lineEnding } ?? false) ? .on : .off
            return doc != nil
        case #selector(ZNotesActions.convertLineEndings(_:)):
            return doc?.editor?.textView.isEditable == true
        case #selector(ZNotesActions.convertEncoding(_:)):
            item.state = (doc.map { TextEncoding.allCases.indices.contains(item.tag) && TextEncoding.allCases[item.tag] == $0.encoding } ?? false) ? .on : .off
            return doc != nil
        case #selector(ZNotesActions.reinterpretEncoding(_:)), #selector(ZNotesActions.revertDocumentToSaved(_:)),
             #selector(ZNotesActions.showInFinder(_:)), #selector(ZNotesActions.copyPath(_:)):
            return doc?.fileURL != nil
        case #selector(ZNotesActions.toggleBOM(_:)):
            item.state = doc?.hasBOM == true ? .on : .off
            return doc?.encoding.bom != nil
        case #selector(ZNotesActions.selectNextTab(_:)), #selector(ZNotesActions.selectPreviousTab(_:)):
            return documents.count > 1
        case #selector(ZNotesActions.selectTabByNumber(_:)):
            return item.tag == 9 ? !documents.isEmpty : item.tag <= documents.count
        case #selector(ZNotesActions.reopenClosedTab(_:)):
            return app.hasClosedTabs
        case #selector(ZNotesActions.newConsoleTab(_:)), #selector(ZNotesActions.toggleConsole(_:)):
            return Console.backend != nil
        case #selector(ZNotesActions.toggleTree(_:)):
            item.state = treeSplit.isPanelShown ? .on : .off
            return true
        case #selector(ZNotesActions.zoomIn(_:)):
            return app.effectiveSettings.fontSize < 72
        case #selector(ZNotesActions.zoomOut(_:)):
            return app.effectiveSettings.fontSize > 6
        case #selector(ZNotesActions.closeConsoleTab(_:)):
            return console != nil && !isConsoleCollapsed
        default:
            return true
        }
    }
}

/// Menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let block: () -> Void

    init(title: String, block: @escaping () -> Void) {
        self.block = block
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { block() }
}
